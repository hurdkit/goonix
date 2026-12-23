{-# LANGUAGE GHC2024 #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE StrictData #-}
-- | One client request interpreted by the pure scheduler. Jobs discover
-- dependencies lazily; the model controls slots, starts and blocked failures.
module Goonix.Build.Runtime
  ( JobSpec (..)
  , Outcome (..)
  , GoalFailure (..)
  , runScheduled
  , runScheduledWithCancel
  , runScheduledShared
  , runScheduledReporting
  , runScheduledCounted
  , spawnWorker
  ) where

import Control.Applicative ((<|>))
import Control.Concurrent (ThreadId, forkIO, forkIOWithUnmask, killThread)
import Control.Concurrent.MVar (MVar, newEmptyMVar, putMVar, takeMVar, tryPutMVar, readMVar)
import Control.Concurrent.STM (TQueue, TVar, atomically, modifyTVar', newTQueueIO, newTVarIO, readTQueue, readTVar, retry, tryReadTQueue, writeTQueue, writeTVar)
import Control.Exception (Exception (displayException), SomeException, fromException, mask, mask_, onException, throwIO, try, toException, finally, uninterruptibleMask_)
import Control.Monad (foldM, forM, forM_, unless, void, when)
import Data.ByteString (ByteString)
import qualified Data.ByteString.Char8 as C
import qualified Data.Map.Strict as Map
import qualified Data.Set as Set
import Data.Word (Word32)
import Goonix.Build.Scheduler (Action (..), Event (..), Job (..), JobKind (..), Status (..), State, addJob, addDependencyJobsWithKinds, initialState, jobs, step, work, unfinishedJobs)
import Goonix.Build.Shared (Shared)
import Goonix.Failure (failureText)
import Goonix.Store.ReadOnly (StoreError (..), storeError)

data JobSpec = JobSpec
  { jobId :: !ByteString
  , jobWanted :: !(Set.Set ByteString)
  , jobKind :: !JobKind
  , jobRun :: !(Set.Set ByteString -> (ByteString -> IO Bool) -> IO (Outcome [Dependency]))
  }

data Outcome a = Done | Need a deriving (Eq, Show)

-- | A derivation goal that failed, as C++ done() records it
-- (nix/libstore/build.cc).  The two flags are what Worker::exitStatus makes a
-- failed request's status of; the message is what C++ prints for the goal,
-- which the request's answer does not repeat.
data GoalFailure = GoalFailure
  { goalFailureMessage :: !ByteString
  , goalFailurePermanent :: !Bool
  -- ^ PermanentFailure, CachedFailure or InputRejected.
  , goalFailureTimedOut :: !Bool
  } deriving (Eq, Show)

instance Exception GoalFailure where
  displayException = C.unpack . goalFailureMessage
type Dependency = (ByteString, Set.Set ByteString, JobKind)
data Result = Result !ByteString !(Either SomeException (Outcome [Dependency]))

data RuntimeEvent = Cancelled | Finished | Progress Result | Blocking | Stalled [ByteString]

data Runtime = Runtime
  { rtSpecs :: !(TVar (Map.Map ByteString JobSpec))
  , rtState :: !(TVar State)
  , rtQueue :: !(TQueue Result)
  , rtActive :: !(TVar (Map.Map ByteString (ThreadId, MVar ())))
  , rtFailures :: !(TVar (Map.Map ByteString SomeException))
  , rtKeepGoing :: !Bool
  , rtCancelled :: !(TVar Bool)
  , rtShared :: !(Maybe Shared)
  , rtRestart :: !(TVar (Set.Set ByteString))
  -- ^ HS-12: the process-wide shared job limit, if this request runs under one.
  , rtRequested :: ![ByteString]
  -- ^ The jobs the client asked for.
  , rtBlocked :: !(TVar (Set.Set ByteString))
  -- ^ Blocked jobs not reported yet.
  , rtReport :: !(ByteString -> Int -> IO ())
  -- ^ A derivation that is not built because that many of its dependencies
  -- failed.
  }

-- The callback creates a newly discovered job, or adds its wanted outputs
-- to an existing job. It never starts a builder; only step's Start does.
runScheduled :: Int -> Maybe Int -> Bool -> (ByteString -> Set.Set ByteString -> JobKind -> IO JobSpec) -> [JobSpec] -> IO ()
runScheduled slots downloadSlots keepGoing discover initialSpecs = runScheduledWithCancel slots downloadSlots keepGoing discover initialSpecs (atomically retry)
runScheduledWithCancel :: Int -> Maybe Int -> Bool -> (ByteString -> Set.Set ByteString -> JobKind -> IO JobSpec) -> [JobSpec] -> IO () -> IO ()
runScheduledWithCancel = runScheduledShared Nothing
runScheduledShared :: Maybe Shared -> Int -> Maybe Int -> Bool -> (ByteString -> Set.Set ByteString -> JobKind -> IO JobSpec) -> [JobSpec] -> IO () -> IO ()
runScheduledShared = runScheduledReporting (\_ _ -> pure ())
runScheduledReporting :: (ByteString -> Int -> IO ()) -> Maybe Shared -> Int -> Maybe Int -> Bool -> (ByteString -> Set.Set ByteString -> JobKind -> IO JobSpec) -> [JobSpec] -> IO () -> IO ()
runScheduledReporting report shared slots downloadSlots keepGoing discover initialSpecs cancel =
  runScheduledWith report shared slots downloadSlots keepGoing discover initialSpecs cancel >> pure ()

-- | The deterministic count of pure scheduler work for a completed request.
-- Production callers discard it; the pure suite uses it to reject growth from
-- repeatedly rescanning every known job for each source completion.
runScheduledCounted :: Maybe Shared -> Int -> Maybe Int -> Bool -> (ByteString -> Set.Set ByteString -> JobKind -> IO JobSpec) -> [JobSpec] -> IO () -> IO Integer
runScheduledCounted = runScheduledWith (\_ _ -> pure ())
runScheduledWith :: (ByteString -> Int -> IO ()) -> Maybe Shared -> Int -> Maybe Int -> Bool -> (ByteString -> Set.Set ByteString -> JobKind -> IO JobSpec) -> [JobSpec] -> IO () -> IO Integer
runScheduledWith report shared slots downloadSlots keepGoing discover initialSpecs cancel = do
  -- --max-jobs=0 limits builders.  A substituter still runs, one at a time
  -- (C++ SubstitutionGoal::tryToRun): with no build slots, downloads that have
  -- no slots of their own get one.
  let downloadLimit = downloadSlots <|> (if slots <= 0 then Just 1 else Nothing)
  state <- foldM add (initialState (max 0 slots) downloadLimit keepGoing) initialSpecs
  runtime <- Runtime <$> newTVarIO Map.empty <*> newTVarIO state <*> newTQueueIO
    <*> newTVarIO Map.empty <*> newTVarIO Map.empty <*> pure keepGoing <*> newTVarIO False <*> pure shared
    <*> newTVarIO Set.empty <*> pure (map jobId initialSpecs) <*> newTVarIO Set.empty <*> pure report
  forM_ initialSpecs (register runtime)
  watcher <- forkIO $ cancel >> atomically (writeTVar (rtCancelled runtime) True)
  finalState <- dispatch runtime state `onException` uninterruptibleMask_ (cancelActive runtime)
    `finally` killThread watcher
  pure (work finalState)
  where
    add state spec = either (throwIO . storeError) pure (addJob (jobId spec) (jobKind spec) [] state)

    register runtime spec = atomically $ writeTVar (rtSpecs runtime) =<<
      Map.insertWith unionWanted (jobId spec) spec <$> readTVar (rtSpecs runtime)
    unionWanted new old = old { jobWanted = Set.union (jobWanted old) (jobWanted new) }

    dispatch runtime state = do
      let (next, actions) = step Tick state
      atomically $ writeTVar (rtState runtime) next
      forM_ actions (perform runtime)
      reportBlocked runtime next
      event <- atomically $ do
        stopped <- readTVar (rtCancelled runtime)
        active <- readTVar (rtActive runtime)
        if stopped
          then pure Cancelled
          else if unfinishedJobs next == 0 && Map.null active
            then pure Finished
            else do
              queued <- tryReadTQueue (rtQueue runtime)
              case queued of
                Just result -> pure (Progress result)
                -- A step blocks only the direct dependants of what failed;
                -- those of the ones it blocked are for the next step.
                Nothing | Map.null active, not (null actions) -> pure Blocking
                Nothing | Map.null active -> pure (Stalled
                  [name | (name, job) <- Map.toList (jobs next),
                    status job == Waiting || status job == Running])
                Nothing -> retry
      case event of
        Cancelled -> do
          uninterruptibleMask_ (cancelActive runtime)
          throwIO (storeError "client disconnected during build")
        Finished -> finish runtime next
        Progress result -> handleResult runtime next result >>= dispatch runtime
        Blocking -> dispatch runtime next
        Stalled waiting -> throwIO (storeError ("build cannot continue; waiting jobs: " <> C.unpack (C.intercalate ", " waiting)))

    finish runtime state = do
      failures <- atomically (readTVar (rtFailures runtime))
      case Map.elems failures of
        [] -> pure state
        exception:_ -> throwIO $ case mapM fromException (Map.elems failures) of
          -- C++ buildPaths names the goals asked for that failed.
          Just goals -> requestFailed [name | name <- rtRequested runtime, Map.member name failures] goals
          Nothing -> originalError exception

    handleResult runtime state (Result name result) = do
      atomically $ writeTVar (rtActive runtime) =<< Map.delete name <$> readTVar (rtActive runtime)
      let (next, actions) = case result of
            Left _ -> step (FailedEvent name) state
            Right Done -> step (Completed name) state
            Right (Need _) -> (state, [])
      case result of
        Left exception -> do
          atomically $ writeTVar (rtFailures runtime) =<<
            Map.insert name exception <$> readTVar (rtFailures runtime)
          atomically $ writeTVar (rtState runtime) next
          forM_ actions (perform runtime)
          unless (rtKeepGoing runtime) $ uninterruptibleMask_ $ do
            cancelActive runtime
            forM_ (fromException exception :: Maybe GoalFailure) $ \_ ->
              reportWaiting runtime next name
            -- Without keep-going C++ ends with the first goal asked for that
            -- fails, the failed one or one that needs it.
            throwIO $ case fromException exception of
              Just goal -> requestFailed [requestedNeeding next (rtRequested runtime) name] [goal]
              Nothing -> originalError exception
          pure next
        Right Done -> do
          (next, actions) <- atomically $ do
            restart <- Set.member name <$> readTVar (rtRestart runtime)
            if restart
              then do
                modifyTVar' (rtRestart runtime) (Set.delete name)
                pure (step (RestartCompleted name) state)
              else pure (next, actions)
          atomically $ writeTVar (rtState runtime) next
          forM_ actions (perform runtime)
          pure next
        Right (Need required) -> do
          withDependencies <- either (throwIO . storeError) pure
            (addDependencyJobsWithKinds [(path, kind) | (path, _, kind) <- required] state)
          widened <- forM required $ \(dependency, wanted, dependencyKind) -> do
            known <- Map.member dependency <$> atomically (readTVar (rtSpecs runtime))
            if known
              then widen runtime dependency wanted
              else discover dependency wanted dependencyKind >>= register runtime >> pure False
          let (next, actions) = step
                (WaitAndRestart name [path | (path, _, _) <- required]
                  [dependency | ((dependency, _, _), yes) <- zip required widened, yes])
                withDependencies
          atomically $ writeTVar (rtState runtime) next
          forM_ actions (perform runtime)
          pure next

    -- A new output selection makes a running goal rerun after this pass, or
    -- reopens a successful goal before its new dependent is allowed to run.
    -- Empty already means all outputs and must not be widened to a subset.
    widen runtime dependency wanted = atomically $ do
      specs <- readTVar (rtSpecs runtime)
      case Map.lookup dependency specs of
        Nothing -> pure False
        Just spec -> do
          let old = jobWanted spec
              new = if Set.null old || Set.null wanted then Set.empty else Set.union old wanted
              fresh = new /= old
          active <- Map.member dependency <$> readTVar (rtActive runtime)
          when fresh $ do
            writeTVar (rtSpecs runtime) (Map.insert dependency spec { jobWanted = new } specs)
            when active $ modifyTVar' (rtRestart runtime) (Set.insert dependency)
          pure (fresh && not active)

    pendingDerivation runtime path = do
      current <- atomically $ readTVar (rtState runtime)
      pure $ case Map.lookup path (jobs current) of
        Just job -> kind job == BuildJob && (status job == Waiting || status job == Running)
        Nothing -> False

    -- C++ inputsRealised: with --keep-going a goal waits for all of its
    -- dependencies before it says how many failed.
    reportBlocked runtime state = do
      blocked <- atomically (readTVar (rtBlocked runtime))
      forM_ (Set.toList blocked) $ \name ->
        forM_ (Map.lookup name (jobs state)) $ \job -> do
          let ended = [fmap status (Map.lookup dependency (jobs state)) | dependency <- dependencies job]
          when (all (`elem` map Just [Succeeded, Failed, Blocked]) ended) $ do
            atomically $ modifyTVar' (rtBlocked runtime) (Set.delete name)
            rtReport runtime name (length (filter (`elem` map Just [Failed, Blocked]) ended))

    -- Without --keep-going C++ wakes the goals waiting for the failed one in
    -- turn, one failed dependency each, until one the client asked for ends.
    reportWaiting runtime state failed = above Set.empty [failed]
      where
        above seen level
          | any (`elem` rtRequested runtime) level = pure ()
          | otherwise = do
              let waiting = [(name, kind job) | (name, job) <- Map.toList (jobs state),
                    Set.notMember name seen, any (`elem` level) (dependencies job)]
              tell waiting
              unless (null waiting) $
                above (Set.union seen (Set.fromList (map fst waiting))) (map fst waiting)
        tell [] = pure ()
        tell ((name, jobKind'):rest) = do
          when (jobKind' == BuildJob) $ rtReport runtime name 1
          unless (name `elem` rtRequested runtime) $ tell rest

    perform runtime (Start name) = do
      specs <- atomically $ readTVar (rtSpecs runtime)
      case Map.lookup name specs of
        Nothing -> throwIO (storeError "scheduler started an unknown job")
        Just spec -> do
          (worker, start, done) <- spawnWorker $ do
            -- The daemon-wide build-max-jobs slot is taken where a
            -- builder or substituter actually starts (inside the job
            -- body, in the engine), not here: a job that only waits --
            -- on another client's goal, on an output lock, or on
            -- already-valid outputs -- holds no slot, matching the C++
            -- daemon's nrLocalBuilds.  The daemon-owned worker of a
            -- shared goal takes the slot inside its own build, so the
            -- count follows the builder even after the client that
            -- started the goal has gone.
            result <- try (jobRun spec (jobWanted spec) (pendingDerivation runtime))
            atomically $ writeTQueue (rtQueue runtime) (Result name result)
          atomically $ do
            active <- readTVar (rtActive runtime)
            writeTVar (rtActive runtime) (Map.insert name (worker, done) active)
          putMVar start ()
    perform runtime (Fail name) = do
      current <- atomically $ readTVar (rtState runtime)
      when (fmap kind (Map.lookup name (jobs current)) == Just BuildJob) $
        atomically $ modifyTVar' (rtBlocked runtime) (Set.insert name)
      let message = "build of `" <> name <> "' failed because an input failed"
      atomically $ writeTVar (rtFailures runtime) =<<
        Map.insert name (toException (GoalFailure message False False)) <$> readTVar (rtFailures runtime)
    perform _ (Finish _) = pure ()
    perform _ (ReportFailure _) = pure ()

    cancelActive runtime = do
      active <- atomically $ do
        current <- readTVar (rtActive runtime)
        writeTVar (rtActive runtime) Map.empty
        pure (Map.elems current)
      forM_ active $ \(worker, done) -> do
        killThread worker
        takeMVar done

-- | Start a worker held until its start MVar is filled.  The completion
-- signal belongs to the worker protocol, including cancellation before start.
spawnWorker :: IO () -> IO (ThreadId, MVar (), MVar ())
spawnWorker work = do
  done <- newEmptyMVar
  start <- newEmptyMVar
  worker <- mask_ $ forkIOWithUnmask $ \unmask ->
    unmask (takeMVar start >> work) `finally` void (tryPutMVar done ())
  pure (worker, start, done)

originalError :: SomeException -> StoreError
originalError exception
  | Just stored <- fromException exception = stored
  | Just goal <- fromException exception = StoreError (goalFailureMessage goal) (exitStatus [goal])
  | otherwise = StoreError (failureText exception) 1

-- | C++ LocalStore::buildPaths: "build of `a', `b' failed", with the goals in
-- the order of their names.
requestFailed :: [ByteString] -> [GoalFailure] -> StoreError
requestFailed names goals = StoreError
  ("build of " <> C.intercalate ", " ["`" <> name <> "'" | name <- Set.toAscList (Set.fromList names)] <> " failed")
  (exitStatus goals)

-- | NAME itself when the client asked for it, else the first by name of the
-- goals asked for that need it.
requestedNeeding :: State -> [ByteString] -> ByteString -> ByteString
requestedNeeding state requested name
  | name `elem` requested = name
  | otherwise = case filter needs (Set.toAscList (Set.fromList requested)) of
      goal : _ -> goal
      [] -> name
  where
    needs goal = Set.member name (reach Set.empty [goal])
    reach seen [] = seen
    reach seen (next : rest)
      | Set.member next seen = reach seen rest
      | otherwise = reach (Set.insert next seen)
          (maybe [] dependencies (Map.lookup next (jobs state)) ++ rest)

-- | C++ Worker::exitStatus (nix/libstore/build.cc): 101 when a build timed
-- out, else 100 when one failed permanently, else 1.
exitStatus :: [GoalFailure] -> Word32
exitStatus goals
  | any goalFailureTimedOut goals = 101
  | any goalFailurePermanent goals = 100
  | otherwise = 1
