{-# LANGUAGE GHC2024 #-}
{-# LANGUAGE OverloadedStrings #-}
-- | An item made beside a valid path takes its place only together with its
-- registration: when that fails, the old item is back.  Run with "exchange"
-- where two names can be exchanged, and with "move" where they cannot (under
-- deny-renameat2), by daemon/test/replace-item.sh.
module Main (main) where

import Control.Exception (SomeException, displayException, try)
import Control.Monad (unless)
import Data.ByteString (ByteString)
import qualified Data.ByteString as B
import qualified Data.ByteString.Char8 as C
import Data.IORef (IORef, newIORef, readIORef, modifyIORef')
import Data.List (isInfixOf)
import System.Directory (createDirectoryIfMissing)
import System.Environment (getArgs)
import System.Exit (die)
import System.IO (hPutStrLn, stderr)
import qualified System.Posix.Files.ByteString as Files

import Goonix.Store.Files (besidePath, dropDamagedLinks, exchangePaths, putInPlace)
import Goonix.Store.Open (pathExists)
import Goonix.Store.Nar (hashNar, hashNarSize)
import Goonix.Store.Base32 (encodeBase32)
import Goonix.Store.Hash (hashDigest)
import Goonix.Store.ReadOnly (closeStore, openStore, queryPathHash, queryReferences)
import Goonix.Store.Writing (Item (..), pathContentsGood, registerItems, registerPath)

check :: IORef Int -> String -> Bool -> IO ()
check failures name ok = unless ok $ do
  hPutStrLn stderr ("FAIL " ++ name)
  modifyIORef' failures (+ 1)

main :: IO ()
main = do
  [mode, directory] <- getArgs
  let storeDir = C.pack directory <> "/store"
      stateDir = C.pack directory <> "/state"
      name part = storeDir <> "/" <> B.replicate 32 97 <> "-" <> part
  createDirectoryIfMissing True (C.unpack storeDir <> "/.links")
  createDirectoryIfMissing True (C.unpack stateDir)
  Files.setFileMode storeDir 0o755
  failures <- newIORef (0 :: Int)
  let ok = check failures
      write path text = do
        present <- pathExists path
        unless (not present) (Files.removeLink path)
        B.writeFile (C.unpack path) text
      content path = do
        present <- pathExists path
        if present then Just <$> B.readFile (C.unpack path) else pure Nothing
  store <- openStore storeDir (C.unpack (stateDir <> "/db.sqlite")) stateDir

  write (name "probe-a") "a"
  write (name "probe-b") "b"
  exchanged <- exchangePaths (name "probe-a") (name "probe-b")
  ok ("two names are exchanged in mode " ++ mode) (exchanged == (mode == "exchange"))

  let reference = name "reference"
      path = name "item"
      fresh = besidePath storeDir "new" path
      item new references = do
        (hash, size) <- hashNarSize new
        pure (Item path new hash size references "")
  write reference "referred to"
  (referenceHash, referenceSize) <- hashNarSize reference
  registerPath store reference referenceHash referenceSize [] ""
  write path "old"
  (oldHash, oldSize) <- hashNarSize path
  registerPath store path oldHash oldSize [reference] ""

  reports <- newIORef []
  let report line = modifyIORef' reports (line :)

  -- A registration that fails leaves what was there.
  write fresh "new"
  invalid <- item fresh [name "not-valid"]
  refused <- try (registerItems store report [invalid])
  ok "registration with an invalid reference fails"
    (either (\e -> "is not valid" `isInfixOf` displayException (e :: SomeException)) (const False) refused)
  content path >>= ok "the old item is back" . (== Just "old")
  content fresh >>= ok "the new item is where it was made" . (== Just "new")
  queryPathHash store path >>= ok "the old hash is registered" . (== hashDigest oldHash)
  queryReferences store path >>= ok "the old references are registered" . (== [reference])
  pathContentsGood store path >>= ok "the path is good"

  -- One that succeeds replaces the item, its hash and its references, and
  -- says that the result differs.
  replacement <- item fresh []
  registerItems store report [replacement]
  content path >>= ok "the new item is there" . (== Just "new")
  pathExists fresh >>= ok "nothing is left beside it" . not
  pathExists (besidePath storeDir "replaced" path) >>= ok "nothing is left of the old item" . not
  queryReferences store path >>= ok "the new item has its own references only" . null
  pathContentsGood store path >>= ok "the new item is good"
  readIORef reports >>= ok "one report of a different result"
    . (\lines' -> length lines' == 1 && all ("is not what was registered" `B.isInfixOf`) lines')

  -- A second name that cannot be given leaves what was there.
  missing <- try (putInPlace (name "no-such-item") path (besidePath storeDir "replaced" path))
  ok "putting a missing item in place fails" (either (const True) (const False)
    (missing :: Either SomeException (Maybe ByteString)))
  content path >>= ok "the path is as it was" . (== Just "new")
  ok "the old one is said to be kept"
    (mode == "exchange" || either (\e -> "the old one is kept" `isInfixOf` displayException e) (const False) missing)

  -- Missing and altered items are not good.
  write path "altered"
  pathContentsGood store path >>= ok "an altered item is not good" . not
  Files.removeLink path
  pathContentsGood store path >>= ok "a missing item is not good" . not

  -- A link of .links that no longer holds what its name says is removed
  -- before the files of a new item are replaced by it.
  let tree = name "tree"
      file = tree <> "/file"
      big = B.replicate 10000 98
  createDirectoryIfMissing True (C.unpack tree)
  write file big
  Files.setFileMode file 0o444
  digest <- encodeBase32 . hashDigest <$> hashNar file
  let link = storeDir <> "/.links/" <> digest
  write link big
  Files.setFileMode link 0o444
  dropDamagedLinks storeDir tree
  pathExists link >>= ok "a sound link stays"
  Files.setFileMode link 0o644
  B.writeFile (C.unpack link) (B.replicate 10000 99)
  Files.setFileMode link 0o444
  dropDamagedLinks storeDir tree
  pathExists link >>= ok "a damaged link is removed" . not

  closeStore store
  count <- readIORef failures
  unless (count == 0) (die ("replace-item (" ++ mode ++ "): " ++ show count ++ " failures"))
  putStrLn ("replace-item (" ++ mode ++ "): ok")
