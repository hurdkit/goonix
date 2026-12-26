{-# LANGUAGE GHC2024 #-}
{-# LANGUAGE OverloadedStrings #-}

-- A database which another connection holds: what a statement answers, how
-- long it waits, and what ends the wait.  Arguments: a directory to work
-- in, and the VFS, under which a writer keeps readers out: the default one
-- (\"-\") on the Hurd, dot-file locks elsewhere.
module Main (main) where

import Control.Concurrent (forkIO, newEmptyMVar, putMVar, takeMVar, threadDelay)
import Control.Exception (IOException, SomeException, bracket, displayException, try)
import Control.Monad (unless)
import qualified Data.ByteString.Char8 as C
import Data.IORef (modifyIORef', newIORef, readIORef, writeIORef)
import Data.List (isInfixOf)
import Goonix.Store.CaStore (initCaRecords)
import Goonix.Store.Database
import Goonix.Store.ReadOnly (Store (database), closeStore, openStore)
import System.Directory (createDirectoryIfMissing)
import System.Environment (getArgs)
import System.Exit (exitFailure)
import System.FilePath ((</>))
import System.IO (BufferMode (LineBuffering), hSetBuffering, stdout)
import System.Timeout (timeout)
import GHC.Clock (getMonotonicTime)

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  [directory, name] <- getArgs
  createDirectoryIfMissing True directory
  let vfs = if name == "-" then Nothing else Just name
      path = directory </> "db"
  failed <- newIORef (0 :: Int)
  let check label ok = do
        putStrLn ((if ok then "PASS: " else "FAIL: ") ++ label)
        unless ok (modifyIORef' failed (+ 1))
  bracket (openReadWriteIn vfs path) closeDatabase $ \writer ->
    bracket (openReadWriteIn vfs path) closeDatabase $ \reader -> do
      execute writer "create table t (v integer);" []
      execute writer "insert into t values (1);" []
      execute reader "pragma busy_timeout = 100;" []
      -- As a session keeps its statements: prepared once, used again.
      bracket (prepare reader "select v from t;") closeStatement $ \statement -> do
        before <- query reader statement []
        check "the statement answers" (before == [[Integer 1]])
        execute writer "begin exclusive;" []
        execute reader "begin;" []
        held <- try (query reader statement [])
        execute reader "rollback;" []
        check "it finds the database busy while another holds it"
          (either (\(DatabaseBusy _) -> True) (const False) held)
        execute writer "commit;" []
        after <- try (query reader statement [])
        check "the same statement answers once the other has let go"
          (either (\(_ :: SomeException) -> False) (== [[Integer 1]]) after)
        either (\(failure :: SomeException) -> putStrLn (displayException failure))
          (const (pure ())) after

        -- Another takes the database for some seconds.
        let held seconds action = do
              execute writer "begin exclusive;" []
              _ <- forkIO $ do
                threadDelay (round (seconds * 1000000 :: Double))
                execute writer "commit;" []
              action
            answers = either (\(_ :: SomeException) -> False) (== [[Integer 1]])
        waited <- held 1 (try (query reader statement []))
        check "a read waits until the other lets go" (answers waited)
        opened <- held 3 $ try $
          bracket (openReadWriteIn vfs path) closeDatabase $ \new ->
            queryValues new "select v from t;" []
        check "so does a connection which is being opened" (answers opened)
        session directory check
        creation directory check

        gone <- newIORef False
        told <- newIORef (0 :: Int)
        let waiter = Waiter (readIORef gone) (\_ -> modifyIORef' told (+ 1)) False
            goneAfter seconds = do
              writeIORef gone False
              forkIO (threadDelay (seconds * 1000000) >> writeIORef gone True)
            -- Which end a wait came to.
            saying :: String -> Maybe (Either IOException a) -> Bool
            saying why = maybe False (either (isInfixOf why . displayException) (const False))
        -- Told of after half a second; after a stop, two more are waited.
        setDatabaseWaitTimes 500000000 2000000000
        execute writer "begin exclusive;" []
        _ <- goneAfter 2
        ended <- timeout 30000000 (withWaiter waiter (try (query reader statement [])))
        check "a read's wait ends when its client has gone" (saying "client has gone" ended)
        count <- readIORef told
        check "the client was told of the wait once" (count == 1)
        _ <- goneAfter 2
        written <- timeout 30000000 $ withWaiter waiter $ try $ retryBusy $
          withTransaction reader (execute reader "insert into t values (2);" [])
        check "so does a write's" (saying "client has gone" written)
        execute writer "commit;" []

        endDatabaseWaits
        brief <- held 1 (try (query reader statement []))
        check "after a stop a short hold is still waited for" (answers brief)
        execute writer "begin exclusive;" []
        began <- getMonotonicTime
        stopped <- timeout 30000000 (try (query reader statement []))
        took <- subtract began <$> getMonotonicTime
        check "a stop ends a wait which goes on" (saying "daemon is stopping" stopped && took >= 2)
        writeIORef gone False
        began' <- getMonotonicTime
        refused <- timeout 30000000 $
          withWaiter waiter { waiterAtOnce = True } (try (query reader statement []))
        took' <- subtract began' <$> getMonotonicTime
        check "one of a client not yet let in ends at once" (saying "daemon is stopping" refused && took' < 2)
        execute writer "commit;" []
  count <- readIORef failed
  unless (count == 0) exitFailure

-- | The tables of a new database: one which breaks off on the way leaves none
-- behind, and what is there without a version file is completed.
creation :: FilePath -> (String -> Bool -> IO ()) -> IO ()
creation directory check = do
  let path = directory </> "created"
      first = "create table if not exists ValidPaths (v integer);"
      tables = withReadWrite path $ \db ->
        queryValues db "select name from sqlite_master where type = 'table' order by name;" []
  broken <- try (withReadWrite path (\db -> initializeSchemaSql db True (first <> "\nno statement;")))
  left <- tables
  check "a creation which breaks off leaves no table behind"
    (either (\(_ :: SomeException) -> null left) (const False) broken)
  withReadWrite path $ \db -> do
    execute db first []
    initializeSchemaSql db True (first <> "\ncreate table if not exists Refs (v integer);\n")
  completed <- tables
  check "one which a daemon left half done is completed"
    (completed == [[Bytes "Refs"], [Bytes "ValidPaths"]])

-- | As a session opens the store: its statements, then the record tables,
-- whose transaction rewrites a record of the old form, while another writes.
session :: FilePath -> (String -> Bool -> IO ()) -> IO ()
session directory check = do
  let databaseFile = directory </> "session" </> "db.sqlite"
      open = openStore (C.pack (directory </> "store")) databaseFile (C.pack (directory </> "state"))
  bracket open closeStore $ \store -> do
    initCaRecords store
    execute (database store)
      "insert into GoonixBuildRecords (resolvedHash, resolvedDerivation, output, path, origin, relocationChecked, signature) values ('h', 'd', 'out', 'p', 'o', 0, '(signature)');" []
  bracket (openReadWrite databaseFile) closeDatabase $ \other -> do
    execute other "begin immediate;" []
    committed <- newEmptyMVar
    _ <- forkIO (threadDelay 3000000 >> execute other "commit;" [] >> putMVar committed ())
    opened <- try $ bracket open closeStore $ \store -> do
      initCaRecords store
      queryValues (database store) "select count(*) from GoonixBuildRecords where substr(signature, 1, 1) = '(';" []
    either (\(failure :: SomeException) -> putStrLn (displayException failure))
      (const (pure ())) opened
    check "a session opens the store while another writes it"
      (either (\(_ :: SomeException) -> False) (== [[Integer 0]]) opened)
    -- Not closed under the thread which commits.
    takeMVar committed
