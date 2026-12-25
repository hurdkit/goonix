{-# LANGUAGE GHC2024 #-}
{-# LANGUAGE OverloadedStrings #-}
-- A database left in write-ahead-log mode, which an SQLite without shared
-- memory cannot read, is set back to a rollback journal, and what its log
-- held is in it.  Arguments: a directory to work in, the VFS of a writer,
-- which has shared memory, and the VFS which has none; "-" is the default.
module Main (main) where

import Control.Exception (IOException, bracket, try)
import Control.Monad (unless, when)
import qualified Data.ByteString as B
import Data.List (isInfixOf)
import Goonix.Store.Database
import System.Directory (copyFile, createDirectory, createDirectoryIfMissing, doesFileExist, removeFile)
import System.Environment (getArgs)
import System.Exit (exitFailure)
import System.IO (hFlush, stdout)

last' :: B.ByteString
last' = "the-last-transaction-of-a-killed-writer"

main :: IO ()
main = do
  [root, writerName, plainName] <- getArgs
  let named name = if name == "-" then Nothing else Just name
      writer = named writerName
      plain = named plainName
      at name = root <> "/" <> name
  createDirectoryIfMissing True root

  -- What a writer leaves which is killed with the last transactions in the
  -- log: the files are copied while it has them open.
  bracket (openReadWriteIn writer (at "live")) closeDatabase $ \db -> do
    execute db "pragma wal_autocheckpoint = 0;" []
    execute db "create table t (v text);" []
    execute db "insert into t values ('first');" []
    execute db "insert into t values (?);" [Bytes last']
    mapM_ (\name -> copyFile (at "live") (at name)
                    >> copyFile (at "live-wal") (at (name <> "-wal")))
      ["at-start", "at-open", "with-memory", "blocked", "default"]

  left <- inWalMode (at "at-start")
  check "the database of a killed writer is in write-ahead-log mode" left
  main' <- B.readFile (at "at-start")
  logged <- B.readFile (at "at-start-wal")
  check "its last transaction is in the log alone"
    (not (last' `B.isInfixOf` main') && last' `B.isInfixOf` logged)

  readable <- walLocksOut writer (at "with-memory")
  check "an SQLite with shared memory is not locked out" (not readable)
  locked <- walLocksOut plain (at "at-start")
  check "one without is locked out" locked

  setBackFromWal plain (at "at-start")
  repaired plain (at "at-start") "set back at the start"

  -- The open itself does the same.
  bracket (openReadWriteIn plain (at "at-open")) closeDatabase $ \_ -> pure ()
  repaired plain (at "at-open") "set back on open"

  -- A client turns write-ahead logging on while a connection is held.
  bracket (openReadWriteIn plain (at "held")) closeDatabase $ \held -> do
    execute held "create table t (v text);" []
    execute held "insert into t values ('first');" []
    bracket (openReadWriteIn writer (at "held")) closeDatabase $ \other ->
      execute other "insert into t values (?);" [Bytes last']
    turned <- inWalMode (at "held")
    check "a client has turned write-ahead logging on" turned
    bracket (openReadWriteIn plain (at "held")) closeDatabase $ \_ -> pure ()
    rows <- queryValues held "select v from t order by rowid;" []
    check "the next connection repairs it, and the held one reads again"
      (rows == [[Bytes "first"], [Bytes last']])

  -- A log which cannot be opened: the repair says so, and changes nothing.
  removeFile (at "blocked-wal") >> createDirectory (at "blocked-wal")
  before <- B.readFile (at "blocked")
  refused <- try (setBackFromWal plain (at "blocked"))
  after <- B.readFile (at "blocked")
  check "a log which cannot be opened is an error"
    (either (\(_ :: IOException) -> True) (const False) refused)
  check "which changes nothing" (before == after)
  opened <- try (openReadWriteIn plain (at "blocked"))
  check "and the open fails too"
    (either (\(_ :: IOException) -> True) (const False) opened)

  -- The system's default VFS, where it has shared memory, as the writer's:
  -- what it cannot open is not locked out by the log, and nothing is repaired.
  when (writerName == "-") $ do
    removeFile (at "default-wal") >> createDirectory (at "default-wal")
    kept <- B.readFile (at "default")
    lockedDefault <- walLocksOut Nothing (at "default")
    check "the default VFS is not locked out" (not lockedDefault)
    failed <- try (openReadWriteIn Nothing (at "default"))
    check "its open fails with its own error"
      (either (\(e :: IOException) -> "journal_mode = wal" `isInfixOf` show e)
        (const False) failed)
    same <- (== kept) <$> B.readFile (at "default")
    check "and the database is unchanged" same

  -- A database with a rollback journal is left alone.
  untouched <- walLocksOut plain (at "held")
  check "a rollback journal locks nobody out" (not untouched)
  where
    repaired plain path label = do
      wal <- inWalMode path
      check (label <> ": a rollback journal again") (not wal)
      logThere <- doesFileExist (path <> "-wal")
      check (label <> ": the log is gone") (not logThere)
      bracket (openReadWriteIn plain path) closeDatabase $ \db -> do
        rows <- queryValues db "select v from t order by rowid;" []
        check (label <> ": every transaction is there")
          (rows == [[Bytes "first"], [Bytes last']])

check :: String -> Bool -> IO ()
check label condition = do
  putStrLn ((if condition then "PASS " else "FAIL ") <> label)
  hFlush stdout
  unless condition exitFailure
