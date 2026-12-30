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
--     who finds it full waits in line, the clients taking turns and each
--     client's jobs going in the order of arrival, so that nobody waits
--     without end behind another client;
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
  , newSharedWithDefault
  , sharedSlots
  , withLimits
  , GoalResult (..)
  , withGoal
  , Pool (..)
  , Ticket
  , newTicket
  , dropTicket
  , NoSlotFree (..)
  , withSlot
  , giveSlot
  , awaitSlot
  , Owner
  , newOwner
  , Place (..)
  , enterLine
  , leaveLine
  , serveLine
  , lineLength
  , noBuildSlots
  , runningJobs
  , goalWorkers
  ) where

import Control.Concurrent (forkIOWithUnmask, killThread, ThreadId)
import Control.Concurrent.STM
  ( STM, TVar, TMVar, atomically, newTVarIO, newEmptyTMVarIO, newTVar, newEmptyTMVar
  , readTVar, writeTVar, modifyTVar', throwSTM, putTMVar, readTMVar )
import Control.Exception (Exception, SomeException, fromException, throwIO, try, onException, finally, bracket_, mask, mask_)
import Control.Monad (forM_, unless, when)
import Data.ByteString (ByteString)
import Data.List (sortOn)
import qualified Data.Map.Strict as Map
import qualified Data.Set as Set
import Goonix.Store.ReadOnly (storeError)

-- | The process-wide shared scheduler state of one daemon.
data Shared = Shared
  { sharedRunning :: !(TVar Int)
  -- ^ Number of jobs running across all clients (the shared job limit).
  , sharedDefault :: !(STM Int)
  -- ^ The daemon's build-max-jobs or, by default, its available capacity.
  , sharedAsked :: !(TVar Asked)
  -- ^ Explicit build-max-jobs settings of the requests running now.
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
  , sharedDownloadsAsked :: !(TVar Asked)
  -- ^ The same for substituters, with build-max-download-jobs; the daemon's own
  -- limit is 'ownDownloadLimit'.
  , sharedBuildLine :: !(TVar Line)
  -- ^ Who waits for a slot of the job limit.
  , sharedDownloadLine :: !(TVar Line)
  , sharedArrivals :: !(TVar Int)
  -- ^ The next number for an owner, a place or a turn.
  }

-- | Who waits for a slot of one pool.  The clients take turns: one which has
-- been given a slot goes behind the others which wait.
data Line = Line
  { lineTurns :: !(Map.Map Int Int)
  -- ^ The clients which wait, by the number of their turn.
  , lineClients :: !(Map.Map Int Client)
  }

data Client = Client
  { clientTurn :: !Int
  , clientPlaces :: !(Map.Map Int (Map.Map Int Place))
  -- ^ By the kind of job, then by the order of arrival; no kind is empty.
  }

-- | The limits running requests ask for, each with how many ask for it.
type Asked = Map.Map Int Int

-- | What a slot is taken of: the job limit, or the limit which downloads have
-- of their own.
data Pool = BuildPool | DownloadPool
  deriving (Eq, Show)

-- | How many substituters the daemon runs at once when no client asks for more.
ownDownloadLimit :: Int
ownDownloadLimit = 8

-- | Whose a place is: a client, and the kind of its job.  All the places of one
-- owner may take a slot, or none.
type Owner = (Int, Int)

-- | A place in the line.
data Place = Place
  { placeOwner :: !Owner
  , placePool :: !Pool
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
newShared limit = newSharedWithDefault (pure (max 0 limit))

newSharedWithDefault :: STM Int -> IO Shared
newSharedWithDefault capacity = Shared <$> newTVarIO 0 <*> pure capacity
  <*> newTVarIO Map.empty <*> newTVarIO Map.empty
  <*> newTVarIO 0 <*> newTVarIO 0 <*> newTVarIO Map.empty <*> newTVarIO (Line Map.empty Map.empty)
  <*> newTVarIO (Line Map.empty Map.empty) <*> newTVarIO 0

lineOf :: Shared -> Pool -> TVar Line
lineOf shared BuildPool = sharedBuildLine shared
lineOf shared DownloadPool = sharedDownloadLine shared

-- | The number of daemon-owned workers still running, cleanup included.
goalWorkers :: Shared -> STM Int
goalWorkers shared = readTVar (sharedWorkers shared)

sharedSlots :: Shared -> IO Int
sharedSlots shared = atomically (buildLimit shared)

buildLimit :: Shared -> STM Int
buildLimit shared = atLeast <$> sharedDefault shared <*> readTVar (sharedAsked shared)

downloadLimit :: Shared -> STM Int
downloadLimit shared = atLeast ownDownloadLimit <$> readTVar (sharedDownloadsAsked shared)

atLeast :: Int -> Asked -> Int
atLeast own asked = maybe own (max own . fst) (Map.lookupMax asked)

-- | Each request has its own job limit, one by default.  A higher limit
-- raises the shared bound while the request runs.  A lower one applies
-- only to the request that named it.  A falling bound stops no builder.
withLimits :: Shared -> Maybe Int -> Int -> IO a -> IO a
withLimits shared builds downloads = bracket_ (change 1) (change (-1))
  where
    change n = atomically $ do
      forM_ builds $ \limit -> modifyTVar' (sharedAsked shared) (count n (max 0 limit))
      modifyTVar' (sharedDownloadsAsked shared) (count n (max 0 downloads))
      serveLine shared
    count n = Map.alter (\held -> case maybe n (+ n) held of
      0 -> Nothing
      total -> Just total)

runningJobs :: Shared -> IO Int
runningJobs shared = atomically (readTVar (sharedRunning shared))

-- | How many wait for a slot.
lineLength :: Shared -> STM Int
lineLength shared = sum <$> mapM (fmap count . readTVar . lineOf shared) [BuildPool, DownloadPool]
  where
    count line = sum [Map.size places | client <- Map.elems (lineClients line), places <- Map.elems (clientPlaces client)]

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
      limit <- buildLimit shared
      when (pool == BuildPool && limit == 0 && not atZero) $
        throwSTM (storeError noBuildSlots)
      pure False

hasRoom :: Shared -> Pool -> Bool -> STM Bool
hasRoom shared pool atZero = case pool of
  BuildPool -> do
    running <- readTVar (sharedRunning shared)
    limit <- buildLimit shared
    pure (running < if atZero then max 1 limit else limit)
  DownloadPool -> (<) <$> readTVar (sharedDownloads shared) <*> downloadLimit shared

addRunning :: Shared -> Pool -> Int -> STM ()
addRunning shared pool n = modifyTVar' count (\current -> max 0 (current + n))
  where
    count = case pool of
      BuildPool -> sharedRunning shared
      DownloadPool -> sharedDownloads shared

giveSlot :: Shared -> Pool -> STM ()
giveSlot shared pool = addRunning shared pool (-1) >> serveLine shared

nextNumber :: Shared -> STM Int
nextNumber shared = do
  number <- readTVar (sharedArrivals shared)
  writeTVar (sharedArrivals shared) (number + 1)
  pure number

-- | Join the line.  The place may have been served, and left, at once.
enterLine :: Shared -> Place -> STM ()
enterLine shared place = do
  number <- nextNumber shared
  let (client, kind) = placeOwner place
      arrived = Map.singleton number place
      joined line = case Map.lookup client (lineClients line) of
        Just known -> line
          { lineClients = Map.insert client known
              { clientPlaces = Map.insertWith Map.union kind arrived (clientPlaces known) } (lineClients line) }
        -- A client which did not wait goes behind those which do.
        Nothing -> Line (Map.insert number client (lineTurns line))
          (Map.insert client (Client number (Map.singleton kind arrived)) (lineClients line))
  modifyTVar' (lineOf shared (placePool place)) joined
  servePool shared (placePool place)

-- | Take out of the line all that CLIENT has waiting there, in one step,
-- however much that is.
leaveLine :: Shared -> Int -> STM ()
leaveLine shared client = do
  forM_ [BuildPool, DownloadPool] $ \pool -> do
    line <- readTVar (lineOf shared pool)
    forM_ (Map.lookup client (lineClients line)) $ \known ->
      writeTVar (lineOf shared pool)
        (Line (Map.delete (clientTurn known) (lineTurns line)) (Map.delete client (lineClients line)))
  serveLine shared

-- | A number no other request has, for the 'Owner's of its places.
newOwner :: Shared -> STM Int
newOwner = nextNumber

-- | Give the free slots to those waiting.
serveLine :: Shared -> STM ()
serveLine shared = mapM_ (servePool shared) [BuildPool, DownloadPool]

-- | Give the free slots of POOL to those waiting, the clients in turn.  An
-- owner which may not take one is not asked again for its other places: a
-- client with thousands of jobs in the line costs one question, not one each,
-- and nothing is asked while there is no slot.
servePool :: Shared -> Pool -> STM ()
servePool shared pool = do
  line <- readTVar (lineOf shared pool)
  unless (Map.null (lineTurns line)) $ walk line False (-1) Set.empty
  where
    -- LINE as it is to be, whether it differs from what is stored, the turn
    -- reached and the owners which were refused.
    walk line changed after refused = do
      -- Not even who may start at a zero limit finds room: nobody does.
      room <- hasRoom shared pool True
      case Map.lookupGT after (lineTurns line) of
        Just (turn, client) | room, Just known <- Map.lookup client (lineClients line) -> do
          -- The kind which has waited longest first.
          let kinds = sortOn (fmap fst . Map.lookupMin . snd) (Map.toList (clientPlaces known))
          serve client refused kinds >>= \case
            (refused', Just (kind, number)) -> do
              left <- gone line client known kind number
              walk left True turn refused'
            (refused', Nothing) -> walk line changed turn refused'
        _ -> when changed $ writeTVar (lineOf shared pool) line
    -- The place of CLIENT which takes a slot now, if one does.
    serve _ refused [] = pure (refused, Nothing)
    serve client refused ((kind, places) : others) = case Map.lookupMin places of
      Just (number, place) | Set.notMember (client, kind) refused -> do
        room <- hasRoom shared pool (placeAtZero place)
        if not room then serve client refused others else do
          taken <- placeTake place
          if taken
            then do
              addRunning shared pool 1
              pure (refused, Just (kind, number))
            else serve client (Set.insert (client, kind) refused) others
      _ -> serve client refused others
    -- The line without the place served; its client, if it still waits, is
    -- now behind all others.
    gone line client known kind number = do
      let places = Map.update (nonEmpty . Map.delete number) kind (clientPlaces known)
          turns = Map.delete (clientTurn known) (lineTurns line)
      if Map.null places
        then pure (Line turns (Map.delete client (lineClients line)))
        else do
          turn <- nextNumber shared
          pure (Line (Map.insert turn client turns)
                 (Map.insert client (Client turn places) (lineClients line)))
    nonEmpty places = if Map.null places then Nothing else Just places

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

-- | Join the line for a slot of POOL, for a job of OWNER which has stopped
-- until it has one.  MAY says, when the turn comes, whether the job goes on
-- now; if it does, the ticket holds the slot.
awaitSlot :: Shared -> Owner -> Ticket -> Pool -> Bool -> STM Bool -> STM ()
awaitSlot shared owner (Ticket held) pool atZero may = enterLine shared $ Place owner pool atZero $ do
  yes <- may
  when yes $ writeTVar held (Just pool)
  pure yes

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
-- with its own settings, as a waiter on the output lock would in C++.  A goal
-- which found no slot has not failed: its waiters get 'NoSlotFree' as its
-- starter does, and their jobs wait in the line too.  The caller shares goals
-- only between Normal-mode requests — Check and Repair run their own build
-- (see the engine).
--
-- @build@ must own its temporary roots and store handle and tolerate a gone
-- client: the daemon-owned worker may outlive the client that started it.
-- WAITING runs before this client waits for a goal another started.
-- MAYWAIT says whether this client's job may wait for a build slot: one of a
-- client with no build slots may not, and finds that out for itself.
withGoal :: Shared -> ByteString -> Bool -> IO () -> IO () -> IO ()
withGoal shared derivation mayWait waiting build = mask $ \restore -> do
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
    Nothing -> restore build
    Just w -> do
      -- Masked from attaching to waiting, so that a client which is cancelled
      -- (disconnect) at any point of it detaches, and a goal which is marked
      -- started has its worker.  When the last interested client detaches, the
      -- daemon-owned worker is killed.
      (started, r) <- (`onException` detach goal w) $ do
        -- Two clients may both find the goal not yet started.  One of them
        -- starts it, and the other waits for it as any later client does.
        started <- if start then startGoal shared derivation goal build else pure False
        unless started (restore waiting)
        r <- restore (atomically (readTMVar w))
        pure (started, r)
      restore (finish started r)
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
    finish False (GoalFailed exception)
      -- To run the build here would be to run it outside a goal, and the
      -- starter's next goal would wait for the output lock with a slot.
      | Just (NoSlotFree pool _) <- fromException exception
      , pool == DownloadPool || mayWait = throwIO exception
      | otherwise = build

-- | Fork the daemon-owned worker for a goal, once, and say whether this call
-- did.  The worker runs the build, records the result, notifies every waiter
-- and removes the goal.  It is not tied to any client's thread, so a client
-- disconnect does not kill it while other clients are still interested.  It is
-- called masked: who marks the goal started also forks and records its worker.
startGoal :: Shared -> ByteString -> Goal -> IO () -> IO Bool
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
  pure fork
