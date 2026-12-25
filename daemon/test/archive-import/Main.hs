{-# LANGUAGE GHC2024 #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE StrictData #-}

-- | Import a multi-item export through the same small-chunk boundary used by
-- the server.  The expected trees are restored independently; comparing the
-- parser's Nar value alone would not check the store contents.  Speed input
-- is one regular-file item's contents size.  The optional following argument
-- is the small-file count; each speed measurement uses both explicitly.
module Main (main) where

import Control.Exception (bracket, evaluate)
import Control.Monad (forM, forM_, unless)
import Data.Bits ((.&.))
import Data.ByteString (ByteString)
import qualified Data.ByteString as B
import qualified Data.ByteString.Char8 as C
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.List (sort)
import Data.Word (Word8, Word32)
import Goonix.Store.Archive (importPathsFrom)
import Goonix.Store.Nar (Nar (..), encodeNar)
import Goonix.Store.Path (makeFixedOutputPath)
import Goonix.Store.ReadOnly (Store (..), closeStore, isValidPath, openStore, queryAllValidPaths)
import Goonix.Store.Settings (defaultSettings)
import Goonix.Store.Wire (encodeInt, encodeString, encodeStrings)
import Goonix.Store.Hash (HashAlgorithm (SHA256), sha256)
import System.CPUTime (getCPUTime)
import System.Directory (createDirectoryIfMissing)
import System.Environment (getArgs)
import System.Exit (die)
import System.IO (hFlush, stdout)
import System.Posix.ByteString (RawFilePath)
import qualified System.Posix.Files.ByteString as Files
import qualified System.Posix.Directory.ByteString as Dir
import System.Posix.Temp (mkdtemp)
import Text.Printf (printf)

exportMagic :: Word32
exportMagic = 0x4558494e

data Expected = Expected
  { expectedPath :: !ByteString
  , expectedTree :: !Nar
  }

main :: IO ()
main = do
  args <- getArgs
  case args of
    [] -> mkdtemp "/tmp/goonix-archive-import" >>= runChecks
    [root] -> runChecks root
    [root, size, fileCount] -> runSpeed root (read size) (read fileCount)
    _ -> die "usage: archive-import [TEMPORARY-ROOT [LARGE-CONTENT-BYTES SMALL-FILE-COUNT]]"

runChecks :: FilePath -> IO ()
runChecks root = do
  let fixtures = makeFixtures (C.pack root <> "/store") (32 * 1024 * 1024) 3000
      remainder = "following protocol bytes"
      archive = encodeArchive fixtures <> remainder
  paths <- withStore root $ \store -> do
    source <- chunkSource archive
    (paths, rest) <- importPathsFrom (defaultSettings True False) store (\_ -> pure ()) source
    check "the archive remainder is retained" (rest == remainder)
    check "every item is imported" (paths == map expectedPath fixtures)
    registered <- queryAllValidPaths store
    check "every path is registered" (registered == sort (map expectedPath fixtures))
    pure paths
  forM_ (zip fixtures paths) $ \(fixture, path) -> do
    actual <- readTree path
    check ("restored tree: " ++ C.unpack (expectedPath fixture))
      (actual == expectedTree fixture)
  putStrLn "archive import through chunked source: PASS"

runSpeed :: FilePath -> Int -> Int -> IO ()
runSpeed root size fileCount = do
  let fixtures = makeFixtures (C.pack root <> "/store") size fileCount
      archive = encodeArchive fixtures
  _ <- evaluate (B.length archive)
  _ <- evaluate (sum (map (B.length . expectedPath) fixtures))
  start <- getCPUTime
  withStore root $ \store -> do
    source <- chunkSource archive
    (paths, rest) <- importPathsFrom (defaultSettings True False) store (\_ -> pure ()) source
    check "speed probe consumes every item" (B.null rest && paths == map expectedPath fixtures)
    forM_ paths $ \path -> do
      valid <- isValidPath store path
      check "speed probe registers every item" valid
  end <- getCPUTime
  printf "HS_IMPORT_SECONDS %.3f bytes=%d large-file-bytes=%d small-files=%d\n"
    (fromIntegral (end - start) / (1e12 :: Double)) (B.length archive) size fileCount
  hFlush stdout

withStore :: FilePath -> (Store -> IO a) -> IO a
withStore root action = do
  let storeDirectory = C.pack root <> "/store"
      state = C.pack root <> "/state"
  createDirectoryIfMissing True root
  createDirectoryIfMissing True (C.unpack storeDirectory)
  createDirectoryIfMissing True (C.unpack state)
  bracket (openStore storeDirectory (root ++ "/state/db.sqlite") state) closeStore action

chunkSource :: ByteString -> IO (IO ByteString)
chunkSource input = do
  remaining <- newIORef input
  let action :: IO ByteString
      action = do
        bytes <- readIORef remaining
        let (chunk, rest) = B.splitAt 32768 bytes
        writeIORef remaining rest
        pure chunk
  pure action

encodeArchive :: [Expected] -> ByteString
encodeArchive fixtures = B.concat
  (concatMap (\fixture -> [encodeInt 1, encodeItem fixture]) fixtures ++ [encodeInt 0])
  where
    encodeItem (Expected path tree) = B.concat
      [ encodeNar tree
      , encodeInt exportMagic
      , encodeString path
      , encodeStrings []
      , encodeString B.empty
      , encodeInt 0
      ]

makeFixtures :: ByteString -> Int -> Int -> [Expected]
makeFixtures store largeBytes fileCount = map fixture
  [ ("large", Regular False (patternBytes largeBytes 31))
  , ("many-files", Directory (map smallFile [0 .. fileCount - 1]))
  , ("links", Directory
      [ ("empty", Regular False B.empty)
      , ("link", Symlink "../large")
      ])
  ]
  where
    fixture (name, tree) =
      Expected (either error id (makeFixedOutputPath store True SHA256 (sha256 (encodeNar tree)) name)) tree
    smallFile number =
      let name = C.pack ("file-" ++ printf "%05d" number)
      in (name, Regular (number `mod` 97 == 0)
           (patternBytes (number `mod` 251) (fromIntegral number)))

patternBytes :: Int -> Word8 -> ByteString
patternBytes count seed = B.pack (take count (iterate next seed))
  where next byte = byte * 73 + 41

readTree :: RawFilePath -> IO Nar
readTree path = do
  status <- Files.getSymbolicLinkStatus path
  if Files.isSymbolicLink status
    then Symlink <$> Files.readSymbolicLink path
    else if Files.isDirectory status
      then do
        names <- sortedEntries path
        Directory <$> forM names (\name -> do
          child <- readTree (path <> "/" <> name)
          pure (name, child))
      else if Files.isRegularFile status
        then do
          contents <- B.readFile (C.unpack path)
          pure (Regular (Files.fileMode status .&. 0o100 /= 0) contents)
        else die ("unsupported restored file: " ++ C.unpack path)

sortedEntries :: RawFilePath -> IO [ByteString]
sortedEntries path = bracket (Dir.openDirStream path) Dir.closeDirStream $ \stream -> do
  let loop entries = do
        entry <- Dir.readDirStream stream
        if B.null entry
          then pure (sort entries)
          else if entry == "." || entry == ".."
            then loop entries
            else loop (entry : entries)
  loop []

check :: String -> Bool -> IO ()
check label condition = unless condition (die ("FAIL: " ++ label))
