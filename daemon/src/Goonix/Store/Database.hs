{-# LANGUAGE GHC2024 #-}
{-# LANGUAGE CPP #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE StrictData #-}

-- Small SQLite FFI for the daemon's exact schema.  No text conversion is
-- used for paths: SQLite values are copied as bytes, as in the C++ daemon.
module Goonix.Store.Database
  ( Database
  , Statement
  , Value (..)
  , openReadOnly
  , openReadWrite
  , openReadWriteIn
  , inWalMode
  , walLocksOut
  , setBackFromWal
  , initializeSchemaSql
  , closeDatabase
  , withDatabaseLock
  , withSchemaLock
  , withReadOnly
  , withReadWrite
  , execute
  , DatabaseBusy (..)
  , retryBusy
  , Waiter (..)
  , withWaiter
  , endDatabaseWaits
  , setDatabaseWaitTimes
  , withTransaction
  , withRegistration
  , prepare
  , closeStatement
  , withStatement
  , bindValues
  , query
  , queryValues
  , queryRows
  , databaseError
  ) where

import Control.Exception (Exception (displayException), Handler (..), IOException, bracket, catch, catches, finally, mask, onException, throwIO, try)
import Control.Concurrent (ThreadId, myThreadId, threadDelay)
import Control.Concurrent.MVar (MVar, newMVar, withMVar)
import Control.Concurrent.STM (STM, TVar, atomically, modifyTVar', newTVarIO, orElse, readTVar, registerDelay, retry, writeTVar)
import qualified Control.Concurrent.STM as STM
import Control.Monad (unless, when)
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef, writeIORef)
import qualified Data.Map.Strict as Map
import Data.ByteString (ByteString)
import qualified Data.ByteString as B
import qualified Data.ByteString.Char8 as C
import Data.Int (Int64)
import Data.Word (Word64)
import System.IO.Unsafe (unsafePerformIO)
import Foreign.C.String (CString, peekCString, withCString)
import Foreign.C.Types (CInt (..), CLLong (..), CUChar (..))
import Foreign.Marshal.Alloc (alloca, free, mallocBytes)
import Foreign.Ptr (FunPtr, Ptr, castPtr, castPtrToFunPtr, intPtrToPtr, nullPtr)
import Foreign.Storable (peek)
import GHC.Clock (getMonotonicTimeNSec)
import Goonix.Failure (logLine)
import System.IO (IOMode (ReadMode), withBinaryFile)

-- First field: the sqlite3 handle; second: per-handle lock owner (ThreadId
-- and nesting depth, which serializes statements of one handle); third:
-- whether the handle's VFS lacks shared memory, so its handles take one turn.
data Database = Database (Ptr ()) !(TVar (Maybe (ThreadId, Int))) !Bool
data Statement = Statement ByteString (Ptr ()) (TVar (Maybe (ThreadId, Int)))

data DatabaseBusy = DatabaseBusy !String deriving (Show)
instance Exception DatabaseBusy where
  displayException (DatabaseBusy message) = message

data Value = Integer !Int64 | Bytes !ByteString | Null
  deriving (Eq, Ord, Show)

-- Distinct client Store values have distinct SQLite handles.  Their one-time
-- schema check/creation must still be atomic across those handles: another
-- thread can prepare a statement after ValidPaths appears but before Refs or
-- DerivationOutputs has been created.
{-# NOINLINE schemaLock #-}
schemaLock :: MVar ()
schemaLock = unsafePerformIO (newMVar ())

-- Cover SQLite's WAL setup as well as schema and statement creation.  Opening
-- separate handles concurrently can otherwise return SQLITE_BUSY before the
-- per-handle lock exists.
withSchemaLock :: IO a -> IO a
withSchemaLock = withMVar schemaLock . const

-- The calls that can WAIT or take a lock are `ccall safe'; the pure accessors
-- below stay `unsafe'.  The daemon is -threaded -N: an unsafe foreign call holds
-- its GHC capability until it returns, and the next GC needs EVERY capability to
-- stop.  Two client connections (or a connection and a build goal) each open their
-- OWN SQLite handle, and SQLite WAL allows only one writer.  While one handle holds
-- an uncommitted write transaction, another handle's sqlite3_step hits SQLITE_BUSY
-- and sleeps in the busy handler (up to the busy_timeout).  If that sleep were
-- inside an unsafe call it would hold its capability, the GC would stop the thread
-- that must run the first handle's commit, and the whole process would freeze until
-- the timeout — then the insert fails with DatabaseBusy.  A safe call runs the sleep
-- on its own OS thread and releases the capability, so GC proceeds, the holder
-- commits, and the waiting step succeeds.  That is what C++ gets from running each
-- client in its own process.
--
-- Which calls are safe, from the SQLite source (sqlite-src-3530300):
--   step      vdbeapi.c: sqlite3_mutex_enter(db->mutex); sqlite3Step runs the VM,
--             whose write/commit path invokes the busy handler (pager_wait_on_lock,
--             walBusyLock) and can sleep.
--   prepare_v2 prepare.c: sqlite3LockAndPrepare takes db->mutex and reads the schema
--             (a shared lock on the database file).
--   open_v2   main.c: openDatabase takes db->mutex and sqlite3BtreeOpen opens/locks
--             the database file.
--   close_v2  main.c: sqlite3Close -> sqlite3LeaveMutexAndCloseZombie can checkpoint
--             the WAL (sqlite3WalCheckpoint's walBusyLock) before freeing the handle.
--   reset / finalize  vdbeapi.c: both take db->mutex and call sqlite3VdbeReset, which
--             calls sqlite3VdbeHalt when the VM is mid-run (vdbeaux.c:3598); Halt runs
--             vdbeCommit / sqlite3VdbeCloseStatement — the commit/rollback path that
--             can block on a lock.  So they CAN take a lock and wait; made safe too.
-- The accessors (column_*, bind_*, clear_bindings, errmsg, busy_timeout, complete)
-- only read or copy already-held state under the caller's per-handle lock and never
-- wait on another connection, so they stay unsafe (no capability hand-off cost).
foreign import ccall safe "sqlite3_open_v2"
  c_open :: CString -> Ptr (Ptr ()) -> CInt -> CString -> IO CInt
foreign import ccall safe "sqlite3_close_v2"
  c_close :: Ptr () -> IO CInt
foreign import ccall unsafe "sqlite3_errmsg"
  c_errmsg :: Ptr () -> IO CString
foreign import ccall unsafe "sqlite3_errcode"
  c_errcode :: Ptr () -> IO CInt
foreign import ccall unsafe "sqlite3_get_autocommit"
  c_get_autocommit :: Ptr () -> IO CInt
foreign import ccall safe "sqlite3_prepare_v2"
  c_prepare :: Ptr () -> CString -> CInt -> Ptr (Ptr ()) -> Ptr CString -> IO CInt
foreign import ccall safe "sqlite3_finalize"
  c_finalize :: Ptr () -> IO CInt
foreign import ccall safe "sqlite3_reset"
  c_reset :: Ptr () -> IO CInt
foreign import ccall unsafe "sqlite3_clear_bindings"
  c_clear_bindings :: Ptr () -> IO CInt
foreign import ccall unsafe "sqlite3_bind_null"
  c_bind_null :: Ptr () -> CInt -> IO CInt
foreign import ccall unsafe "sqlite3_bind_int64"
  c_bind_int64 :: Ptr () -> CInt -> CLLong -> IO CInt
foreign import ccall unsafe "sqlite3_bind_text64"
  c_bind_text :: Ptr () -> CInt -> CString -> Word64 -> FunPtr (Ptr () -> IO ()) -> CUChar -> IO CInt
foreign import ccall safe "sqlite3_step"
  c_step :: Ptr () -> IO CInt
foreign import ccall unsafe "sqlite3_column_count"
  c_column_count :: Ptr () -> IO CInt
foreign import ccall unsafe "sqlite3_column_type"
  c_column_type :: Ptr () -> CInt -> IO CInt
foreign import ccall unsafe "sqlite3_column_int64"
  c_column_int64 :: Ptr () -> CInt -> IO CLLong
foreign import ccall unsafe "sqlite3_column_blob"
  c_column_blob :: Ptr () -> CInt -> IO (Ptr CUChar)
foreign import ccall unsafe "sqlite3_column_bytes"
  c_column_bytes :: Ptr () -> CInt -> IO CInt
foreign import ccall unsafe "sqlite3_busy_timeout"
  c_busy_timeout :: Ptr () -> CInt -> IO CInt
foreign import ccall unsafe "sqlite3_complete"
  c_complete :: CString -> IO CInt

-- SQLITE_TRANSIENT makes SQLite copy bound byte strings before this returns.
transient :: FunPtr (Ptr () -> IO ())
transient = castPtrToFunPtr (intPtrToPtr (-1))

openReadOnly :: FilePath -> IO Database
openReadOnly = openDatabase Nothing 0x1

-- | Create the tables of a store database which has none.  In one transaction:
-- another daemon finds all of them or none, and so does the next one when this
-- one is killed on the way.  NEW says that no daemon has yet told that they are
-- complete, by the version file: then the statements, which leave alone what
-- is there, are run in any case, as C++ does.
initializeSchemaSql :: Database -> Bool -> ByteString -> IO ()
initializeSchemaSql db new sql = do
  there <- if new then pure False else not . null <$>
    queryValues db "select name from sqlite_master where type='table' and name='ValidPaths';" []
  unless there $ retryBusy $ withTransaction db $
    mapM_ (\statement -> unless (B.null (B.dropWhile (<= 32) statement)) (execute db statement []))
      (completeStatements sql)

completeStatements :: ByteString -> [ByteString]
completeStatements input = go input B.empty []
  where
    go rest current acc
      | B.null rest = reverse (if B.null current then acc else current:acc)
      | otherwise =
          let (line, remainder) = B.break (== 59) rest
              current' = current <> line
          in if B.null remainder
               then reverse (current':acc)
               else do
                 let candidate = current' <> ";"
                 if completeSql candidate
                   then go (B.drop 1 remainder) B.empty (candidate:acc)
                   else go (B.drop 1 remainder) candidate acc
    completeSql bytes = unsafePerformIO (B.useAsCString bytes c_complete) /= 0

openReadWrite :: FilePath -> IO Database
openReadWrite = openReadWriteIn Nothing

-- | As 'openReadWrite', through the named SQLite VFS.  A client can turn
-- write-ahead logging on while the daemon runs: a database which cannot be
-- read for that is set back, and opened again.  When that fails too, the
-- failure of the open is the one to tell.
openReadWriteIn :: Maybe String -> FilePath -> IO Database
openReadWriteIn vfs path =
  openDatabase vfs 0x6 path `catch` \(failure :: IOException) -> do
    repaired <- repair `catches`
      [ Handler $ \(again :: IOException) -> kept (displayException again)
      , Handler $ \(DatabaseBusy again) -> kept again ]
    unless repaired (throwIO failure)
    openDatabase vfs 0x6 path
  where
    repair = do
      lockedOut <- walLocksOut vfs path
      when lockedOut (setBackFromWal vfs path)
      pure lockedOut
    kept reason = False <$ logLine (C.pack
      ("guix-daemon: cannot set the store database back from write-ahead-log mode: " ++ reason))

openDatabase :: Maybe String -> CInt -> FilePath -> IO Database
openDatabase vfs flags path = do
  db@(Database handle _ _) <- openHandle vfs flags path
  -- A connection which cannot be set up is closed again: the database's
  -- log is opened only here, which can fail for want of a descriptor.
  -- One attempt is short: what waits is 'retryBusy', which between two
  -- attempts sees whether the wait is to end.
  (do check db =<< c_busy_timeout handle 1000
      execute db "pragma foreign_keys = on;" []
      execute db "pragma main.journal_mode = wal;" []) `onException` c_close handle
  pure db

-- | A handle, on which nothing has been run yet.
openHandle :: Maybe String -> CInt -> FilePath -> IO Database
openHandle vfs flags path = do
  database <- mallocBytes 8
  result <- withCString path $ \name ->
    maybe ($ nullPtr) withCString vfs $ \chosen -> c_open name database flags chosen
  handle <- peek database
  free database
  lock <- newTVarIO Nothing
  let noWalVfs = lacksSharedMemory vfs
  if result /= 0 || handle == nullPtr
    then do
      message <- if handle == nullPtr then pure "cannot open SQLite database"
        else databaseError (Database handle lock noWalVfs)
      _ <- if handle == nullPtr then pure 0 else c_close handle
      throwIO (userError message)
    else pure (Database handle lock noWalVfs)

-- | Whether the database at PATH is in write-ahead-log mode: the versions
-- needed to write and to read it, at offsets 18 and 19 of its header, are 2.
inWalMode :: FilePath -> IO Bool
inWalMode path = do
  header <- try (withBinaryFile path ReadMode (`B.hGet` 20))
  pure $ case header of
    Right bytes -> B.length bytes == 20 && (B.index bytes 18 == 2 || B.index bytes 19 == 2)
    Left (_ :: IOException) -> False

-- | Whether the SQLite of a VFS can lack memory which processes share, and so
-- be unable to read a database in write-ahead-log mode.  The default one does
-- on the Hurd alone: elsewhere it reads such a database, and when it says that
-- it cannot open one, the reason is another, a lack of descriptors for one.  A
-- VFS named is taken to lack it.
lacksSharedMemory :: Maybe String -> Bool
lacksSharedMemory (Just _) = True
#if defined(gnu_HOST_OS)
lacksSharedMemory Nothing = True
#else
lacksSharedMemory Nothing = False
#endif

-- | Whether the database at PATH cannot be read because it is in
-- write-ahead-log mode: that needs memory which processes share, and the
-- Hurd's SQLite has none.  A client with another SQLite can leave it so.
walLocksOut :: Maybe String -> FilePath -> IO Bool
walLocksOut vfs path = do
  wal <- if lacksSharedMemory vfs then inWalMode path else pure False
  if not wal then pure False else
    bracket (openHandle vfs 0x2 path) closeDatabase $ \db@(Database handle _ _) -> do
      check db =<< c_busy_timeout handle 60000
      answer <- try (execute db "pragma main.schema_version;" [])
      case answer of
        Right () -> pure False
        -- SQLITE_CANTOPEN
        Left (_ :: IOException) -> (== 14) <$> c_errcode handle

-- | Set a database in write-ahead-log mode back to a rollback journal.  In
-- exclusive locking mode SQLite needs no shared memory: it reads the log,
-- writes into the database what the log holds, and removes it.
setBackFromWal :: Maybe String -> FilePath -> IO ()
setBackFromWal vfs path =
  bracket (openHandle vfs 0x2 path) closeDatabase $ \db@(Database handle _ _) -> do
    check db =<< c_busy_timeout handle 60000
    -- One attempt each: a repair which another keeps from the database is
    -- reported, not waited for.
    let once sql = bracket (prepareOnce db sql) closeStatement $ \statement ->
          queryOnce db statement []
    _ <- once "pragma main.locking_mode = exclusive;"
    mode <- once "pragma main.journal_mode = delete;"
    unless (mode == [[Bytes "delete"]]) $
      throwIO (userError ("the journal mode was not changed: " ++ show mode))
    logLine "guix-daemon: the store database was in write-ahead-log mode, which cannot be read here; it has a rollback journal again"

-- | One FIFO turn for the whole process on a database whose VFS lacks shared
-- memory (`lacksSharedMemory`: the Hurd's default VFS, or `unix-dotfile` in
-- tests), where SQLite takes exclusive `flock` locks and sleeping retries of
-- contending threads starve one thread for seconds.  With WAL only path
-- registrations take this turn, leaving readers free to run.
-- One turn for the whole process, across every handle of it, because the
-- daemon is one process and its many handles (one per connection and build
-- goal) share that database.  A thread that holds the turn re-enters without
-- queueing; other threads take a ticket in order of arrival and are served in
-- order of ticket.  A thread killed while waiting or while holding the turn
-- leaves nothing behind: the cleanup removes its ticket from the queue and
-- releases the holder if it still is the holder.
data TurnQueue = TurnQueue
  { tqNext :: !(TVar Int)                      -- last ticket handed out
  , tqQueue :: !(TVar [Int])                   -- tickets still waiting, FIFO
  , tqHolder :: !(TVar (Maybe (ThreadId, Int))) -- holder ThreadId and nesting depth
  , tqGen :: !(TVar Int)                       -- bumped to wake waiting threads
  }

{-# NOINLINE processTurn #-}
processTurn :: TurnQueue
processTurn = unsafePerformIO $ TurnQueue
  <$> newTVarIO 0 <*> newTVarIO [] <*> newTVarIO Nothing <*> newTVarIO 0

-- | Wake process-turn waiters after `endDatabaseWaits` or a change of the wait
-- times, so a stop is acted on without waiting out the rest of a slice.
wakeTurnWaiters :: IO ()
wakeTurnWaiters = atomically $ modifyTVar' (tqGen processTurn) (+ 1)

withProcessTurn :: IO a -> IO a
withProcessTurn action = mask $ \restore -> do
  self <- myThreadId
  -- Fast path, one STM transaction and no timer: re-enter if we already hold
  -- the turn, or take it at once if it is free and nobody queues.
  immediate <- atomically $ do
    holder <- readTVar (tqHolder processTurn)
    case holder of
      Just (h, depth) | h == self -> do
        writeTVar (tqHolder processTurn) (Just (self, depth + 1))
        pure True
      Nothing -> do
        q <- readTVar (tqQueue processTurn)
        case q of
          [] -> do
            writeTVar (tqHolder processTurn) (Just (self, 1))
            pure True
          _ -> pure False
      _ -> pure False
  if immediate
    then restore action `finally` atomically (releaseHolder self)
    else do
      began <- getMonotonicTimeNSec
      ticket <- atomically $ do
        n <- readTVar (tqNext processTurn)
        let t = n + 1
        writeTVar (tqNext processTurn) t
        modifyTVar' (tqQueue processTurn) (\q -> q ++ [t])
        pure t
      let loop toldOnce = do
            gen <- atomically $ readTVar (tqGen processTurn)
            timer <- registerDelay 50000   -- 50 ms slices for gone / grace / notice
            gotIt <- restore $ atomically $
              (True <$ grantTicketSTM self ticket) `orElse`
              (False <$ wakeOnly gen timer)
            if gotIt
              then restore action
              else do
                (told', problem) <- databaseWaitProblem toldOnce began
                case problem of
                  Just message -> throwIO (userError message)
                  Nothing -> loop told'
      loop False `finally` atomically (cleanupTicket self ticket)
  where
    grantTicketSTM :: ThreadId -> Int -> STM ()
    grantTicketSTM self ticket = do
      holder <- readTVar (tqHolder processTurn)
      case holder of
        Just _ -> STM.retry
        Nothing -> do
          q <- readTVar (tqQueue processTurn)
          case q of
            (h : rest) | h == ticket -> do
              writeTVar (tqQueue processTurn) rest
              writeTVar (tqHolder processTurn) (Just (self, 1))
            _ -> STM.retry

    wakeOnly :: Int -> TVar Bool -> STM ()
    wakeOnly gen timer = do
      g <- readTVar (tqGen processTurn)
      fired <- readTVar timer
      unless (g /= gen || fired) STM.retry

    cleanupTicket :: ThreadId -> Int -> STM ()
    cleanupTicket self ticket = do
      modifyTVar' (tqQueue processTurn) (filter (/= ticket))
      releaseHolder self

    releaseHolder :: ThreadId -> STM ()
    releaseHolder self = do
      holder <- readTVar (tqHolder processTurn)
      case holder of
        Just (h, depth) | h == self ->
          writeTVar (tqHolder processTurn) (if depth > 1 then Just (self, depth - 1) else Nothing)
        _ -> pure ()

-- | The checks a database wait makes, shared by `retryBusy` and a thread
-- waiting for the process turn: whether its client has gone, whether the
-- daemon is to stop (at once for `waiterAtOnce`, after the grace time
-- otherwise), and being told of once after `notice`.  Returns whether the
-- notice was given and, when the wait must end, why.  Run outside
-- `atomically`, since `waiterGone`, `logLine` and `waiterTell` are IO actions.
databaseWaitProblem :: Bool -> Word64 -> IO (Bool, Maybe String)
databaseWaitProblem told began = do
  now <- getMonotonicTimeNSec
  (notice, grace) <- readIORef waitTimes
  waiter <- Map.lookup <$> myThreadId <*> readIORef waiters
  gone <- maybe (pure False) waiterGone waiter
  if gone then pure (told, Just "the client has gone while its request waited for the store database")
  else do
    ending <- readIORef waitsEnding
    if ending && (maybe False waiterAtOnce waiter || now - began >= grace)
      then pure (told, Just "the daemon is stopping, and the store database is still held")
      else do
        let tell = not told && now - began >= notice
        when tell $ do
          let line = "guix-daemon: waiting for the store database, which another connection or program holds"
          logLine line
          mapM_ (`waiterTell` line) waiter
        pure (told || tell, Nothing)

withHandleLock :: Database -> IO a -> IO a
withHandleLock (Database _ owner _) action = bracket acquire release (const action)
  where
    acquire = do
      self <- myThreadId
      atomically $ do
        current <- readTVar owner
        case current of
          Nothing -> writeTVar owner (Just (self, 1))
          Just (held, count) | held == self -> writeTVar owner (Just (self, count + 1))
          _ -> retry
      pure self
    release self = atomically $ do
      current <- readTVar owner
      case current of
        Just (held, count) | held == self && count > 1 -> writeTVar owner (Just (self, count - 1))
        Just (held, 1) | held == self -> writeTVar owner Nothing
        _ -> pure ()

withDatabaseLock :: Database -> IO a -> IO a
withDatabaseLock database@(Database _ _ noWalVfs) action
  | noWalVfs = withProcessTurn (withHandleLock database action)
  | otherwise = withHandleLock database action

-- | Closing takes only the handle's own lock, never the process turn and never
-- throws: a closed session's cleanup must finish its descriptors even while
-- another thread has the turn and even when this client has gone.  With a
-- rollback journal SQLite takes no lock to close a handle with no open
-- transaction, and `withDatabaseLock` keeps transactions inside the turn.
closeDatabase :: Database -> IO ()
closeDatabase database@(Database handle _ _) = withHandleLock database $ do
  _ <- c_close handle
  pure ()

withReadOnly :: FilePath -> (Database -> IO a) -> IO a
withReadOnly path = bracket (openReadOnly path) closeDatabase

withReadWrite :: FilePath -> (Database -> IO a) -> IO a
withReadWrite path = bracket (openReadWrite path) closeDatabase

execute :: Database -> ByteString -> [Value] -> IO ()
execute database sql values = withStatement database sql $ \statement -> do
  _ <- query database statement values
  pure ()

withTransaction :: Database -> IO a -> IO a
withTransaction database action = withDatabaseLock database $ do
  execute database "begin;" []
  (action >>= \result -> execute database "commit;" [] >> pure result)
    `onException` execute database "rollback;" []

-- | Take turns before the first read of a registration.  In WAL mode a
-- second writer can otherwise commit between that read and the first write,
-- forcing the whole transaction to start again after a busy wait.  The
-- other VFSs already take the turn in withDatabaseLock.  Keep retryBusy
-- outside the turn for conflicts with other processes and other writers.
withRegistration :: Database -> IO a -> IO a
withRegistration database@(Database _ _ noWalVfs) action
  | noWalVfs = withTransaction database action
  | otherwise = withProcessTurn (withTransaction database action)

-- | What a thread's wait for a busy database has to know of its client:
-- whether it has hung up, where a line for it goes, and whether a stop of the
-- daemon ends the wait at once, the client having asked for nothing yet.
data Waiter = Waiter
  { waiterGone :: IO Bool
  , waiterTell :: ByteString -> IO ()
  , waiterAtOnce :: Bool
  }

{-# NOINLINE waiters #-}
waiters :: IORef (Map.Map ThreadId Waiter)
waiters = unsafePerformIO (newIORef Map.empty)

-- | Run ACTION with WAITER for the client of this thread's waits.  A thread
-- without one, a build goal's, has its wait ended by being cancelled.
withWaiter :: Waiter -> IO a -> IO a
withWaiter waiter action = do
  self <- myThreadId
  let set entry = atomicModifyIORef' waiters $ \table ->
        (Map.alter (const entry) self table, Map.lookup self table)
  bracket (set (Just waiter)) set (const action)

{-# NOINLINE waitsEnding #-}
waitsEnding :: IORef Bool
waitsEnding = unsafePerformIO (newIORef False)

-- | How long a wait lasts before it is told of, and how long one may still
-- last once the daemon is to stop, in nanoseconds.
{-# NOINLINE waitTimes #-}
waitTimes :: IORef (Word64, Word64)
waitTimes = unsafePerformIO (newIORef (60 * 1000000000, 10 * 1000000000))

setDatabaseWaitTimes :: Word64 -> Word64 -> IO ()
setDatabaseWaitTimes notice grace = writeIORef waitTimes (notice, grace) >> wakeTurnWaiters

-- | The daemon is to stop: a wait for a busy database, which another program
-- could make endless, now ends.  What holds the database for a moment, as
-- another of the daemon's own connections does, is still waited for.
endDatabaseWaits :: IO ()
endDatabaseWaits = writeIORef waitsEnding True >> wakeTurnWaiters

-- | Retry a database action for as long as it fails with SQLITE_BUSY/LOCKED, as
-- the C++ daemon's retrySQLite (sqlite.hh) does: `while (true) { try ... catch
-- (SQLiteBusy &) {} }`.  Each client connection and each build goal opens its OWN
-- handle, and WAL permits one writer, so concurrent registrations and GC
-- invalidations routinely meet a busy database; the busy_timeout bounds each
-- sqlite3_step, and what still returns BUSY must be tried again, not surfaced to
-- the client as DatabaseBusy.  A statement outside a transaction is retried by
-- itself ('query', 'prepare'), a transaction as a whole.  C++ sleeps a random
-- <= 0.1s before retrying (throwSQLiteError, sqlite.cc) so competing writers do
-- not retry in lockstep.  Without a random package we take the low bits of the
-- monotonic nanosecond clock (GHC.Clock.getMonotonicTimeNSec): they differ on
-- every call and between threads, unlike a thread-id hash (nearly constant) or
-- attempt*37 (identical at the same attempt), which would still let competing
-- writers retry in lockstep.  Only DatabaseBusy is retried; any other exception
-- propagates.  The retry is unbounded as in C++, for a client which is there: it
-- ends when that client has gone, or when the daemon is stopping, and after a
-- minute it is told of once, in the daemon's log and to the client.
retryBusy :: IO a -> IO a
retryBusy action = try action >>= \case
  Right value -> pure value
  Left (_ :: DatabaseBusy) -> getMonotonicTimeNSec >>= again False
  where
    again told began = do
      (told', problem) <- databaseWaitProblem told began
      case problem of
        Just message -> throwIO (userError message)
        Nothing -> do
          now <- getMonotonicTimeNSec
          let jitter = fromIntegral (now `mod` 100)   -- 0..99, varied per call
          threadDelay (1000 + jitter * 1000)          -- 1..100 ms, as C++ <= 0.1s
          try action >>= \case
            Right value -> pure value
            Left (_ :: DatabaseBusy) -> again told' began

-- | Outside a transaction a statement which finds the database busy holds
-- nothing of it and is run again; inside one the whole transaction is.
alone :: Database -> IO a -> IO a
alone database@(Database handle _ _) action = do
  outside <- withDatabaseLock database ((/= 0) <$> c_get_autocommit handle)
  -- Outside a transaction the turn is held for ONE attempt only: a thread
  -- retrying a busy statement must release it between attempts so the holder
  -- (even one on this handle that ran `begin' earlier) can commit and let go.
  if outside then retryBusy (withDatabaseLock database action) else withDatabaseLock database action

prepare :: Database -> ByteString -> IO Statement
prepare database sql = alone database (prepareOnce database sql)

prepareOnce :: Database -> ByteString -> IO Statement
prepareOnce database@(Database handle lock _) sql = withDatabaseLock database $
  alloca $ \statement -> do
    result <- B.useAsCStringLen sql $ \(text, len) ->
      c_prepare handle text (fromIntegral len) statement nullPtr
    pointer <- peek statement
    if result == 5 || result == 6
      then throwIO (DatabaseBusy ("SQLite prepare `" ++ C.unpack sql ++ "': database is busy"))
      else if result /= 0 || pointer == nullPtr
        then databaseError database >>= \message -> throwIO (userError ("SQLite prepare `" ++ C.unpack sql ++ "': " ++ message))
        else pure (Statement sql pointer lock)

closeStatement :: Statement -> IO ()
closeStatement (Statement _ statement _) = do
  _ <- c_finalize statement
  pure ()

withStatement :: Database -> ByteString -> (Statement -> IO a) -> IO a
withStatement database sql = bracket (prepare database sql) closeStatement

bindValues :: Database -> Statement -> [Value] -> IO ()
bindValues database statement values = do
  -- What sqlite3_reset returns is the failure of the step before it, which
  -- was told then; the statement is reset in any case.
  _ <- c_reset (statementPtr statement)
  check database =<< c_clear_bindings (statementPtr statement)
  mapM_ bind (zip [1..] values)
  where
    bind (index, value) = case value of
      Null -> check database =<< c_bind_null (statementPtr statement) index
      Integer number -> check database =<< c_bind_int64 (statementPtr statement) index (fromIntegral number)
      Bytes bytes -> B.useAsCStringLen bytes $ \(pointer, len) ->
        check database =<< c_bind_text (statementPtr statement) index pointer (fromIntegral len) transient 1

query :: Database -> Statement -> [Value] -> IO [[Value]]
query database statement values = alone database (queryOnce database statement values)

queryOnce :: Database -> Statement -> [Value] -> IO [[Value]]
queryOnce database statement values = withDatabaseLock database $ do
  bindValues database statement values
  rows statement []
  where
    rows current@(Statement sql handle lock) acc = do
      result <- c_step handle
      case result of
        100 -> do
          count <- c_column_count handle
          row <- mapM (column handle) [0 .. count - 1]
          rows (Statement sql handle lock) (row:acc)
        101 -> pure (reverse acc)
        _ | result == 5 || result == 6 -> throwIO (DatabaseBusy ("SQLite step `" ++ C.unpack sql ++ "': database is busy"))
          | otherwise -> databaseError database >>= \message -> throwIO (userError ("SQLite step `" ++ C.unpack sql ++ "': " ++ message))

column :: Ptr () -> CInt -> IO Value
column statement index = do
  kind <- c_column_type statement index
  case kind of
    1 -> Integer . fromIntegral <$> c_column_int64 statement index
    5 -> pure Null
    _ -> do
      pointer <- c_column_blob statement index
      size <- c_column_bytes statement index
      if size < 0 || (size > 0 && pointer == nullPtr)
        then throwIO (userError "invalid SQLite column value")
        else Bytes <$> B.packCStringLen (castPtr pointer, fromIntegral size)

queryValues :: Database -> ByteString -> [Value] -> IO [[Value]]
queryValues database sql values = withStatement database sql $ \statement ->
  query database statement values

queryRows :: Database -> ByteString -> [Value] -> IO [[ByteString]]
queryRows database sql values = do
  rows <- queryValues database sql values
  pure (map (map bytes) rows)
  where
    bytes (Bytes value) = value
    bytes Null = B.empty
    bytes (Integer value) = error ("integer SQLite value where bytes expected: " ++ show value)

statementPtr :: Statement -> Ptr ()
statementPtr (Statement _ pointer _) = pointer

check :: Database -> CInt -> IO ()
check database result
  | result == 0 = pure ()
  | otherwise = databaseError database >>= throwIO . userError

databaseError :: Database -> IO String
databaseError (Database handle _ _) = do
  message <- c_errmsg handle
  if message == nullPtr then pure "unknown SQLite error" else peekCString message
