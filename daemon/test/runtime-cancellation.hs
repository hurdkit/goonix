{-# LANGUAGE GHC2024 #-}
{-# LANGUAGE OverloadedStrings #-}
-- Runtime cancellation is owned by dispatch, not by a watcher that can be
-- killed halfway through the active-job list. Also exercise idle stalls.
module Main (main) where

import Control.Concurrent
import Control.Exception
import Control.Monad (forever, unless)
import qualified Data.ByteString.Char8 as C
import Data.IORef (newIORef, readIORef, writeIORef)
import qualified Data.Set as Set
import Goonix.Build.Runtime
import Goonix.Build.Scheduler
import Goonix.Store.ReadOnly
import System.Exit (die)
import System.Mem (performMajorGC)
import System.Timeout (timeout)

check :: String -> Bool -> IO ()
check name condition = unless condition (die ("FAIL: " ++ name))

main :: IO ()
main = do
  started <- newMVar (0 :: Int)
  stopped <- newMVar (0 :: Int)
  cancelledSignal <- newEmptyMVar
  let spec name = JobSpec name Set.empty BuildJob $ \_ _ _ -> do
        modifyMVar_ started (\n -> pure (n + 1))
        (forever (threadDelay 1000000)) `onException` modifyMVar_ stopped (\n -> pure (n + 1))
  result <- newEmptyMVar
  _ <- forkIO $ do
    r <- try (runScheduledWithCancel 2 Nothing False (\_ _ _ -> die "unexpected discovery")
      [spec "left", spec "right"] (readMVar cancelledSignal)) :: IO (Either SomeException ())
    putMVar result r
  let waitForBoth n = do
        count <- readMVar started
        if count == 2 then pure () else threadDelay 10000 >> waitForBoth n
  startedCount <- timeout 3000000 (waitForBoth 0)
  check "both workers start before cancellation" (startedCount == Just ())
  putMVar cancelledSignal ()
  cancelled <- timeout 3000000 (takeMVar result)
  check "cancelled request throws" (case cancelled of
    Nothing -> False
    Just (Left _) -> True
    Just (Right ()) -> False)
  check "both workers started" =<< (== 2) <$> readMVar started
  check "both workers cleaned up" =<< (== 2) <$> readMVar stopped

  let stalled = JobSpec "stalled" Set.empty BuildJob (\_ _ _ -> pure Done)
  idle <- try (runScheduled 0 Nothing False (\_ _ _ -> pure stalled) [stalled]) :: IO (Either StoreError ())
  check "idle unfinished request errors" (case idle of
    Left (StoreError message _) -> C.isInfixOf "waiting jobs: stalled" message
    Right () -> False)
  putStrLn "runtime cancellation and stalled-job errors: PASS"

  -- Cancellation can arrive before a newly spawned worker has received its
  -- start signal.  The worker must still answer done, without running its body.
  startedBeforeCancel <- newIORef False
  (worker, start, done) <- spawnWorker (writeIORef startedBeforeCancel True)
  killThread worker
  answered <- timeout 3000000 (readMVar done)
  putStrLn ("cancel before worker start result: " ++ show answered)
  check "cancelled worker answers before start" (answered == Just ())
  neverStarted <- readIORef startedBeforeCancel
  check "cancelled worker body never runs" (not neverStarted)
  putMVar start ()
  putStrLn "worker cancellation before start: PASS"

  -- With one slot, the first job fails while the second is ready.  Settling
  -- the failure frees the slot and schedules the second worker immediately
  -- before dispatch cancels the request.  Its cleanup signal must exist even
  -- when cancellation wins before the new worker has run.  This is the
  -- scheduler-level check; the direct protocol case above covers the window
  -- deterministically even when fork# happens to run this worker first.
  secondStarted <- newIORef False
  secondStopped <- newIORef False
  let failure = JobSpec "a" Set.empty BuildJob $ \_ _ _ ->
        throwIO (storeError "first build failed")
      waiting = JobSpec "b" Set.empty BuildJob $ \_ _ _ -> do
        writeIORef secondStarted True
        (forever (threadDelay 1000000)) `onException` writeIORef secondStopped True
  failed <- newEmptyMVar
  _ <- forkIO $ do
    result <- try (runScheduled 1 Nothing False (\_ _ _ -> die "unexpected discovery")
      [failure, waiting]) :: IO (Either SomeException ())
    putMVar failed result
  let waitWithGC remaining
        | remaining <= (0 :: Int) = pure Nothing
        | otherwise = tryReadMVar failed >>= \case
            Just result -> pure (Just result)
            Nothing -> do
              performMajorGC
              threadDelay 100000
              waitWithGC (remaining - 1)
  outcome <- waitWithGC 30
  putStrLn ("failure with a ready worker result: " ++ show outcome)
  case outcome of
    Just (Left exception) -> case fromException exception of
      Just (StoreError message _) ->
        check "original build failure survives worker startup" (message == "first build failed")
      Nothing -> die ("FAIL: worker startup hid the build failure: " ++ show exception)
    Just (Right ()) -> die "FAIL: failed build unexpectedly succeeded"
    Nothing -> die "FAIL: failed build remained blocked in worker cleanup"
  startedSecond <- readIORef secondStarted
  stoppedSecond <- readIORef secondStopped
  check "a started second worker was cleaned up" (not startedSecond || stoppedSecond)
  putStrLn "failure while a worker is ready preserves its error and cleanup: PASS"
