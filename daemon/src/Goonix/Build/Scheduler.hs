{-# LANGUAGE GHC2024 #-}
{-# LANGUAGE StrictData #-}
{-# LANGUAGE OverloadedStrings #-}
module Goonix.Build.Scheduler
  ( JobId
  , JobKind (..)
  , Event (..)
  , Action (..)
  , State (..)
  , Job (..)
  , Status (..)
  , initialState
  , addJob
  , addDependencyJobs
  , addDependencyJobsWithKinds
  , step
  , grant
  ) where

import Data.ByteString (ByteString)
import qualified Data.Map.Strict as Map
import qualified Data.Set as Set
import Control.Monad (foldM)

-- Pure per-request scheduling. Nothing here is shared between client
-- connections. Download slots default to the build slots, as in C++; with
-- slots of their own, downloads take no build slot.
type JobId = ByteString

data JobKind = BuildJob | DownloadJob | GraphJob deriving (Enum, Eq, Ord, Show)
-- | A 'Queued' job would start a builder or a substituter and waits for one of
-- the daemon's slots: it takes none of its request's meanwhile.
data Status = Waiting | Running | Queued | Succeeded | Failed | Blocked
  deriving (Eq, Ord, Show)

data Job = Job
  { dependencies :: ![JobId]
  , status :: !Status
  , kind :: !JobKind
  } deriving (Eq, Show)

-- JOBS is the source of truth for status and dependencies. The other maps and
-- sets are indexes maintained at each transition. In particular, completing a
-- source touches only its reverse dependents; it does not visit every job in
-- the request. A job's original insertion order is retained when it waits and
-- resumes, matching the old JOB-ORDER scan.
data State = State
  { jobs :: !(Map.Map JobId Job)
  , slots :: !Int
  , downloadSlots :: !(Maybe Int)
  , keepGoing :: !Bool
  , nextOrder :: !Int
  , jobOrders :: !(Map.Map JobId Int)
  , waitingJobs :: !(Set.Set (Int, JobId))
  , readyJobs :: !(Map.Map JobKind (Set.Set (Int, JobId)))
  , pendingDependencies :: !(Map.Map JobId Int)
  , reverseDependencies :: !(Map.Map JobId (Set.Set JobId))
  , runningJobs :: !(Map.Map JobKind Int)
  , unfinishedJobs :: !Int
  , failedJobs :: !(Set.Set JobId)
  , failureSources :: !(Set.Set JobId)
  , failureCandidates :: !(Set.Set JobId)
  -- Number of job visits and dependency comparisons in the pure scheduler.
  -- The production runtime discards this; the pure regression reads it.
  , work :: !Integer
  } deriving (Eq, Show)

data Event = Tick | Completed JobId | RestartCompleted JobId | FailedEvent JobId | NeedsDependencies JobId [JobId] | WaitForDependencies JobId [JobId] | WaitAndRestart JobId [JobId] [JobId] | AwaitSlot JobId
  deriving (Eq, Show)

data Action = Start JobId | Finish JobId | Fail JobId | ReportFailure JobId
  deriving (Eq, Show)

initialState :: Int -> Maybe Int -> Bool -> State
initialState buildLimit downloadLimit keep = State
  { jobs = Map.empty, slots = max 0 buildLimit
  , downloadSlots = max 0 <$> downloadLimit, keepGoing = keep
  , nextOrder = 0, jobOrders = Map.empty
  , waitingJobs = Set.empty, readyJobs = Map.empty
  , pendingDependencies = Map.empty, reverseDependencies = Map.empty
  , runningJobs = Map.empty, unfinishedJobs = 0
  , failedJobs = Set.empty, failureSources = Set.empty
  , failureCandidates = Set.empty, work = 0
  }

addJob :: JobId -> JobKind -> [JobId] -> State -> Either String State
addJob name jobKind required state
  | Map.member name (jobs state) = Right (mergeExisting name required state)
  | name `elem` required = Left "self-dependent derivation job"
  | any (`Map.notMember` jobs state) required = Left "unknown dependency"
  | otherwise = Right $ note (1 + 2 * length uniqueRequired) $ indexWaiting name
      state
      { jobs = Map.insert name (Job uniqueRequired Waiting jobKind) (jobs state)
      , nextOrder = nextOrder state + 1
      , jobOrders = Map.insert name (nextOrder state) (jobOrders state)
      , pendingDependencies = Map.insert name (pendingCount state jobKind uniqueRequired)
          (pendingDependencies state)
      , reverseDependencies = addReverseEdges name uniqueRequired (reverseDependencies state)
      , failureCandidates = if any (`Set.member` failedJobs state) uniqueRequired
          then Set.insert name (failureCandidates state) else failureCandidates state
      , unfinishedJobs = unfinishedJobs state + 1
      }
  where
    uniqueRequired = unique required

mergeExisting :: JobId -> [JobId] -> State -> State
mergeExisting name extra state = case Map.lookup name (jobs state) of
  Just job | status job == Waiting ->
    let fresh = filter (`notElem` dependencies job) extra
        allRequired = dependencies job ++ fresh
        next = state
          { jobs = Map.insert name job { dependencies = allRequired } (jobs state)
          , pendingDependencies = Map.insert name (pendingCount state (kind job) allRequired)
              (pendingDependencies state)
          , reverseDependencies = addReverseEdges name fresh (reverseDependencies state)
          , failureCandidates = if any (`Set.member` failedJobs state) allRequired
              then Set.insert name (failureCandidates state) else failureCandidates state
          }
    in note (1 + length extra + length fresh) next
  _ -> state

addDependencyJobs :: [JobId] -> State -> Either String State
addDependencyJobs = addDependencyJobsWithKinds . map (, BuildJob)

addDependencyJobsWithKinds :: [(JobId, JobKind)] -> State -> Either String State
addDependencyJobsWithKinds names state = foldM add state names
  where add current (name, jobKind) = addJob name jobKind [] current

step :: Event -> State -> (State, [Action])
step event state = case event of
  WaitForDependencies name required -> (waitFor name required state, [])
  _ -> schedule $ case event of
    Completed name -> settle name Succeeded state
    RestartCompleted name -> restartWanted name (settle name Succeeded state)
    FailedEvent name -> settle name Failed state
    NeedsDependencies name required -> waitFor name required state
    WaitAndRestart name required reopened ->
      foldl (\current dependency -> restartWanted dependency current)
        (waitFor name required state) reopened
    AwaitSlot name -> await name state
    Tick -> state

await :: JobId -> State -> State
await name state = case Map.lookup name (jobs state) of
  Just job | status job == Running -> note 1 state
    { jobs = Map.insert name job { status = Queued } (jobs state)
    , runningJobs = adjustCount (kind job) (-1) (runningJobs state)
    }
  _ -> state

-- | Run a 'Queued' job again, if its request has room for it now.
grant :: JobId -> State -> Maybe State
grant name state = case Map.lookup name (jobs state) of
  Just job | status job == Queued, fitsKind state (kind job) -> Just $ note 1 state
    { jobs = Map.insert name job { status = Running } (jobs state)
    , runningJobs = adjustCount (kind job) 1 (runningJobs state)
    }
  _ -> Nothing

fitsKind :: State -> JobKind -> Bool
fitsKind state jobKind = case jobKind of
  GraphJob -> True
  DownloadJob | separateDownloads state ->
    runningCount state DownloadJob < maybe 0 id (downloadSlots state)
  BuildJob | separateDownloads state ->
    runningCount state BuildJob < slots state
  _ -> runningCount state BuildJob + runningCount state DownloadJob < slots state

settle :: JobId -> Status -> State -> State
settle name result state = case Map.lookup name (jobs state) of
  Just job | status job == Running ->
    let settled = note 1 state
          { jobs = Map.insert name job { status = result } (jobs state)
          , runningJobs = adjustCount (kind job) (-1) (runningJobs state)
          , unfinishedJobs = unfinishedJobs state - 1
          , failedJobs = if result == Failed then Set.insert name (failedJobs state) else failedJobs state
          , failureSources = if result == Failed
              then Set.insert name (failureSources state) else failureSources state
          }
        affected = Set.toList (Map.findWithDefault Set.empty name (reverseDependencies state))
    in if result == Succeeded then foldl dependencySucceeded settled affected else settled
  _ -> state

-- One reverse edge represents one unfinished dependency relation. A source
-- completion therefore decrements each waiting dependent exactly once.
dependencySucceeded :: State -> JobId -> State
dependencySucceeded state name = case Map.lookup name (jobs state) of
  Just job | status job == Waiting ->
    let remaining = max 0 (Map.findWithDefault 0 name (pendingDependencies state) - 1)
        next = note 1 state { pendingDependencies = Map.insert name remaining (pendingDependencies state) }
    in if remaining == 0 then markReady name next else next
  _ -> state

-- Reopening a source invalidates its earlier completion notification. Restore
-- that edge for every waiting dependant, including one with other inputs.
restartWanted :: JobId -> State -> State
restartWanted name state = case Map.lookup name (jobs state) of
  Just job | status job == Succeeded ->
    let waiting = indexWaiting name state
          { jobs = Map.insert name job { status = Waiting } (jobs state)
          , unfinishedJobs = unfinishedJobs state + 1 }
    in foldl suspendDependent waiting
         (Set.toList (Map.findWithDefault Set.empty name (reverseDependencies state)))
  _ -> state
  where
    suspendDependent current dependent = case Map.lookup dependent (jobs current) of
      Just job | status job == Waiting -> current
        { pendingDependencies = Map.insertWith (+) dependent 1 (pendingDependencies current)
        , readyJobs = deleteReady (kind job) (orderOf current dependent, dependent) (readyJobs current) }
      _ -> current

waitFor :: JobId -> [JobId] -> State -> State
waitFor name required state = case Map.lookup name (jobs state) of
  Just job | status job == Running ->
    let old = Set.fromList (dependencies job)
        fresh = unique (filter (`Set.notMember` old) required)
        allRequired = dependencies job ++ fresh
        waiting = note (1 + length (dependencies job) + length required + length fresh) state
          { jobs = Map.insert name job { status = Waiting, dependencies = allRequired } (jobs state)
          , runningJobs = adjustCount (kind job) (-1) (runningJobs state)
          , pendingDependencies = Map.insert name (pendingCount state (kind job) allRequired)
              (pendingDependencies state)
          , reverseDependencies = addReverseEdges name fresh (reverseDependencies state)
          , readyJobs = deleteReady (kind job) (orderOf state name, name) (readyJobs state)
          , failureCandidates = if any (`Set.member` failedJobs state) allRequired
              then Set.insert name (failureCandidates state) else failureCandidates state
          }
    in indexWaiting name waiting
  _ -> state

-- Start only the first ready job of each kind that can fit. If that job does
-- not fit, no later job of the same kind can fit either. At most three kind
-- heads are compared per start, instead of rescanning every ready job.
schedule :: State -> (State, [Action])
schedule state =
  let normalized = foldl normalizeKind state [BuildJob, DownloadJob, GraphJob]
      (started, chosen, choiceCost) = choose normalized [] 0
      (blocked, failed, failureCost) = propagateFailures started
      final = blocked
        { work = work blocked + toInteger choiceCost + failureCost }
  in (final, map Start chosen ++ map Fail failed)
  where
    choose current selected cost =
      let normalized = foldl normalizeKind current [BuildJob, DownloadJob, GraphJob]
          candidates = [key | jobKind <- [BuildJob, DownloadJob, GraphJob],
            fitsKind normalized jobKind,
            Just (key, _) <- [Set.minView (readySet normalized jobKind)]]
      in case candidates of
        [] -> (normalized, reverse selected, cost)
        _ -> let key@(_, name) = minimum candidates
             in choose (start normalized key) (name:selected) (cost + length candidates)

    normalizeKind current jobKind =
      case Set.minView (readySet current jobKind) of
        Nothing -> current
        Just (key@(_, name), _) -> case Map.lookup name (jobs current) of
          Just job | status job == Waiting
            && Map.findWithDefault 0 name (pendingDependencies current) == 0 ->
              current
          _ -> normalizeKind (note 1 current)
            { readyJobs = deleteReady jobKind key (readyJobs current) } jobKind

    start current key@(_, name) = case Map.lookup name (jobs current) of
      Just job | status job == Waiting -> current
        { jobs = Map.insert name job { status = Running } (jobs current)
        , waitingJobs = Set.delete key (waitingJobs current)
        , readyJobs = deleteReady (kind job) key (readyJobs current)
        , runningJobs = adjustCount (kind job) 1 (runningJobs current)
        }
      _ -> current

-- As in the old all-jobs scan, starts are selected before one failure pass.
-- Only dependents of newly failed sources, plus jobs that just acquired an
-- already-failed dependency, are candidates. A later event handles the next
-- failure layer. Fail actions retain the old map-key order.
propagateFailures :: State -> (State, [JobId], Integer)
propagateFailures state =
  let direct = Set.fromList
        [ name
        | source <- Set.toList (failureSources state)
        , name <- Set.toList (Map.findWithDefault Set.empty source
            (reverseDependencies state))
        ]
      candidates = Set.union (failureCandidates state) direct
      edgeCost = sum
        [ Set.size (Map.findWithDefault Set.empty source
            (reverseDependencies state))
        | source <- Set.toList (failureSources state)
        ]
      scanCost (current, cost) name = case Map.lookup name (jobs current) of
        Just job | status job == Waiting ->
          (current, cost + length (dependencies job))
        _ -> (current, cost)
      (_, dependencyCost) = foldl scanCost (state, 0) (Set.toList candidates)
      cost = toInteger (Set.size candidates + Set.size (failureSources state)
        + edgeCost + dependencyCost)
      block (current, blocked) name = case Map.lookup name (jobs current) of
        Just job | status job == Waiting
          && any (`Set.member` failedJobs current) (dependencies job) ->
            let key = (orderOf current name, name)
                next = current
                  { jobs = Map.insert name job { status = Blocked } (jobs current)
                  , waitingJobs = Set.delete key (waitingJobs current)
                  , readyJobs = deleteReady (kind job) key (readyJobs current)
                  , unfinishedJobs = unfinishedJobs current - 1
                  , failedJobs = Set.insert name (failedJobs current)
                  }
            in (next, name : blocked)
        _ -> (current, blocked)
      (next, blocked) = foldl block (state, []) (Set.toList candidates)
      nextSources = Set.fromList blocked
  in (next
      { failureSources = nextSources
      , failureCandidates = Set.empty
      }, reverse blocked, cost)

indexWaiting :: JobId -> State -> State
indexWaiting name state =
  let key = (orderOf state name, name)
      pending = Map.findWithDefault 0 name (pendingDependencies state)
      next = state { waitingJobs = Set.insert key (waitingJobs state) }
  in if pending == 0 then markReady name next else next

markReady :: JobId -> State -> State
markReady name state = case Map.lookup name (jobs state) of
  Just job | status job == Waiting ->
    let key = (orderOf state name, name)
    in state { readyJobs = insertReady (kind job) key (readyJobs state) }
  _ -> state

pendingCount :: State -> JobKind -> [JobId] -> Int
pendingCount state kind required =
  let unfinished = Set.fromList
        [name | name <- required, not (succeeded state name)]
  in if kind == GraphJob then 0 else Set.size unfinished

unique :: Ord a => [a] -> [a]
unique = go Set.empty
  where
    go _ [] = []
    go seen (x:rest)
      | Set.member x seen = go seen rest
      | otherwise = x : go (Set.insert x seen) rest

succeeded :: State -> JobId -> Bool
succeeded state name = maybe False ((== Succeeded) . status) (Map.lookup name (jobs state))

addReverseEdges :: JobId -> [JobId] -> Map.Map JobId (Set.Set JobId) -> Map.Map JobId (Set.Set JobId)
addReverseEdges name required edges = foldl (\result dependency ->
  Map.insertWith Set.union dependency (Set.singleton name) result) edges required

orderOf :: State -> JobId -> Int
orderOf state name = jobOrders state Map.! name

readySet :: State -> JobKind -> Set.Set (Int, JobId)
readySet state jobKind = Map.findWithDefault Set.empty jobKind (readyJobs state)

insertReady :: JobKind -> (Int, JobId) -> Map.Map JobKind (Set.Set (Int, JobId)) -> Map.Map JobKind (Set.Set (Int, JobId))
insertReady jobKind key = Map.insertWith Set.union jobKind (Set.singleton key)

deleteReady :: JobKind -> (Int, JobId) -> Map.Map JobKind (Set.Set (Int, JobId)) -> Map.Map JobKind (Set.Set (Int, JobId))
deleteReady jobKind key = Map.adjust (Set.delete key) jobKind

adjustCount :: JobKind -> Int -> Map.Map JobKind Int -> Map.Map JobKind Int
adjustCount jobKind delta = Map.insertWith (+) jobKind delta

runningCount :: State -> JobKind -> Int
runningCount state jobKind = Map.findWithDefault 0 jobKind (runningJobs state)

separateDownloads :: State -> Bool
separateDownloads state = downloadSlots state /= Nothing

note :: Int -> State -> State
note amount state = state { work = work state + toInteger amount }
