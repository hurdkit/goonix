{-# LANGUAGE GHC2024 #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE StrictData #-}

-- | Registration-time deduplication honours build-deduplicate, as C++
-- LocalStore::optimisePath honours autoOptimiseStore (which the daemon
-- defaults on and --disable-deduplication turns off): with the default,
-- two registered paths holding an identical file are hard-linked together;
-- with build-deduplicate=false they are not.
module Main (main) where

import Control.Exception (bracket)
import Control.Monad (unless)
import qualified Data.ByteString.Char8 as C
import Data.ByteString (ByteString)
import qualified Data.ByteString as B
import Goonix.Store.Files (withTempRootFile)
import Goonix.Store.Hash (HashAlgorithm (SHA256))
import Goonix.Store.Nar (Nar (..), encodeNar)
import Goonix.Store.ReadOnly (closeStore, openStore)
import Goonix.Store.Settings (Settings, defaultSettings, setSetting)
import Goonix.Store.Writing (addNarToStore)
import System.Directory (createDirectoryIfMissing)
import System.Environment (getArgs)
import System.Exit (exitFailure)
import qualified System.Posix.Files.ByteString as Files
import System.Posix.Temp (mkdtemp)

main :: IO ()
main = do
  args <- getArgs
  root <- case args of
    [] -> mkdtemp "/tmp/goonix-dedup-settings"
    [dir] -> pure dir
    _ -> error "usage: dedup-settings [TEMPORARY-ROOT]"
  let storeDir = C.pack root <> "/store"
      state = C.pack root <> "/state"
      big = B.replicate 9000 97
      dump = encodeNar (Directory [("f", Regular False big)])
  createDirectoryIfMissing True root
  createDirectoryIfMissing True (C.unpack storeDir)
  createDirectoryIfMissing True (C.unpack state)
  bracket (openStore storeDir (root ++ "/state/db.sqlite") state) closeStore $ \store ->
    withTempRootFile (C.pack root <> "/state/temproot") (C.pack root <> "/state/gc.lock") $ \rootFd -> do
      -- Default settings: the second registration links to the first.
      first <- addNarToStore (defaultSettings True False) rootFd store "first" True SHA256 dump
      second <- addNarToStore (defaultSettings True False) rootFd store "second" True SHA256 dump
      linked <- sameFile (first <> "/f") (second <> "/f")
      check "default settings hard-link identical files" linked
      -- build-deduplicate=false: no linking.  Fresh names and a fresh payload
      -- for the second pair, so the .links entry from the first pair cannot
      -- be what links them.
      let off = setSetting "build-deduplicate" "false" (defaultSettings True False)
          dump2 = encodeNar (Directory [("f", Regular False (B.replicate 9000 122))])
      third <- addNarToStore off rootFd store "third" True SHA256 dump2
      fourth <- addNarToStore off rootFd store "fourth" True SHA256 dump2
      unlinked <- not <$> sameFile (third <> "/f") (fourth <> "/f")
      check "build-deduplicate=false leaves identical files unlinked" unlinked

sameFile :: ByteString -> ByteString -> IO Bool
sameFile a b = do
  sa <- Files.getSymbolicLinkStatus a
  sb <- Files.getSymbolicLinkStatus b
  pure (Files.fileID sa == Files.fileID sb && Files.fileID sa /= 0)

check :: String -> Bool -> IO ()
check label ok = do
  putStrLn ((if ok then "PASS " else "FAIL ") ++ label)
  unless ok exitFailure
