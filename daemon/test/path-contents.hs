{-# LANGUAGE GHC2024 #-}
{-# LANGUAGE OverloadedStrings #-}
-- A path whose contents are not the registered ones, or cannot be read, is
-- damaged.  A daemon which has no descriptor left to read them with has found
-- nothing out about the path and says that: a repair would else replace it.
module Main (main) where

import Control.Exception (IOException, bracket, try)
import Control.Monad (unless)
import qualified Data.ByteString as B
import qualified Data.ByteString.Char8 as C
import Foreign.C.Error (Errno (..), eMFILE)
import GHC.IO.Exception (IOException (ioe_errno))
import Goonix.Store.Files (withTempRootFile)
import Goonix.Store.Hash (HashAlgorithm (SHA256))
import Goonix.Store.Nar (Nar (..), encodeNar)
import Goonix.Store.ReadOnly (closeStore, openStore)
import Goonix.Store.Settings (defaultSettings)
import Goonix.Store.Writing (addNarToStore, pathContentsGood)
import System.Directory (createDirectoryIfMissing)
import System.Environment (getArgs)
import System.Exit (exitFailure)
import qualified System.Posix.Files.ByteString as Files
import System.Posix.IO (closeFd, dup, stdError)
import System.Posix.Resource

main :: IO ()
main = do
  [root] <- getArgs
  let storeDir = C.pack root <> "/store"
      state = C.pack root <> "/state"
      dump = encodeNar (Directory [("d", Directory [("f", Regular False "contents")])])
  createDirectoryIfMissing True (C.unpack storeDir)
  createDirectoryIfMissing True (C.unpack state)
  bracket (openStore storeDir (root ++ "/state/db.sqlite") state) closeStore $ \store ->
    withTempRootFile (C.pack root <> "/state/temproot") (C.pack root <> "/state/gc.lock") $ \rootFd -> do
      path <- addNarToStore (defaultSettings True False) rootFd store "item" True SHA256 dump
      good <- pathContentsGood store path
      check "a path as it was registered is good" good

      -- No descriptor is left: the lowest free one is past the limit.
      limits <- getResourceLimit ResourceOpenFiles
      free <- dup stdError
      closeFd free
      setResourceLimit ResourceOpenFiles limits { softLimit = ResourceLimit (fromIntegral free) }
      short <- try (pathContentsGood store path)
      setResourceLimit ResourceOpenFiles limits
      case short of
        Left (failure :: IOException) | ioe_errno failure == Just (let Errno number = eMFILE in number) ->
          check "without descriptors the daemon says that it has none" True
        Left failure -> check ("without descriptors: " ++ show failure) False
        Right answer -> check ("without descriptors the path is not called good or damaged, but it is: " ++ show answer) False

      Files.setFileMode (path <> "/d/f") 0o644
      B.writeFile (C.unpack (path <> "/d/f")) "others"
      changed <- pathContentsGood store path
      check "a path with other contents is damaged" (not changed)

      B.writeFile (C.unpack (path <> "/d/f")) "contents"
      Files.setFileMode (path <> "/d") 0o755
      Files.createNamedPipe (path <> "/d/pipe") 0o600
      odd' <- pathContentsGood store path
      check "a path with a file of a type the store cannot hold is damaged" (not odd')

check :: String -> Bool -> IO ()
check label ok = do
  putStrLn ((if ok then "PASS " else "FAIL ") ++ label)
  unless ok exitFailure
