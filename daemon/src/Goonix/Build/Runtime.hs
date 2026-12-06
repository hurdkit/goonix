{-# LANGUAGE GHC2024 #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE StrictData #-}
-- | One client request interpreted by the pure scheduler. Jobs discover
-- dependencies lazily; the model controls slots, starts and blocked failures.
module Goonix.Build.Runtime
  ( JobSpec (..)
  , Outcome (..)
  , runScheduled
  , runScheduledWithCancel
  , runScheduledShared
  , runScheduledCounted
  , spawnWorker
  ) where

import Control.Concurrent (ThreadId, forkIO, forkIOWithUnmask, killThread)
import Control.Concurrent.MVar (MVar, newEmptyMVar, putMVar, takeMVar, tryPutMVar, readMVar)
import Control.Concurrent.STM (TQueue, TVar, atomically, modifyTVar', newTQueueIO, newTVarIO, readTQueue, readTVar, retry, tryReadTQueue, writeTQueue, writeTVar)
import Control.Exception (SomeException, fromException, mask, mask_, onException, throwIO, try, toException, finally, uninterruptibleMask_)
import Control.Monad (foldM, forM, forM_, unless, void, when)
import Data.ByteString (ByteString)
import qualified Data.ByteString.Char8 as C
import qualified Data.Map.Strict as Map
import qualified Data.Set as Set
import Goonix.Build.Scheduler (Action (..), Event (..), Job (..), JobKind (..), Status (..), State, addJob, addDependencyJobsWithKinds, initialState, jobs, step, work, unfinishedJobs, pendingDependencies, reverseDependencies)
import Goonix.Build.Shared (Shared, acquireSlot, releaseSlot)
import Goonix.Store.ReadOnly (StoreError (..), storeError)
import System.IO (BufferMode (NoBuffering), hPutStrLn, hSetBuffering, stderr)

h3Trace :: String -> IO ()
h3Trace message = do
  hSetBuffering stderr NoBuffering
  hPutStrLn stderr ("[H3TRACE] " ++ message)

data JobSpec = JobSpec
  { jobId :: !ByteString
  , jobWanted :: !(Set.Set ByteString)
  , jobKind :: !JobKind
  , jobRun :: !(Set.Set ByteString -> (ByteString -> IO Bool) -> IO (Outcome [Dependency]))
  }

data Outcome a = Done | Need a deriving (Eq, Show)
type Dependency = (ByteString, Set.Set ByteString, JobKind)
data Result = Result !ByteString !(Either SomeException (Outcome [Dependency]))

data RuntimeEvent = Cancelled | Finished | Progress Result | Stalled [ByteString]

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
  }

-- The callback creates a newly discovered job, or adds its wanted outputs
-- to an existing job. It never starts a builder; only step's Start does.
runScheduled :: Int -> Maybe Int -> Bool -> (ByteString -> Set.Set ByteString -> JobKind -> IO JobSpec) -> [JobSpec] -> IO ()
runScheduled slots downloadSlots keepGoing discover initialSpecs = runScheduledWithCancel slots downloadSlots keepGoing discover initialSpecs (atomically retry)
runScheduledWithCancel :: Int -> Maybe Int -> Bool -> (ByteString -> Set.Set ByteString -> JobKind -> IO JobSpec) -> [JobSpec] -> IO () -> IO ()
runScheduledWithCancel = runScheduledShared Nothing
runScheduledShared :: Maybe Shared -> Int -> Maybe Int -> Bool -> (ByteString -> Set.Set ByteString -> JobKind -> IO JobSpec) -> [JobSpec] -> IO () -> IO ()
runScheduledShared shared slots downloadSlots keepGoing discover initialSpecs cancel =
  runScheduledCounted shared slots downloadSlots keepGoing discover initialSpecs cancel >> pure ()

-- | The deterministic count of pure scheduler work for a completed request.
-- Production callers discard it; the pure suite uses it to reject growth from
-- repeatedly rescanning every known job for each source completion.
runScheduledCounted :: Maybe Shared -> Int -> Maybe Int -> Bool -> (ByteString -> Set.Set ByteString -> JobKind -> IO JobSpec) -> [JobSpec] -> IO () -> IO Integer
runScheduledCounted shared slots downloadSlots keepGoing discover initialSpecs cancel = do
  state <- foldM add (initialState (max 0 slots) downloadSlots keepGoing) initialSpecs
  runtime <- Runtime <$> newTVarIO Map.empty <*> newTVarIO state <*> newTQueueIO
    <*> newTVarIO Map.empty <*> newTVarIO Map.empty <*> pure keepGoing <*> newTVarIO False <*> pure shared
    <*> newTVarIO Set.empty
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
        Stalled waiting -> throwIO (storeError ("build cannot continue; waiting jobs: " <> C.unpack (C.intercalate ", " waiting)))

    finish runtime state = do
      failures <- Map.elems <$> atomically (readTVar (rtFailures runtime))
      case failures of
        [] -> pure state
        exception:_ -> throwIO (if rtKeepGoing runtime then keepGoingError exception else originalError exception)

    handleResult runtime state (Result name result) = do
      atomically $ writeTVar (rtActive runtime) =<< Map.delete name <$> readTVar (rtActive runtime)
      h3Trace ("RESULT " ++ C.unpack name ++ " " ++ show (either (const "ERROR") (const "OK") result))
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
            throwIO (originalError exception)
          pure next
        Right Done -> do
          restart <- Set.member name <$> atomically (readTVar (rtRestart runtime))
          h3Trace ("DONE " ++ C.unpack name ++ " restartPending=" ++ show restart
            ++ " dependants=" ++ show (Map.findWithDefault Set.empty name (reverseDependencies state))
            ++ " beforePending=" ++ show (pendingDependencies state)
            ++ " afterPending=" ++ show (pendingDependencies next))
          (next, actions) <- atomically $ do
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
    widen runtime dependency wanted = do
      (fresh, active, old, current) <- atomically $ do
        specs <- readTVar (rtSpecs runtime)
        case Map.lookup dependency specs of
          Nothing -> pure (False, False, Set.empty, Map.empty)
          Just spec -> do
            let old = jobWanted spec
                new = if Set.null old || Set.null wanted then Set.empty else Set.union old wanted
                fresh = new /= old
            active <- Map.member dependency <$> readTVar (rtActive runtime)
            current <- readTVar (rtState runtime)
            when fresh $ do
              writeTVar (rtSpecs runtime) (Map.insert dependency spec { jobWanted = new } specs)
              when active $ modifyTVar' (rtRestart runtime) (Set.insert dependency)
            pure (fresh, active, old, jobs current)
      h3Trace ("WIDEN " ++ C.unpack dependency ++ " old=" ++ show old ++ " add=" ++ show wanted ++ " active=" ++ show active ++ " state=" ++ show (status <$> Map.lookup dependency current))
      pure (fresh && not active)

    pendingDerivation runtime path = do
      current <- atomically $ readTVar (rtState runtime)
      pure $ case Map.lookup path (jobs current) of
        Just job -> kind job == BuildJob && (status job == Waiting || status job == Running)
        Nothing -> False

    perform runtime (Start name) = do
      current <- atomically (readTVar (rtState runtime))
      h3Trace ("START " ++ C.unpack name ++ " pending=" ++ show (Map.findWithDefault (-1) name (pendingDependencies current))
        ++ " deps=" ++ show (dependencies <$> Map.lookup name (jobs current)))
      specs <- atomically $ readTVar (rtSpecs runtime)
      case Map.lookup name specs of
        Nothing -> throwIO (storeError "scheduler started an unknown job")
        Just spec -> do
          (worker, start, done) <- spawnWorker $ do
            -- HS-12: admit this job against the process-wide shared job limit
            -- before it runs, so the daemon-wide build-max-jobs bounds all
            -- clients together.  Acquired in the worker (not the dispatch
            -- loop) so the loop stays free to process completions that
            -- release slots.  Released once acquired, even if the job fails.
            result <- case rtShared runtime of
              Nothing -> try (jobRun spec (jobWanted spec) (pendingDerivation runtime))
              Just shared | jobKind spec == GraphJob ->
                -- A graph goal is not a build goal: it must not occupy the
                -- daemon-wide slot while another derivation builds.
                try (jobRun spec (jobWanted spec) (pendingDerivation runtime))
              Just shared -> do
                acquireSlot shared
                (try (jobRun spec (jobWanted spec) (pendingDerivation runtime))) `finally` releaseSlot shared
            atomically $ writeTQueue (rtQueue runtime) (Result name result)
          atomically $ do
            active <- readTVar (rtActive runtime)
            writeTVar (rtActive runtime) (Map.insert name (worker, done) active)
          putMVar start ()
    perform runtime (Fail name) = do
      let message = "build of `" <> name <> "' failed because an input failed"
      atomically $ writeTVar (rtFailures runtime) =<<
        Map.insert name (toException (StoreError message 1)) <$> readTVar (rtFailures runtime)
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
originalError exception = case fromException exception of
  Just stored -> stored
  Nothing -> StoreError (C.pack (show exception)) 1

keepGoingError :: SomeException -> StoreError
keepGoingError exception = (originalError exception) { storeErrorStatus = 100 }
