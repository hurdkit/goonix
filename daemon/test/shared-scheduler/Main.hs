{-# LANGUAGE GHC2024 #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
-- | HS-12 shared-scheduler properties (DECISIONS.md point 2, 00-plan.md §7).
-- One job limit and one goal per derivation across the clients of one daemon.
-- These exercise the process-wide Shared scheduler directly: several clients'
-- jobs share one slot limit, and two clients asking for the same derivation
-- cause one build (the second attaches to the first's goal).
module Main (main) where

import Control.Concurrent (forkIO, forkIOWithUnmask, killThread, threadDelay)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar, newMVar, modifyMVar_, readMVar, tryPutMVar, withMVar)
import Control.Concurrent.STM (atomically, modifyTVar', newTVarIO, readTVar, retry, writeTVar)
import Control.Exception (SomeException, throwIO, try, finally, mask, mask_)
import Control.Monad (forM, forM_, forever, replicateM, replicateM_, unless, void, when)
import qualified Data.ByteString.Char8 as C
import Data.IORef (newIORef, atomicModifyIORef', readIORef, writeIORef)
import GHC.Clock (getMonotonicTimeNSec)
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

  limitProperties
  lineProperties
  turnProperties
  manyPlacesProperties
  goalSlotProperties
  arrivalProperties
  killedProperties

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
  _ <- forkIO $ (withGoal shared2 "same.drv" True (pure ()) build) >> putMVar firstDone ()
  -- Let the first client start the goal, then attach a second client.
  threadDelay 20000
  _ <- forkIO $ (withGoal shared2 "same.drv" True (pure ()) build) >> putMVar secondDone ()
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
        r <- try (withGoal shared3 "fail.drv" True (pure ()) failing)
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
  withGoal shared4 "late.drv" True (pure ()) (atomicModifyIORef' lateBuilds (\n -> (n + 1, ())))
  withGoal shared4 "late.drv" True (pure ()) (atomicModifyIORef' lateBuilds (\n -> (n + 1, ())))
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
      runFirst = mask_ $ withGoal shared5 "cancelled.drv" True (pure ()) build1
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
    result <- try (withGoal shared5 "cancelled.drv" True (pure ()) build2)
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

-- | A request can raise the limit for other clients, never lower it.
-- Keep counting the usable build users while such a request runs.
limitProperties :: IO ()
limitProperties = do
  capacity <- newTVarIO 3
  shared <- newSharedWithDefault (readTVar capacity)
  let expect name n = sharedSlots shared >>= check name . (== n)
      request jobs = withLimits shared jobs 1
  request Nothing $ do
    expect "one slot per capability by default" 3
    request (Just 1) $ do
      first <- newTicket
      second <- newTicket
      withSlot shared first BuildPool False $
        withSlot shared second BuildPool False $
          runningJobs shared >>= check "one builder for each client" . (== 2)
      expect "one client cannot lower the default" 3
      request (Just 5) (expect "the highest explicit limit counts" 5)
      expect "the default is back" 3
      atomically (writeTVar capacity 2)
      expect "fewer build users now" 2
    expect "no explicit limit remains" 2
  fixed <- newShared 1
  withLimits fixed Nothing 1 $
    sharedSlots fixed >>= check "daemon's explicit one still holds" . (== 1)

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
  taken <- newTVarIO ([] :: [String])
  let place name may = Place (length name, 0) BuildPool False $ do
        yes <- may
        when yes $ modifyTVar' taken (name :)
        pure yes
  holder2 <- newTicket
  withSlot shared2 holder2 BuildPool False $ atomically $ do
    enterLine shared2 (place "older" (readTVar allowed))
    enterLine shared2 (place "younger" (pure True))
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
    withLimits shared5 (Just 0) 9 $ download (pure ())

  -- A request's limit counts while it runs: who waited is served when it
  -- comes, and what runs when it goes is left running.
  shared6 <- newShared 1
  others <- replicateM 2 newTicket
  extra <- newTicket
  turnCame <- newEmptyMVar
  earlier <- newTicket
  waitForSlot shared6 earlier BuildPool False
  _ <- forkIO $ do
    waitForSlot shared6 (head others) BuildPool False
    putMVar turnCame ()
  waitLine shared6 1
  withLimits shared6 (Just 3) 0 $ do
    takeMVar turnCame
    mapM_ (\ticket -> waitForSlot shared6 ticket BuildPool False) (drop 1 others)
  runningJobs shared6 >>= \n -> check "what runs outlives the raised limit" (n == 3)
  dropTicket shared6 earlier
  mapM_ (dropTicket shared6) (drop 1 others)
  over <- try (withSlot shared6 extra BuildPool False (pure ()))
  case over of
    Left (NoSlotFree BuildPool _) -> pure ()
    _ -> die "FAIL: the daemon's own limit is back"
  mapM_ (dropTicket shared6) (take 1 others)
  runningJobs shared6 >>= \n -> check "all given back" (n == 0)

-- | The clients take turns at the slots.
turnProperties :: IO ()
turnProperties = do
  shared <- newShared 1
  order <- newTVarIO []
  first <- atomically (newOwner shared)
  second <- atomically (newOwner shared)
  let place owner name = Place (owner, 0) BuildPool False $ do
        modifyTVar' order (name :)
        pure True
  holder <- newTicket
  withSlot shared holder BuildPool False $ atomically $
    mapM_ (enterLine shared)
      [place first "a1", place first "a2", place first "a3", place second "b1"]
  -- Each in its turn gives the slot back.
  replicateM_ 3 (atomically (giveSlot shared BuildPool))
  atomically (readTVar order) >>= \served ->
    check ("the clients take turns: " ++ show (reverse served))
      (reverse served == ["a1", "b1", "a2", "a3"])
  atomically (giveSlot shared BuildPool)
  runningJobs shared >>= \n -> check "all turns given back" (n == 0)

-- | A client with very many places costs the others nothing: one with twenty
-- thousand leaves, and the next one enters and is served, in less than ten
-- times what as many small transactions take.
manyPlacesProperties :: IO ()
manyPlacesProperties = do
  many <- newShared 1
  counter <- newTVarIO (0 :: Int)
  reference <- timed (replicateM_ 20000 (atomically (modifyTVar' counter (+ 1))))
  big <- atomically (newOwner many)
  other <- atomically (newOwner many)
  served <- newTVarIO False
  keeper <- newTicket
  waitForSlot many keeper BuildPool False
  replicateM_ 20000 (atomically (enterLine many (Place (big, 0) BuildPool False (pure True))))
  atomically (lineLength many) >>= \n -> check "all twenty thousand wait" (n == 20000)
  took <- timed $ do
    atomically (leaveLine many big)
    atomically (enterLine many (Place (other, 0) BuildPool False (writeTVar served True >> pure True)))
    dropTicket many keeper
    atomically (readTVar served >>= \yes -> unless yes retry)
  putStrLn ("leaving with 20000 places and serving the next took " ++ show took
            ++ " s; 20000 small transactions " ++ show reference ++ " s")
  check "a client with many places leaves at once" (took <= 10 * reference + 0.1)
  atomically (lineLength many) >>= \n -> check "nobody is left in the line" (n == 0)
  where
    timed action = do
      begun <- getMonotonicTimeNSec
      _ <- action
      ended <- getMonotonicTimeNSec
      pure (fromIntegral (ended - begun) / 1e9 :: Double)

-- | A goal which finds no slot has not failed: whoever waits for it waits for
-- a slot as its starter does, and nothing is built outside a goal.
goalSlotProperties :: IO ()
goalSlotProperties = do
  shared <- newShared 2
  output <- newMVar ()  -- the output lock
  built <- newIORef False
  attempts <- newIORef (0 :: Int)
  builders <- newIORef (0 :: Int)
  attached <- newEmptyMVar
  building <- newEmptyMVar
  release <- newEmptyMVar
  let goal ticket = do
        n <- atomicModifyIORef' attempts (\n -> (n + 1, n))
        -- The first finds no slot, and one is free when the waiter hears of it.
        when (n == 0) $ takeMVar attached >> throwIO (NoSlotFree BuildPool False)
        withMVar output $ \_ -> readIORef built >>= \done -> unless done $
          withSlot shared ticket BuildPool False $ do
            atomicModifyIORef' builders (\m -> (m + 1, ()))
            _ <- tryPutMVar building ()
            readMVar release
            writeIORef built True
      client finished = void . forkIO $ do
        inLine shared $ \ticket ->
          withGoal shared "slot.drv" True
            (dropTicket shared ticket >> void (tryPutMVar attached ())) (goal ticket)
        putMVar finished ()
  starterDone <- newEmptyMVar
  waiterDone <- newEmptyMVar
  client starterDone
  threadDelay 100000
  client waiterDone
  takeMVar building
  threadDelay 200000
  runningJobs shared >>= \n -> check ("no slot is held by one who waits for a lock: " ++ show n) (n == 1)
  readIORef attempts >>= \n -> check ("one build after the refused one: " ++ show n) (n == 2)
  putMVar release ()
  takeMVar starterDone
  takeMVar waiterDone
  readIORef builders >>= \n -> check "one builder ran" (n == 1)
  runningJobs shared >>= \n -> check "no slot is left taken" (n == 0)

  -- A client which may not wait for a slot tries for itself instead.
  shared2 <- newShared 1
  refused <- newEmptyMVar
  attached2 <- newEmptyMVar
  own <- newIORef (0 :: Int)
  starter <- newEmptyMVar
  _ <- forkIO $ do
    result <- try (withGoal shared2 "slot.drv" True (pure ()) $ do
                     takeMVar attached2
                     throwIO (NoSlotFree BuildPool False))
    putMVar starter (result :: Either NoSlotFree ())
  threadDelay 100000
  _ <- forkIO $ do
    withGoal shared2 "slot.drv" False (putMVar attached2 ())
      (atomicModifyIORef' own (\n -> (n + 1, ())))
    putMVar refused ()
  takeMVar refused
  takeMVar starter >>= \result -> check "the starter is told of the slot" (either (const True) (const False) result)
  readIORef own >>= \n -> check "who may not wait tries for itself" (n == 1)

waitLine :: Shared -> Int -> IO ()
waitLine shared n = atomically $ do
  waiting <- lineLength shared
  unless (waiting == n) retry

-- | Clients which arrive together: one starts the goal, and the other waits for
-- it.  It is told so, which is when a job gives its slot back, and when the
-- build fails it builds by itself rather than being given that failure.
arrivalProperties :: IO ()
arrivalProperties = do
  shared <- newShared 2
  forM_ [1 :: Int .. 2000] $ \n -> do
    let name = C.pack ("pair-" ++ show n ++ ".drv")
    go <- newEmptyMVar
    attempts <- newIORef (0 :: Int)
    building <- newEmptyMVar
    told <- newEmptyMVar
    release <- newEmptyMVar
    done <- newEmptyMVar
    -- The first build fails, once the other client waits for it.
    let build = do
          earlier <- atomicModifyIORef' attempts (\k -> (k + 1, k))
          when (earlier == 0) $ do
            putMVar building ()
            takeMVar release
            throwIO (storeError "the first build fails")
        succeeded :: Either SomeException () -> Bool
        succeeded = either (const False) (const True)
    replicateM_ 2 . forkIO $ do
      readMVar go
      try (withGoal shared name True (putMVar told ()) build) >>= putMVar done . succeeded
    putMVar go ()
    takeMVar building
    waits <- timeout 1000000 (takeMVar told)
    check ("who does not start a goal is told that it waits, pair " ++ show n) (waits == Just ())
    putMVar release ()
    results <- replicateM 2 (takeMVar done)
    check ("only who started the goal gets its failure, pair " ++ show n) (length (filter id results) == 1)

-- | A client may go at any moment.  Whatever it was doing then, it takes its
-- interest in the goal with it: when the last has gone no worker is left, and a
-- later client gets the derivation built.
killedProperties :: IO ()
killedProperties = do
  shared <- newShared 2
  release <- newTVarIO False
  seed <- newIORef (1 :: Int)
  let hold = atomically (readTVar release >>= \yes -> unless yes retry)
      client name waiting build = do
        gone <- newEmptyMVar
        thread <- mask_ $ forkIOWithUnmask $ \unmask ->
          unmask (withGoal shared name True waiting build) `finally` putMVar gone ()
        pure (thread, gone)
      kill (thread, gone) = killThread thread >> takeMVar gone
      nothingLeft what name = do
        ended <- timeout 1000000 (atomically (goalWorkers shared >>= \n -> unless (n == 0) retry))
        check ("no worker is left, " ++ what) (ended == Just ())
        built <- timeout 1000000 (withGoal shared name True (pure ()) (pure ()))
        check ("a later client gets it built, " ++ what) (built == Just ())
      -- Wait for a moment of up to LIMIT nanoseconds, without giving way.
      pause limit = do
        ns <- atomicModifyIORef' seed (\x -> (x * 1103515245 + 12345, (x `div` 65536) `mod` limit))
        begun <- getMonotonicTimeNSec
        let spin = getMonotonicTimeNSec >>= \now -> when (now - begun < fromIntegral ns) spin
        spin
  -- One which goes while it is still being told that it waits.
  building <- newEmptyMVar
  telling <- newEmptyMVar
  starter <- client "killed.drv" (pure ()) (putMVar building () >> hold)
  takeMVar building
  second <- client "killed.drv" (putMVar telling () >> hold) hold
  takeMVar telling
  kill second
  kill starter
  nothingLeft "one killed while told to wait" "killed.drv"
  -- Two which go at whatever moment.
  forM_ [1 :: Int .. 5000] $ \n -> do
    let name = C.pack ("killed-" ++ show n ++ ".drv")
    one <- client name (pure ()) hold
    two <- client name (pure ()) hold
    pause 20000
    kill one
    pause 5000
    kill two
    nothingLeft ("round " ++ show n) name
  atomically (writeTVar release True)

-- | Wait in the line until the ticket holds a slot of POOL, as the job of a
-- client with no limit of its own.
waitForSlot :: Shared -> Ticket -> Pool -> Bool -> IO ()
waitForSlot shared ticket pool atZero = do
  dropTicket shared ticket
  turn <- newTVarIO False
  mask $ \restore -> do
    owner <- atomically $ do
      owner <- newOwner shared
      awaitSlot shared (owner, 0) ticket pool atZero (writeTVar turn True >> pure True)
      pure owner
    restore (atomically (readTVar turn >>= \yes -> unless yes retry))
      `finally` atomically (leaveLine shared owner)

-- | Run BODY, and again after a wait when it finds no slot, as a job does.
inLine :: Shared -> (Ticket -> IO a) -> IO a
inLine shared body = do
  ticket <- newTicket
  let attempt = try (body ticket) >>= \case
        Right result -> pure result
        Left (NoSlotFree pool atZero) -> do
          waitForSlot shared ticket pool atZero
          attempt
  attempt `finally` dropTicket shared ticket
