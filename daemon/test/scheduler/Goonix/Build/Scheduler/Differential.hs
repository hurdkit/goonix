{-# LANGUAGE GHC2024 #-}
{-# LANGUAGE OverloadedStrings #-}
-- Differential model for the pure scheduler. The model is the original
-- implementation, retained in this test directory as the semantic definition.
module Goonix.Build.Scheduler.Differential (differentialTests) where

import Control.Monad (forM_, unless)
import Data.ByteString (ByteString)
import qualified Data.ByteString.Char8 as C
import qualified Data.Map.Strict as Map
import qualified Goonix.Build.Scheduler as New
import qualified Goonix.Build.Scheduler.Model as Old

-- One operation in the common domain of both implementations. addJob returns
-- Either in both; a rejection must agree too. Event operations compare actions
-- and every job's status after each call.
data Operation = Add ByteString New.JobKind [ByteString] | Event New.Event
  deriving (Eq, Show)

data Case = Case
  { caseName :: String
  , caseSlots :: Int
  , caseDownloads :: Maybe Int
  , caseKeepGoing :: Bool
  , caseOperations :: [Operation]
  }

differentialTests :: IO ()
differentialTests = do
  failures <- collectFailures namedCases
  generatedFailures <- collectFailures generatedCases
  let allFailures = failures ++ generatedFailures
  forM_ allFailures putStrLn
  unless (null allFailures)
    (error ("scheduler differential failures: " ++ show (length allFailures)))
  putStrLn "scheduler differential: PASS"

collectFailures :: [Case] -> IO [String]
collectFailures cases = do
  results <- mapM evaluateCase cases
  pure [message | Just message <- results]

evaluateCase :: Case -> IO (Maybe String)
evaluateCase test = do
  let oldStart = Old.initialState (caseSlots test) (caseDownloads test) (caseKeepGoing test)
      newStart = New.initialState (caseSlots test) (caseDownloads test) (caseKeepGoing test)
  result <- runOperations test [] oldStart newStart (caseOperations test)
  pure (fmap (\message -> "scheduler differential failed: " ++ caseName test ++ "\n" ++ message) result)

namedCases :: [Case]
namedCases =
  [ Case "late already-failed dependency" 2 Nothing True
      [ Add "d" New.DownloadJob []
      , Add "a" New.BuildJob ["d"]
      , Add "b" New.BuildJob []
      , Event New.Tick
      , Event (New.FailedEvent "d")
      , Event (New.NeedsDependencies "b" ["d"])
      ]
  , Case "duplicate dependency on add" 1 Nothing True
      [ Add "x" New.DownloadJob []
      , Add "y" New.BuildJob ["x", "x"]
      , Event New.Tick
      , Event (New.Completed "x")
      , Event New.Tick
      ]
  , Case "duplicate dependency on discovery" 1 Nothing True
      [ Add "x" New.DownloadJob []
      , Add "y" New.BuildJob []
      , Event New.Tick
      , Event (New.NeedsDependencies "y" ["x", "x"])
      , Event (New.Completed "x")
      , Event New.Tick
      ]
  , Case "merge removes a ready dependent" 2 Nothing True
      [ Add "x" New.DownloadJob []
      , Add "y" New.BuildJob []
      , Add "y" New.BuildJob ["x"]
      , Event New.Tick
      ]
  ]

-- Fixed-seed, small-state generator. No packages beyond base/containers.
-- Each seed selects slots, separate download slots, keepGoing and a sequence
-- of adds, merges and events over three job kinds. Dependencies include new,
-- duplicate, terminal and unfinished names.
generatedCases :: [Case]
generatedCases = concatMap generate [0 .. 255]
  where
    generate seed =
      [ Case ("generated seed=" ++ show seed ++ " variant=" ++ show variant)
          (fromIntegral ((seed + variant) `mod` 3))
          (if variant == 0 then Nothing else Just (fromIntegral ((seed + variant) `mod` 2)))
          ((seed + variant) `mod` 2 == 0)
          (take 48 (operations (seed * 2 + variant)))
      | variant <- [0, 1, 2]]

operations :: Int -> [Operation]
operations seed = go seed 0
  where
    go random n = op : go (stepRandom random) (n + 1)
      where
        selector = random `mod` 13
        name = C.pack ("j" ++ show (random `mod` 5))
        dependency = C.pack ("j" ++ show ((random `div` 3) `mod` 6))
        other = C.pack ("j" ++ show ((random `div` 7) `mod` 5))
        kind = case random `mod` 3 of
          0 -> New.BuildJob
          1 -> New.DownloadJob
          _ -> New.GraphJob
        op = case selector of
          0 -> Event New.Tick
          1 -> Event (New.Completed name)
          2 -> Event (New.FailedEvent name)
          3 -> Event (New.NeedsDependencies name [dependency])
          4 -> Event (New.WaitForDependencies name [dependency])
          5 -> Add name kind [dependency, dependency]
          6 -> Add name kind []
          7 -> Add name kind [dependency]
          8 -> Event (New.NeedsDependencies name [dependency, other])
          9 -> Event (New.WaitForDependencies name [dependency, other])
          10 -> Add other kind [name]
          11 -> Event (New.Completed dependency)
          _ -> Event (New.FailedEvent dependency)

stepRandom :: Int -> Int
stepRandom n = (n * 1103515245 + 12345) `mod` 2147483647

runOperations :: Case -> [Operation] -> Old.State -> New.State -> [Operation] -> IO (Maybe String)
runOperations _ _ _ _ [] = pure Nothing
runOperations test history old new (operation:rest) = do
  case operation of
    Add name kind required -> do
      let oldResult = Old.addJob name (convertKind kind) required old
          newResult = New.addJob name kind required new
          history' = history ++ [operation]
      case (oldResult, newResult) of
        (Left oldError, Left newError) | oldError == newError ->
          runOperations test history' old new rest
        (Right oldNext, Right newNext)
          | oldView oldNext == newView newNext ->
              runOperations test history' oldNext newNext rest
        _ -> pure (Just (showCase test history'
          ++ "old=" ++ show (either Left (Right . oldView) oldResult)
          ++ "\nnew=" ++ show (either Left (Right . newView) newResult)))
    Event event -> do
      let (oldNext, oldActions) = Old.step (convertEvent event) old
          (newNext, newActions) = New.step event new
          oldValue = (map convertAction oldActions, oldView oldNext)
          newValue = (newActions, newView newNext)
          history' = history ++ [operation]
      if oldValue == newValue
        then runOperations test history' oldNext newNext rest
        else pure (Just (showCase test history'
          ++ "old=" ++ show oldValue ++ "\nnew=" ++ show newValue))

showCase :: Case -> [Operation] -> String
showCase test history = unlines
  ("sequence:" : map (("  " ++) . show) history)
  ++ "slots=" ++ show (caseSlots test) ++ " downloads="
  ++ show (caseDownloads test) ++ " keepGoing=" ++ show (caseKeepGoing test) ++ "\n"

oldView :: Old.State -> [(ByteString, New.Status)]
oldView state = [(name, convertStatus (Old.status job)) | (name, job) <- Map.toList (Old.jobs state)]

newView :: New.State -> [(ByteString, New.Status)]
newView state = [(name, New.status job) | (name, job) <- Map.toList (New.jobs state)]

convertKind :: New.JobKind -> Old.JobKind
convertKind kind = case kind of
  New.BuildJob -> Old.BuildJob
  New.DownloadJob -> Old.DownloadJob
  New.GraphJob -> Old.GraphJob

convertStatus :: Old.Status -> New.Status
convertStatus status = case status of
  Old.Waiting -> New.Waiting
  Old.Running -> New.Running
  Old.Succeeded -> New.Succeeded
  Old.Failed -> New.Failed
  Old.Blocked -> New.Blocked

convertEvent :: New.Event -> Old.Event
convertEvent event = case event of
  New.Tick -> Old.Tick
  New.Completed name -> Old.Completed name
  New.FailedEvent name -> Old.FailedEvent name
  New.NeedsDependencies name required -> Old.NeedsDependencies name required
  New.WaitForDependencies name required -> Old.WaitForDependencies name required
  New.RestartCompleted name -> Old.RestartCompleted name
  New.WaitAndRestart name required reopened -> Old.WaitAndRestart name required reopened

convertAction :: Old.Action -> New.Action
convertAction action = case action of
  Old.Start name -> New.Start name
  Old.Finish name -> New.Finish name
  Old.Fail name -> New.Fail name
  Old.ReportFailure name -> New.ReportFailure name
