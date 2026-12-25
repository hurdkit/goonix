{-# LANGUAGE GHC2024 #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE StrictData #-}
-- | HS-12 shared scheduler (DECISIONS.md point 2, 00-plan.md §7).
--
-- One job limit and one goal per derivation across the clients of one daemon.
-- The pure per-request scheduler (Goonix.Build.Scheduler) still chooses starts
-- and blocked failures within a request; this module adds the process-wide
-- sharing the C++ daemon has through its single-threaded goal loop:
--
--   * one job limit: a shared running-job count, so the daemon-wide
--     @build-max-jobs@ is enforced across all clients, not per connection;
--     who finds it full waits in one line, served in the order of arrival;
--   * one goal per derivation: when a client asks for a derivation another
--     client is already building, it attaches to that goal as a waiter instead
--     of starting a second build; all waiters are notified when the goal ends.
--
-- The lock files stay, for helpers and for other daemons: this sharing is
-- in-process only.  Two daemon processes on one store still serialize through
-- the output locks and the GC lock, exactly as before.
module Goonix.Build.Shared
  ( Shared
  , newShared
  , sharedSlots
  , raiseLimit
  , GoalResult (..)
  , withGoal
  , Pool (..)
  , Ticket
  , newTicket
  , dropTicket
  , NoSlotFree (..)
  , withSlot
  , giveSlot
  , inLine
  , waitForSlot
  , Place (..)
  , enterLine
  , leaveLine
  , serveLine
  , lineLength
  , raiseDownloadLimit
  , noBuildSlots
  , runningJobs
  , goalWorkers
  ) where

import Control.Concurrent (forkIOWithUnmask, killThread, ThreadId)
import Control.Concurrent.STM
  ( STM, TVar, TMVar, atomically, newTVarIO, newEmptyTMVarIO, newTVar, newEmptyTMVar
  , readTVar, writeTVar, modifyTVar', retry, throwSTM, putTMVar, readTMVar )
import Control.Exception (Exception, SomeException, throwIO, try, onException, finally, bracket_, mask, mask_)
import Control.Monad (forM_, unless, when)
import Data.ByteString (ByteString)
import qualified Data.Map.Strict as Map
import Goonix.Store.ReadOnly (storeError)

-- | The process-wide shared scheduler state of one daemon.
data Shared = Shared
  { sharedRunning :: !(TVar Int)
  -- ^ Number of jobs running across all clients (the shared job limit).
  , sharedLimit :: !(TVar Int)
  -- ^ The daemon-wide build-max-jobs.  One limit across all clients; a client
  -- that asks for more jobs raises it (as the C++ daemon's settings do), so it
  -- is never tighter than a client's request.
  , sharedGoals :: !(TVar (Map.Map ByteString Goal))
  -- ^ One goal per derivation, with the clients waiting on it.
  , sharedWorkers :: !(TVar Int)
  -- ^ Daemon-owned worker threads that have not ended yet.  A worker whose
  -- last client left is killed and its goal dropped at once, but it still has
  -- its builder to stop and its build directory to remove; this count is how
  -- a daemon that is stopping knows that work is over.
  , sharedDownloads :: !(TVar Int)
  -- ^ Substituters running.  They count nothing against the job limit, which
  -- is the builders': a fetch never waits behind another client's build.  Each
  -- request still counts its own as its jobs.
  , sharedDownloadLimit :: !(TVar Int)
  -- ^ The daemon-wide limit on substituters, 'ownDownloadLimit' or what a
  -- client asks for with build-max-download-jobs, if that is more.
  , sharedLine :: !(TVar (Map.Map Int Place))
  -- ^ Who waits for a slot, by the order of arrival.
  , sharedArrivals :: !(TVar Int)
  }

-- | What a slot is taken of: the job limit, or the limit which downloads have
-- of their own.
data Pool = BuildPool | DownloadPool
  deriving (Eq, Show)

-- | How many substituters the daemon runs at once when no client asks for more.
ownDownloadLimit :: Int
ownDownloadLimit = 8

-- | A place in the line.
data Place = Place
  { placePool :: !Pool
  , placeAtZero :: !Bool
  -- ^ Admitted at a zero job limit when nothing else runs (see 'takeSlot').
  , placeTake :: !(STM Bool)
  -- ^ Whether the one who waits may take a slot now; if so it is handed over
  -- by this.  One who may not, because its client is at its own limit, keeps
  -- its place while those behind are served.
  }

-- | The slot granted to a job and not yet in use.
newtype Ticket = Ticket (TVar (Maybe Pool))

-- | There is no slot for a builder or a substituter which would start now.  The
-- one who throws it has started nothing.
data NoSlotFree = NoSlotFree !Pool !Bool
  deriving Show

instance Exception NoSlotFree

data Goal = Goal
  { goalWaiters :: !(TVar [TMVar GoalResult])
  -- ^ Clients attached to this goal, notified when it ends.
  , goalDone :: !(TVar (Maybe GoalResult))
  -- ^ The result once the goal has ended (Nothing while running).
  , goalStarted :: !(TVar Bool)
  -- ^ Whether the daemon-owned worker has been forked (startGoal is idempotent).
  , goalWorker :: !(TVar (Maybe ThreadId))
  -- ^ The daemon-owned worker, killed when the last interested client leaves.
  }

-- | How a goal ended: success, or the exception that failed it.
data GoalResult = GoalSucceeded | GoalFailed SomeException

newShared :: Int -> IO Shared
newShared limit = Shared <$> newTVarIO 0 <*> newTVarIO (max 0 limit) <*> newTVarIO Map.empty <*> newTVarIO 0
  <*> newTVarIO 0 <*> newTVarIO ownDownloadLimit <*> newTVarIO Map.empty <*> newTVarIO 0

-- | The number of daemon-owned workers still running, cleanup included.
goalWorkers :: Shared -> STM Int
goalWorkers shared = readTVar (sharedWorkers shared)

sharedSlots :: Shared -> IO Int
sharedSlots shared = atomically (readTVar (sharedLimit shared))

-- | Raise the shared job limit to at least the given value.  A client asking
-- for more build jobs raises the daemon-wide limit (the C++ daemon reads the
-- connection's build-max-jobs setting); the limit is never lowered here, so a
-- running request is not starved below what it asked for.
raiseLimit :: Shared -> Int -> IO ()
raiseLimit shared requested = atomically $ do
  modifyTVar' (sharedLimit shared) (\current -> max current (max 0 requested))
  serveLine shared

-- | Raise the download limit for a request whose build-max-download-jobs is
-- REQUESTED.  Like the job limit it is never lowered.
raiseDownloadLimit :: Shared -> Int -> IO ()
raiseDownloadLimit shared requested = atomically $ do
  modifyTVar' (sharedDownloadLimit shared) (max requested)
  serveLine shared

runningJobs :: Shared -> IO Int
runningJobs shared = atomically (readTVar (sharedRunning shared))

-- | How many wait for a slot.
lineLength :: Shared -> STM Int
lineLength shared = Map.size <$> readTVar (sharedLine shared)

-- | Take a slot of POOL if there is one now.  An earlier waiter which may take
-- it has been given it already: every change which lets one do so serves the
-- line in the same transaction.
--
-- ATZERO is for what the C++ daemon starts when the job limit is 0 and nothing
-- runs: a builder which must run here (DerivationGoal::tryToBuild,
-- @buildLocally && curBuilds == 0@), its derivation asking for a local build on
-- a platform this machine can build, or the mode not being Normal.  Any other
-- builder at a zero limit can never start, unless a later client raises the
-- limit: it fails at once with the C++ daemon's error instead of waiting behind
-- nothing.  Substituters have a limit of their own, which is never zero.
takeSlot :: Shared -> Pool -> Bool -> STM Bool
takeSlot shared pool atZero = do
  room <- hasRoom shared pool atZero
  if room
    then addRunning shared pool 1 >> pure True
    else do
      limit <- readTVar (sharedLimit shared)
      when (pool == BuildPool && limit == 0 && not atZero) $
        throwSTM (storeError noBuildSlots)
      pure False

hasRoom :: Shared -> Pool -> Bool -> STM Bool
hasRoom shared pool atZero = case pool of
  BuildPool -> do
    running <- readTVar (sharedRunning shared)
    limit <- readTVar (sharedLimit shared)
    pure (running < if atZero then max 1 limit else limit)
  DownloadPool -> (<) <$> readTVar (sharedDownloads shared) <*> readTVar (sharedDownloadLimit shared)

addRunning :: Shared -> Pool -> Int -> STM ()
addRunning shared pool n = modifyTVar' count (\current -> max 0 (current + n))
  where
    count = case pool of
      BuildPool -> sharedRunning shared
      DownloadPool -> sharedDownloads shared

giveSlot :: Shared -> Pool -> STM ()
giveSlot shared pool = addRunning shared pool (-1) >> serveLine shared

-- | Join the line.  The number is what 'leaveLine' takes; the place may have
-- been served, and left, at once.
enterLine :: Shared -> Place -> STM Int
enterLine shared place = do
  number <- readTVar (sharedArrivals shared)
  writeTVar (sharedArrivals shared) (number + 1)
  modifyTVar' (sharedLine shared) (Map.insert number place)
  serveLine shared
  pure number

leaveLine :: Shared -> Int -> STM ()
leaveLine shared number = do
  modifyTVar' (sharedLine shared) (Map.delete number)
  serveLine shared

-- | Give the free slots to those waiting, the longest waiting first.
serveLine :: Shared -> STM ()
serveLine shared = readTVar (sharedLine shared) >>= mapM_ serve . Map.toAscList
  where
    serve (number, place) = do
      room <- hasRoom shared (placePool place) (placeAtZero place)
      when room $ do
        taken <- placeTake place
        when taken $ do
          addRunning shared (placePool place) 1
          modifyTVar' (sharedLine shared) (Map.delete number)

newTicket :: IO Ticket
newTicket = Ticket <$> newTVarIO Nothing

-- | Give back the slot the ticket holds, if it holds one.
dropTicket :: Shared -> Ticket -> IO ()
dropTicket shared (Ticket held) = atomically $ do
  slot <- readTVar held
  forM_ slot $ \pool -> do
    writeTVar held Nothing
    giveSlot shared pool

-- | Run an action holding a slot of POOL: the one the ticket holds, or a free
-- one.  'NoSlotFree' when there is neither.  @bracket_@ masks the taking, so no
-- async exception can land between the commit and the release obligation being
-- installed.
withSlot :: Shared -> Ticket -> Pool -> Bool -> IO a -> IO a
withSlot shared (Ticket held) pool atZero = bracket_ acquire (atomically (giveSlot shared pool))
  where
    acquire = do
      got <- atomically $ do
        slot <- readTVar held
        if slot == Just pool
          then writeTVar held Nothing >> pure True
          else takeSlot shared pool atZero
      unless got $ throwIO (NoSlotFree pool atZero)

-- | Wait in the line until the ticket holds a slot of POOL.  An interrupted
-- waiter leaves the line; what it was given meanwhile stays in the ticket.
waitForSlot :: Shared -> Ticket -> Pool -> Bool -> IO ()
waitForSlot shared ticket@(Ticket held) pool atZero = do
  dropTicket shared ticket
  mask $ \restore -> do
    number <- atomically $ enterLine shared
      (Place pool atZero (writeTVar held (Just pool) >> pure True))
    restore (atomically (readTVar held >>= \slot -> when (slot == Nothing) retry))
      `finally` atomically (leaveLine shared number)

-- | Run BODY, which takes its slot with 'withSlot' on the ticket it is given,
-- before it starts anything.  When there is none, it is left, with every lock
-- it holds, the slot is waited for, and BODY runs again from the start: no one
-- waits for a slot holding a lock which another needs.
inLine :: Shared -> (Ticket -> IO a) -> IO a
inLine shared body = do
  ticket <- newTicket
  let attempt = try (body ticket) >>= \case
        Right result -> pure result
        Left (NoSlotFree pool atZero) -> do
          waitForSlot shared ticket pool atZero
          attempt
  attempt `finally` dropTicket shared ticket

-- | The C++ worker's message when no goal can go on with no build slots.
noBuildSlots :: String
noBuildSlots = "unable to start any build; either increase `--max-jobs' or enable distributed builds"

-- | Run an action as the single goal for a derivation, or attach to the goal
-- another client is already running.  The first client for a derivation starts
-- the build in a DAEMON-OWNED worker thread; every client (including the first)
-- then waits on that goal.  Because the build runs in its own thread, a client
-- disconnect cancels only that client's wait — the goal keeps running while any
-- other client is still interested, exactly as the C++ daemon's goal outlives
-- any one client.  When the LAST interested client leaves, the worker is killed
-- (so a single client's disconnect still kills its build, as the disconnect
-- test requires).  A client that arrives after the goal ended re-runs @build@
-- (the output is then valid, so it is a no-op recheck).  This is the in-process
-- "one goal per derivation"; the output locks still exclude other processes.
--
-- Only SUCCESS is shared.  The starter gets the goal's failure (it ran the
-- build with its own settings); a waiter whose goal failed runs its own attempt
-- with its own settings, as a waiter on the output lock would in C++.  The
-- caller shares goals only between Normal-mode requests — Check and Repair run
-- their own build (see the engine).
--
-- @build@ must own its temporary roots and store handle and tolerate a gone
-- client: the daemon-owned worker may outlive the client that started it.
withGoal :: Shared -> ByteString -> IO () -> IO ()
withGoal shared derivation build = do
  (waiter, goal, start) <- atomically $ do
    goals <- readTVar (sharedGoals shared)
    case Map.lookup derivation goals of
      Just goal -> do
        done <- readTVar (goalDone goal)
        case done of
          -- The goal already ended: re-run the build (a valid-output recheck).
          Just _ -> pure (Nothing, goal, False)
          Nothing -> do
            w <- attach goal
            started <- readTVar (goalStarted goal)
            pure (Just w, goal, not started)
      Nothing -> do
        goal <- Goal <$> newTVar [] <*> newTVar Nothing <*> newTVar False <*> newTVar Nothing
        writeTVar (sharedGoals shared) (Map.insert derivation goal goals)
        w <- attach goal
        pure (Just w, goal, True)
  case waiter of
    Nothing -> build
    Just w -> do
      when start (startGoal shared derivation goal build)
      -- Wait for the goal; if this client is cancelled (disconnect), detach.
      -- When the last interested client detaches, kill the daemon-owned worker.
      r <- atomically (readTMVar w) `onException` detach goal w
      finish start r
  where
    attach goal = do
      waiter <- newEmptyTMVar
      modifyTVar' (goalWaiters goal) (waiter :)
      pure waiter
    detach goal w = do
      toKill <- atomically $ do
        goals <- readTVar (sharedGoals shared)
        case Map.lookup derivation goals of
          Nothing -> pure Nothing
          Just current
            | goalDone current == goalDone goal -> do
                waiters <- readTVar (goalWaiters goal)
                let remaining = filter (/= w) waiters
                writeTVar (goalWaiters goal) remaining
                -- Remove only this client's goal. A later goal with the same
                -- derivation name must survive an earlier client's cleanup.
                if null remaining
                  then do
                    worker <- readTVar (goalWorker goal)
                    writeTVar (sharedGoals shared) (Map.delete derivation goals)
                    pure worker
                  else pure Nothing
            | otherwise -> pure Nothing
      forM_ toKill killThread
    -- Share only SUCCESS.  The starter ran the build with its own settings, so
    -- it gets the goal's failure.  A WAITER whose goal failed runs its own
    -- attempt with its own settings, exactly as a waiter on the output lock
    -- would in C++: the goal may have failed because of the starter's settings
    -- (silent-time, timeout, substituters) or a transient fault, which need not
    -- apply to this client.  The failure cache, when enabled, stays the only
    -- shared failure.
    finish _ GoalSucceeded = pure ()
    finish True (GoalFailed exception) = throwIO exception
    finish False (GoalFailed _exception) = build

-- | Fork the daemon-owned worker for a goal, once.  The worker runs the build,
-- records the result, notifies every waiter and removes the goal.  It is not
-- tied to any client's thread, so a client disconnect does not kill it while
-- other clients are still interested.
startGoal :: Shared -> ByteString -> Goal -> IO () -> IO ()
startGoal shared derivation goal build = do
  fork <- atomically $ do
    goals <- readTVar (sharedGoals shared)
    case Map.lookup derivation goals of
      Just current
        | goalDone current == goalDone goal -> do
            started <- readTVar (goalStarted goal)
            if started then pure False else do
              writeTVar (goalStarted goal) True
              pure True
        | otherwise -> pure False
      Nothing -> pure False
  when fork $ do
    let ended = atomically (modifyTVar' (sharedWorkers shared) (subtract 1))
        run = do
          outcome <- try build
          let result = either GoalFailed (const GoalSucceeded) outcome
          atomically $ do
            goals <- readTVar (sharedGoals shared)
            case Map.lookup derivation goals of
              Just current
                | goalDone current == goalDone goal -> do
                    writeTVar (goalDone goal) (Just result)
                    waiters <- readTVar (goalWaiters goal)
                    mapM_ (\w -> putTMVar w result) waiters
                    -- Complete and remove only the goal this worker started.
                    writeTVar (sharedGoals shared) (Map.delete derivation goals)
                | otherwise -> pure ()
              Nothing -> pure ()
    -- The worker is counted until it has ended.  It starts masked, so that a
    -- kill sent before it has run a single step still passes through `ended'.
    worker <- mask_ $ do
      atomically (modifyTVar' (sharedWorkers shared) (+ 1))
      forkIOWithUnmask (\unmask -> unmask run `finally` ended) `onException` ended
    atomically $ do
      goals <- readTVar (sharedGoals shared)
      case Map.lookup derivation goals of
        Just current
          | goalDone current == goalDone goal ->
              writeTVar (goalWorker goal) (Just worker)
          | otherwise -> pure ()
        Nothing -> pure ()