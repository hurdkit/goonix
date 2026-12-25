{-# LANGUAGE GHC2024 #-}
{-# LANGUAGE OverloadedStrings #-}
-- | HS-12 shared-scheduler properties (DECISIONS.md point 2, 00-plan.md §7).
-- One job limit and one goal per derivation across the clients of one daemon.
-- These exercise the process-wide Shared scheduler directly: several clients'
-- jobs share one slot limit, and two clients asking for the same derivation
-- cause one build (the second attaches to the first's goal).
module Main (main) where

import Control.Concurrent (forkIO, killThread, threadDelay)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar, newMVar, modifyMVar_, readMVar)
import Control.Concurrent.STM (atomically, modifyTVar', newTVarIO, readTVar, retry, writeTVar)
import Control.Exception (SomeException, throwIO, try, finally, mask, mask_)
import Control.Monad (forM, forM_, forever, replicateM, unless, void, when)
import qualified Data.ByteString.Char8 as C
import Data.IORef (newIORef, atomicModifyIORef', readIORef, writeIORef)
import Goonix.Build.Shared
import Goonix.Store.ReadOnly (StoreError (..), storeError)
import System.Exit (die)
import System.Timeout (timeout)

check :: String -> Bool -> IO ()
check name condition = unless condition (die ("FAIL: " ++ name))

main :: IO ()
main = do
  -- One job limit across clients: with a shared limit of 2, four clients each
  -- running one job never have more than 2 running at once, and all complete.
  shared <- newShared 2
  running <- newIORef (0 :: Int)
  peak <- newIORef (0 :: Int)
  done <- newEmptyMVar
  let clientJob _ = do
        inLine shared $ \ticket -> withSlot shared ticket BuildPool False $ do
          atomicModifyIORef' running (\n -> (n + 1, ()))
          n <- readIORef running
          atomicModifyIORef' peak (\p -> (max p n, ()))
          threadDelay 20000
          atomicModifyIORef' running (\n -> (n - 1, ()))
        putMVar done ()
  forM_ [1 :: Int .. 4] (\i -> void (forkIO (clientJob i)))
  forM_ [1 :: Int .. 4] (\_ -> takeMVar done)
  peakCount <- readIORef peak
  check "shared job limit bounds all clients together" (peakCount <= 2)
  check "shared job limit reaches the limit" (peakCount == 2)
  finalRunning <- runningJobs shared
  check "all shared slots released" (finalRunning == 0)

  lineProperties

  -- One goal per derivation: two clients ask for the same derivation while the
  -- first is building; the builder runs ONCE and both clients succeed.
  shared2 <- newShared 4
  builds <- newIORef (0 :: Int)
  release <- newEmptyMVar
  let build = do
        atomicModifyIORef' builds (\n -> (n + 1, ()))
        takeMVar release   -- hold the goal open so the second client attaches
  firstDone <- newEmptyMVar
  secondDone <- newEmptyMVar
  _ <- forkIO $ (withGoal shared2 "same.drv" build) >> putMVar firstDone ()
  -- Let the first client start the goal, then attach a second client.
  threadDelay 20000
  _ <- forkIO $ (withGoal shared2 "same.drv" build) >> putMVar secondDone ()
  threadDelay 20000
  -- The second client must be waiting on the first's goal, not building.
  buildCountMid <- readIORef builds
  check "second client attaches, does not start a second build" (buildCountMid == 1)
  putMVar release ()
  takeMVar firstDone
  takeMVar secondDone
  buildCount <- readIORef builds
  check "two clients same derivation cause one build" (buildCount == 1)

  -- Only SUCCESS is shared.  The starter's build fails (its own settings); the
  -- starter gets the failure.  A waiter whose goal failed runs its OWN attempt
  -- with its own settings, which succeeds — as a waiter on the output lock would
  -- in C++.  So the builder runs twice (starter fails, waiter succeeds).
  shared3 <- newShared 4
  failBuilds <- newIORef (0 :: Int)
  failRelease <- newEmptyMVar
  -- The starter's attempt fails; the waiter's own attempt succeeds.  The first
  -- call (starter) throws; the second call (waiter re-run) succeeds.
  let failing = do
        n <- atomicModifyIORef' failBuilds (\n -> (n + 1, n))
        if n == 0
          then do takeMVar failRelease; throwIO (storeError "starter goal failed")
          else pure ()
  f1 <- newEmptyMVar
  f2 <- newEmptyMVar
  let runFailing out = do
        r <- try (withGoal shared3 "fail.drv" failing)
        putMVar out (r :: Either SomeException ())
  _ <- forkIO (runFailing f1)
  threadDelay 20000
  _ <- forkIO (runFailing f2)
  threadDelay 20000
  putMVar failRelease ()
  r1 <- takeMVar f1
  r2 <- takeMVar f2
  check "starter gets its own goal failure" (isLeft r1)
  check "waiter re-runs its own attempt and succeeds" (isRight r2)
  failCount <- readIORef failBuilds
  check "failed goal: starter fails, waiter builds again" (failCount == 2)

  -- A client arriving after the goal ended re-runs (output valid -> no-op).
  shared4 <- newShared 4
  lateBuilds <- newIORef (0 :: Int)
  withGoal shared4 "late.drv" (atomicModifyIORef' lateBuilds (\n -> (n + 1, ())))
  withGoal shared4 "late.drv" (atomicModifyIORef' lateBuilds (\n -> (n + 1, ())))
  lateCount <- readIORef lateBuilds
  check "client after goal end re-runs the (valid) build" (lateCount == 2)

  -- A cancelled worker must not complete a later goal of the same name.
  -- The first client's worker is held in teardown after its goal is detached.
  -- A second client then owns a fresh goal; the old worker must not wake it
  -- with ThreadKilled or remove that goal from the map.
  shared5 <- newShared 4
  started1 <- newEmptyMVar
  tearingDown <- newEmptyMVar
  teardownRelease <- newEmptyMVar
  started2 <- newEmptyMVar
  release2 <- newEmptyMVar
  client2Result <- newEmptyMVar
  secondBuilds <- newIORef (0 :: Int)
  let build1 = mask $ \restore -> do
        putMVar started1 ()
        restore (forever (threadDelay 1000000)) `finally`
          (putMVar tearingDown () >> takeMVar teardownRelease)
      runFirst = mask_ $ withGoal shared5 "cancelled.drv" build1
      build2 = do
        atomicModifyIORef' secondBuilds (\n -> (n + 1, ()))
        putMVar started2 ()
        takeMVar release2
      waitWorkers n = atomically $ do
        workers <- goalWorkers shared5
        unless (workers == n) retry
  firstClient <- forkIO runFirst
  takeMVar started1
  killThread firstClient
  takeMVar tearingDown
  _ <- forkIO $ do
    result <- try (withGoal shared5 "cancelled.drv" build2)
    putMVar client2Result (result :: Either SomeException ())
  takeMVar started2
  putMVar teardownRelease ()
  -- One worker has ended; the second is still waiting for its own build.
  waitWorkers 1
  putStrLn "replacement goal is still running after old worker completion"
  putMVar release2 ()
  result2 <- takeMVar client2Result
  putStrLn ("cancelled first worker, second client result: " ++
            either (\e -> "Left " ++ show e) (const "Right") result2)
  check "cancelled worker does not fail the next client's goal" (isRight result2)
  waitWorkers 0
  secondCount <- readIORef secondBuilds
  check "the replacement goal's build runs once" (secondCount == 1)

  putStrLn "shared scheduler properties: PASS"
  where
    isLeft (Left _) = True
    isLeft _ = False
    isRight (Right _) = True
    isRight _ = False

-- | Those who find no slot wait in one line.
lineProperties :: IO ()
lineProperties = do
  -- The one who came first is served first, and before one who asks after the
  -- slot was freed: here the one who frees it asks again at once.
  shared <- newShared 1
  order <- newIORef []
  let note name = atomicModifyIORef' order (\names -> (name : names, ()))
      waiter name finished = void . forkIO $ do
        inLine shared $ \ticket -> withSlot shared ticket BuildPool False (note name)
        putMVar finished ()
  first <- newEmptyMVar
  second <- newEmptyMVar
  holder <- newTicket
  withSlot shared holder BuildPool False $ do
    waiter "first" first
    waitLine shared 1
    waiter "second" second
    waitLine shared 2
  later <- try (withSlot shared holder BuildPool False (note "later"))
  case later of
    Left (NoSlotFree BuildPool False) -> pure ()
    Left other -> die ("FAIL: later asker: " ++ show other)
    Right () -> check "the line is served before a later asker" False
  takeMVar first
  takeMVar second
  served <- reverse <$> readIORef order
  check "served in the order of arrival" (served == ["first", "second"])
  runningJobs shared >>= \n -> check "the line leaves no slot taken" (n == 0)

  -- One who may not take the slot keeps its place, and the next one gets it.
  shared2 <- newShared 1
  allowed <- newTVarIO False
  taken <- newTVarIO []
  let place name may = Place BuildPool False $ do
        yes <- may
        when yes $ modifyTVar' taken (name :)
        pure yes
  holder2 <- newTicket
  withSlot shared2 holder2 BuildPool False $ atomically $ do
    _ <- enterLine shared2 (place "older" (readTVar allowed))
    _ <- enterLine shared2 (place "younger" (pure True))
    pure ()
  atomically (readTVar taken) >>= \t -> check "the next allowed one is served" (t == ["younger"])
  atomically (lineLength shared2) >>= \n -> check "the older one keeps its place" (n == 1)
  atomically $ writeTVar allowed True >> serveLine shared2
  atomically (readTVar taken) >>= \t -> check "no slot, no service" (t == ["younger"])
  -- The younger one's slot is free again.
  atomically (giveSlot shared2 BuildPool)
  atomically (readTVar taken) >>= \t -> check "then the older one" (t == ["older", "younger"])

  -- A waiter which is interrupted leaves the line, and takes no slot with it.
  shared3 <- newShared 1
  holder3 <- newTicket
  gone <- newEmptyMVar
  ran <- newIORef False
  withSlot shared3 holder3 BuildPool False $ do
    thread <- forkIO $
      inLine shared3 (\ticket -> withSlot shared3 ticket BuildPool False (writeIORef ran True))
        `finally` putMVar gone ()
    waitLine shared3 1
    killThread thread
    takeMVar gone
    atomically (lineLength shared3) >>= \n -> check "a gone waiter leaves the line" (n == 0)
  readIORef ran >>= \r -> check "a gone waiter runs nothing" (not r)
  runningJobs shared3 >>= \n -> check "a gone waiter keeps no slot" (n == 0)

  -- A slot handed over and not used goes back.
  shared4 <- newShared 1
  held <- newTicket
  waitForSlot shared4 held BuildPool False
  runningJobs shared4 >>= \n -> check "a waited for slot is held" (n == 1)
  dropTicket shared4 held
  runningJobs shared4 >>= \n -> check "and given back" (n == 0)

  -- Downloads have a limit of their own, which takes nothing of the builders':
  -- eight of them run beside the only builder, and a ninth waits until a
  -- client asks for more.
  shared5 <- newShared 1
  builder <- newTicket
  downloads <- newTicket
  let download = withSlot shared5 downloads DownloadPool False
      several n inner = if n == (0 :: Int) then inner else download (several (n - 1) inner)
  withSlot shared5 builder BuildPool False $ several 8 $ do
    ninth <- try (download (pure ()))
    case ninth of
      Left (NoSlotFree DownloadPool _) -> pure ()
      _ -> die "FAIL: eight substituters at once, and no more"
    raiseDownloadLimit shared5 9
    download (pure ())
  where
    waitLine shared n = atomically $ do
      waiting <- lineLength shared
      unless (waiting == n) retry
