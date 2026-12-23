{-# LANGUAGE GHC2024 #-}
{-# LANGUAGE OverloadedStrings #-}
-- | Regression for copyLog under client cancel / vanished client.
--
-- The bug: buildDerivationNow closes the builder-log read handle under the
-- detached copyLog thread on its onException path (and again after the
-- drained wait).  When the client cancels mid-build, copyLog's blocked
-- hGetSome then fails with IllegalOperation ("handle is not open for
-- reading"); uncaught in the forked logger thread, GHC printed the
-- exception and a backtrace to the daemon log after an otherwise
-- successful build (guest iter-20).  A vanished client likewise fails
-- traceOutput with EPIPE.
--
-- The fix distinguishes those two "nobody is listening" cases (closed
-- handle, EPIPE) - treated as EOF, quietly - from real log failures,
-- which must stay visible.  This test pins all three:
--   1. handle closed under a blocked copyLog  -> returns quietly;
--   2. traceOutput throws EPIPE mid-stream    -> returns quietly;
--   3. reading a write-only handle (a real read error)
--      -> the IOException still propagates.
-- Before the fix, cases 1-2 throw (FAIL); after, they return (PASS).
module Main (main) where

import Control.Concurrent (forkIO, threadDelay)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar)
import Control.Exception (IOException, SomeException, catch, fromException, try)
import Data.IORef (newIORef)
import Data.Time.Clock.POSIX (getPOSIXTime)
import qualified Data.ByteString as B
import qualified Data.ByteString.Char8 as C
import Goonix.Build.Engine
  ( BuildTrace (..)
  , copyLog
  , openLog
  , closeLog
  )
import Goonix.Store.Settings (defaultSettings)
import System.Exit (exitFailure, exitSuccess)
import System.IO (hClose, hFlush, hPutStr)
import System.Posix.IO.ByteString (createPipe, fdToHandle, closeFd, openFd, OpenMode (ReadOnly, WriteOnly), defaultFileFlags)
import System.Timeout (timeout)

-- | A BuildTrace whose traceOutput is under the test's control; the other
-- fields are inert for copyLog.
traceWith :: (C.ByteString -> IO ()) -> BuildTrace
traceWith emit = BuildTrace
  { traceStarted = \_ _ _ _ -> pure ()
  , traceSucceeded = \_ -> pure ()
  , traceFailed = \_ _ -> pure ()
  , traceError = \_ -> pure ()
  , traceOutput = emit
  , traceNotice = \_ -> pure ()
  , traceHashMismatch = \_ _ _ _ -> pure ()
  , traceHolding = \_ action -> action
  }

main :: IO ()
main = do
  ok1 <- closedUnderReaderIsQuiet
  ok2 <- brokenPipeTraceIsQuiet
  ok3 <- realReadErrorStaysVisible
  if ok1 && ok2 && ok3 then exitSuccess else exitFailure

catchQuiet :: IO a -> a -> IO a
catchQuiet action fallback = action `catch` \(_ :: SomeException) -> pure fallback

-- Case 1: builder output flows and the builder exits (EOF); the build
-- thread then closes the read handle, racing copyLog's next read - the
-- client-cancel race from the guest log.  copyLog must return, not throw.
closedUnderReaderIsQuiet :: IO Bool
closedUnderReaderIsQuiet = do
  (readFd, writeFd) <- createPipe
  readHandle <- fdToHandle readFd
  writeHandle <- fdToHandle writeFd
  let settings = defaultSettings True False
  logWriter <- openLog settings "/tmp/copylog-cancel-1.log"
  lastOutput <- newIORef =<< getPOSIXTime
  done <- newEmptyMVar
  _ <- forkIO $ do
    result <- try (copyLog 4242 False readHandle logWriter (traceWith (const (pure ()))) lastOutput (const (pure True)) Nothing)
    putMVar done (result :: Either SomeException Bool)
  threadDelay 200000
  hPutStr writeHandle "builder says hi\n"
  hFlush writeHandle
  hClose writeHandle
  -- Builder gone (EOF pending); now the build thread's close lands.
  hClose readHandle `catchQuiet` ()
  outcome <- timeout 5000000 (takeMVar done)
  closeLog logWriter `catchQuiet` ()
  closeFd readFd `catchQuiet` ()
  closeFd writeFd `catchQuiet` ()
  case outcome of
    Just (Right True) -> pure True
    Just (Right False) -> do
      putStrLn "case1 FAIL: copyLog gave up on an open log"
      pure False
    Just (Left exception) -> do
      putStrLn ("case1 FAIL: copyLog threw: " ++ show exception)
      pure False
    Nothing -> do
      putStrLn "case1 FAIL: copyLog never returned (outer guard fired)"
      pure False

-- Case 2: builder output flows, then the client vanishes: traceOutput fails
-- EPIPE on its first write.  copyLog must stop quietly.  The EPIPE here is
-- real: traceOutput writes to a pipe whose read end is already closed.
brokenPipeTraceIsQuiet :: IO Bool
brokenPipeTraceIsQuiet = do
  (readFd, writeFd) <- createPipe
  readHandle <- fdToHandle readFd
  writeHandle <- fdToHandle writeFd
  (deadRead, deadWrite) <- createPipe
  deadHandle <- fdToHandle deadWrite
  closeFd deadRead
  let settings = defaultSettings True False
  logWriter <- openLog settings "/tmp/copylog-cancel-2.log"
  lastOutput <- newIORef =<< getPOSIXTime
  let emit _ = B.hPutStr deadHandle "trace frame\n" >> hFlush deadHandle
  done <- newEmptyMVar
  _ <- forkIO $ do
    result <- try (copyLog 4243 False readHandle logWriter (traceWith emit) lastOutput (const (pure True)) Nothing)
    putMVar done (result :: Either SomeException Bool)
  hPutStr writeHandle "builder says hi\n"
  hFlush writeHandle
  hClose writeHandle
  outcome <- timeout 5000000 (takeMVar done)
  closeLog logWriter `catchQuiet` ()
  hClose readHandle `catchQuiet` ()
  hClose deadHandle `catchQuiet` ()
  case outcome of
    Just (Right True) -> pure True
    Just (Right False) -> do
      putStrLn "case2 FAIL: copyLog gave up on an open log"
      pure False
    Just (Left exception) -> do
      putStrLn ("case2 FAIL: copyLog threw: " ++ show exception)
      pure False
    Nothing -> do
      putStrLn "case2 FAIL: copyLog never returned (outer guard fired)"
      pure False

-- Case 3: a genuine trace failure (ENOSPC writing to /dev/full) is not a
-- vanished client and must stay visible: copyLog must NOT swallow it.
realReadErrorStaysVisible :: IO Bool
realReadErrorStaysVisible = do
  (readFd, writeFd) <- createPipe
  readHandle <- fdToHandle readFd
  writeHandle <- fdToHandle writeFd
  fullFd <- openFd "/dev/full" WriteOnly defaultFileFlags
  fullHandle <- fdToHandle fullFd
  let settings = defaultSettings True False
  logWriter <- openLog settings "/tmp/copylog-cancel-3.log"
  lastOutput <- newIORef =<< getPOSIXTime
  let emit _ = B.hPutStr fullHandle "trace frame\n" >> hFlush fullHandle
  done <- newEmptyMVar
  _ <- forkIO $ do
    result <- try (copyLog 4244 False readHandle logWriter (traceWith emit) lastOutput (const (pure True)) Nothing)
    putMVar done (result :: Either SomeException Bool)
  hPutStr writeHandle "builder says hi\n"
  hFlush writeHandle
  hClose writeHandle
  outcome <- timeout 5000000 (takeMVar done)
  closeLog logWriter `catchQuiet` ()
  hClose readHandle `catchQuiet` ()
  hClose fullHandle `catchQuiet` ()
  closeFd readFd `catchQuiet` ()
  closeFd writeFd `catchQuiet` ()
  case outcome of
    Just (Left exception)
      | Just (_ :: IOException) <- fromException exception -> pure True
      | otherwise -> do
          putStrLn ("case3 FAIL: wrong exception type: " ++ show exception)
          pure False
    Just (Right _) -> do
      putStrLn "case3 FAIL: real read error was swallowed as EOF"
      pure False
    Nothing -> do
      putStrLn "case3 FAIL: copyLog never returned (outer guard fired)"
      pure False


