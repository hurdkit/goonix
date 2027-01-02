{-# LANGUAGE GHC2024 #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE StrictData #-}

module Goonix.Store.Nar
  ( dumpNar
  , dumpNarToHandle
  , hashNar
  , hashNarWithAlgorithm
  , hashNarSize
  , narSize
  , hashNarWith
  , Nar (..)
  , encodeNar
  , decodeNar
  ) where

import Control.Exception (IOException, bracket, throwIO, try)
import Data.Bits ((.&.))
import GHC.IO.Exception (IOErrorType (EOF), ioe_type)
import Control.Monad (forM_, when)
import Data.ByteString (ByteString)
import qualified Data.ByteString as B
import qualified Data.ByteString.Char8 as C
import qualified Data.ByteString.Builder as Builder
import qualified Data.ByteString.Lazy as L
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.List (sort, sortOn)
import Data.Word (Word64)
import qualified Data.Set as Set
import Goonix.Store.Hash
import System.Posix.ByteString (RawFilePath)
import System.Posix.Directory.ByteString (closeDirStream, openDirStream, readDirStream)
import Goonix.Store.Plain (PlainStatus (..))
import qualified Goonix.Store.Plain as Plain
import System.Posix.Files.ByteString (readSymbolicLink)
import System.Posix.IO.ByteString (closeFd, openFd, OpenMode (ReadOnly), defaultFileFlags)
import System.Posix.IO.ByteString (fdRead)

data Nar
  = Regular !Bool !ByteString
  | Symlink !ByteString
  | Directory ![(ByteString, Nar)]
  deriving (Eq, Show)

str :: ByteString -> Builder.Builder
str bytes = Builder.word32LE (fromIntegral (B.length bytes)) <> Builder.word32LE 0 <> Builder.byteString bytes <> Builder.byteString (B.replicate (pad (B.length bytes)) 0)
  where pad n = (8 - n `mod` 8) `mod` 8

encodeNar :: Nar -> ByteString
encodeNar nar = L.toStrict (Builder.toLazyByteString (str "nix-archive-1" <> node nar))
  where
    node (Regular executable contents) = str "(" <> str "type" <> str "regular"
      <> (if executable then str "executable" <> str "" else mempty)
      <> str "contents" <> Builder.word64LE (fromIntegral (B.length contents)) <> Builder.byteString contents
      <> Builder.byteString (B.replicate (pad (B.length contents)) 0) <> str ")"
    node (Symlink target) = str "(" <> str "type" <> str "symlink" <> str "target" <> str target <> str ")"
    node (Directory entries) = str "(" <> str "type" <> str "directory" <> foldMap entry (sortOn fst entries) <> str ")"
    entry (name, child) = str "entry" <> str "(" <> str "name" <> str name <> str "node" <> node child <> str ")"
    pad n = (8 - n `mod` 8) `mod` 8

decodeNar :: ByteString -> Either String Nar
decodeNar input = do
  -- C++ parseDump: whatever is wrong with the first string, this is what it
  -- says.
  p <- case takeString input of
    Right ("nix-archive-1", p) -> Right p
    _ -> Left "bad archive: input doesn't look like a normalized archive"
  (nar, rest) <- parseNode 256 p
  if B.null rest then Right nar else Left "trailing NAR bytes"
  where
    parseNode depth bytes
      | depth <= 0 = Left "nar directory nesting limit reached"
      | otherwise = do
          (open, p) <- takeString bytes
          (typeTag, p') <- takeString p
          (kind, p'') <- takeString p'
          if open /= "(" || typeTag /= "type" then Left "invalid NAR node" else case kind of
            "regular" -> do
              (executable, p3) <- parseExecutable p''
              (tag, p4) <- takeString p3
              (len, p5) <- takeWord64 p4
              if tag /= "contents" || len > fromIntegral (maxBound :: Int) || fromIntegral len > B.length p5
                then Left "invalid regular contents" else do
                  let (contents, after) = B.splitAt (fromIntegral len) p5
                  rest <- takePadding (padding (fromIntegral len)) after
                  (close, final) <- takeString rest
                  if close == ")" then Right (Regular executable contents, final) else Left "missing regular close"
            "symlink" -> do
              (tag, p3) <- takeString p''
              (target, p4) <- takeString p3
              (close, final) <- takeString p4
              if tag == "target" && close == ")" then Right (Symlink target, final) else Left "invalid symlink"
            "directory" -> parseDirectory depth p'' Nothing []
            _ -> Left "unknown NAR node type"
    parseExecutable bytes = do
      (tag, rest) <- takeString bytes
      if tag == "executable"
        then do
          (marker, after) <- takeString rest
          if B.null marker then pure (True, after) else Left "non-empty executable marker"
        else pure (False, bytes)
    parseDirectory depth bytes previous acc = do
      (tag, rest) <- takeString bytes
      if tag == ")" then Right (Directory (reverse acc), rest) else do
        (open, p') <- takeString rest
        (nameTag, p'') <- takeString p'
        (name, p''') <- takeString p''
        (nodeTag, p'''') <- takeString p'''
        if tag /= "entry" || open /= "(" || nameTag /= "name" || nodeTag /= "node"
          then Left "invalid directory entry"
          else if invalidName name then Left "NAR contains invalid file name"
          else if maybe False (name <=) previous then Left "NAR directory is not sorted"
          else do
            (child, after) <- parseNode (depth - 1) p''''
            (close, final) <- takeString after
            if close /= ")" then Left "missing entry close"
              else parseDirectory depth final (Just name) ((name, child):acc)
    invalidName name = B.null name || name == "." || name == ".."
      || B.any (\byte -> byte == 47 || byte == 0) name

takeString :: ByteString -> Either String (ByteString, ByteString)
takeString input = do
  (len, rest) <- takeInt input
  if len < 0 || len > B.length rest then Left "truncated NAR string" else do
    let (value, after) = B.splitAt len rest
    rest <- takePadding (padding len) after
    pure (value, rest)

takeInt :: ByteString -> Either String (Int, ByteString)
takeInt input
  | B.length input < 8 = Left "truncated NAR integer"
  -- C++ readInt.
  | B.any (/= 0) (B.take 4 (B.drop 4 input)) = Left "implementation cannot deal with > 32-bit integers"
  | otherwise = Right (fromIntegral (littleWord32 (B.take 4 input)), B.drop 8 input)

takeWord64 :: ByteString -> Either String (Word64, ByteString)
takeWord64 input
  | B.length input < 8 = Left "truncated NAR word64"
  | otherwise = Right (littleWord64 (B.take 8 input), B.drop 8 input)

takePadding :: Int -> ByteString -> Either String ByteString
takePadding n input
  | B.length input < n = Left "truncated NAR padding"
  | B.any (/= 0) (B.take n input) = Left "non-zero NAR padding"
  | otherwise = Right (B.drop n input)

littleWord32 :: ByteString -> Word64
littleWord32 = littleWord64

littleWord64 :: ByteString -> Word64
littleWord64 bytes = sum [fromIntegral (B.index bytes i) * (256 ^ i) | i <- [0 .. B.length bytes - 1]]

dumpNar :: RawFilePath -> IO ByteString
dumpNar path = do
  chunks <- newIORef ([] :: [ByteString])
  dumpNarToHandle path (\bytes -> modifyIORef' chunks (bytes :))
  B.concat . reverse <$> readIORef chunks

hashNar :: RawFilePath -> IO Hash
hashNar = hashNarWithAlgorithm SHA256

hashNarWithAlgorithm :: HashAlgorithm -> RawFilePath -> IO Hash
hashNarWithAlgorithm algorithm path = do
  sink <- newHashSink algorithm
  dumpNarToHandle path (updateHashSink sink)
  finishHashSink sink

-- | The NAR length of a path, counted in one streaming pass (C++ HashSink
-- counts bytes alongside the hash; narSize never holds the NAR).  No caller
-- should dumpNar a whole tree just to learn its length: that pins two copies of
-- the output in the GHC heap, and the high-water mark stays committed, so a
-- later fork (the build-user sweep, a builder spawn) fails with ENOMEM on a
-- large output.
narSize :: RawFilePath -> IO Word64
narSize path = do
  count <- newIORef (0 :: Word64)
  dumpNarToHandle path (\bytes -> modifyIORef' count (+ fromIntegral (B.length bytes)))
  readIORef count

-- | The NAR hash and length together, in one streaming pass (C++ hashPath =
-- HashSink over dumpPath, finish returns (hash, bytes)).  The counting sink
-- beside the hash sink: each emitted chunk updates the hash and adds its length.
hashNarSize :: RawFilePath -> IO (Hash, Word64)
hashNarSize path = do
  sink <- newHashSink SHA256
  count <- newIORef (0 :: Word64)
  dumpNarToHandle path $ \bytes -> do
    updateHashSink sink bytes
    modifyIORef' count (+ fromIntegral (B.length bytes))
  hash <- finishHashSink sink
  size <- readIORef count
  pure (hash, size)

hashNarWith :: RawFilePath -> (ByteString -> (ByteString, Set.Set RawFilePath) -> (ByteString, Set.Set RawFilePath)) -> IO (Set.Set RawFilePath, Hash)
hashNarWith path update = do
  sink <- newHashSink SHA256
  state <- newIORef (B.empty, Set.empty)
  dumpNarToHandle path $ \chunk -> do
    updateHashSink sink chunk
    modifyIORef' state (update chunk)
  hash <- finishHashSink sink
  (_, found) <- readIORef state
  pure (found, hash)

dumpNarToHandle :: RawFilePath -> (ByteString -> IO ()) -> IO ()
dumpNarToHandle path emit = do
  emit (encodeString "nix-archive-1")
  dumpNode path emit
  where
    dumpNode p send = do
      look <- Plain.lookAt p
      emitString send "("
      emitString send "type"
      case look of
        Plain.PlainNode status | Plain.plainSymbolicLink status -> do
          emitString send "symlink"
          target <- readSymbolicLink p
          emitString send "target"
          emitString send target
        Plain.PlainNode status | Plain.plainDirectory status -> do
          emitString send "directory"
          entries <- directoryEntries p
          forM_ entries $ \entry -> do
            emitString send "entry"
            emitString send "("
            emitString send "name"
            emitString send entry
            emitString send "node"
            dumpNode (p <> "/" <> entry) send
            emitString send ")"
        Plain.PlainNode status | Plain.plainRegularFile status -> do
          emitString send "regular"
          let executable = Plain.plainMode status .&. 0o100 /= 0
          if executable then emitString send "executable" >> emitString send "" else pure ()
          emitString send "contents"
          let size = narFileSize status
          emitWord64 send size
          sendFileContents p size send
          send (B.replicate (padding (fromIntegral size)) 0)
        Plain.TranslatorNode _ ->
          throwIO (userError ("there is a translator on `" ++ C.unpack p ++ "'"))
        _ -> throwIO (userError "unsupported file type")
      emitString send ")"

narFileSize :: PlainStatus -> Word64
narFileSize = fromIntegral . Plain.plainSize

padding :: Int -> Int
padding n = (8 - n `mod` 8) `mod` 8

encodeString :: ByteString -> ByteString
encodeString bytes = encodeInt (B.length bytes) <> bytes <> B.replicate (padding (B.length bytes)) 0

emitString :: (ByteString -> IO ()) -> ByteString -> IO ()
emitString send = send . encodeString

emitWord64 :: (ByteString -> IO ()) -> Word64 -> IO ()
emitWord64 send n = send (L.toStrict (Builder.toLazyByteString (Builder.word64LE n)))

encodeInt :: Int -> ByteString
encodeInt n = L.toStrict (Builder.toLazyByteString (Builder.word32LE (fromIntegral n) <> Builder.word32LE 0))

-- | The contents of a file of SIZE bytes, as dumpContents of the C++ daemon
-- sends them: as many bytes as the size which the archive has declared, and a
-- failure where there are fewer.  A read takes a buffer of what is still to
-- come, a mebibyte at most: most files of a store are far smaller than that.
sendFileContents :: RawFilePath -> Word64 -> (ByteString -> IO ()) -> IO ()
sendFileContents path size send = bracket (openFd path ReadOnly defaultFileFlags) closeFd $ \fd -> do
  let short = throwIO (userError
        ("unexpected end-of-file reading `" ++ C.unpack path ++ "'"))
      loop left = when (left > 0) $ do
        result <- try (fdRead fd (fromIntegral (min left 1048576)))
        case result of
          Left e | ioe_type e == EOF -> short
                 | otherwise -> throwIO (e :: IOException)
          Right chunk
            | B.null chunk -> short
            | otherwise -> send chunk >> loop (left - fromIntegral (B.length chunk))
  loop size

directoryEntries :: RawFilePath -> IO [RawFilePath]
directoryEntries path = bracket (openDirStream path) closeDirStream $ \stream -> do
  let loop acc = do
        entry <- readDirStream stream
        if B.null entry then pure (sort (reverse acc))
        else if entry == "." || entry == ".." then loop acc else loop (entry:acc)
  loop []
