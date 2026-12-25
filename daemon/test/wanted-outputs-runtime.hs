{-# LANGUAGE GHC2024 #-}
{-# LANGUAGE OverloadedStrings #-}
module Main (main) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar, readMVar)
import Control.Exception (try)
import Control.Monad (unless)
import Data.IORef
import qualified Data.Map.Strict as Map
import qualified Data.Set as Set
import Goonix.Build.Runtime
import Goonix.Build.Scheduler (JobKind (..))
import Goonix.Store.ReadOnly (StoreError (..))
import System.Timeout (timeout)

assert label condition = unless condition (error label)

main = do
  completed
  putStrLn "completed: PASS"
  widenedFailure
  putStrLn "widened failure: PASS"
  held
  putStrLn "wanted output widening runtime properties: PASS"

completed = do
  calls <- newIORef []
  phases <- newIORef Map.empty
  let discover name wanted kind = pure JobSpec
        { jobId = name, jobWanted = wanted, jobKind = kind
        , jobRun = \wanted _ _ -> do
            modifyIORef' calls (++ [(name, wanted)])
            n <- atomicModifyIORef' phases
              (\p -> (Map.insertWith (+) name 1 p, Map.findWithDefault 0 name p))
            case (name, n) of
              ("a.drv", 0) -> pure (Need [("x.drv", Set.singleton "out", BuildJob)])
              ("b.drv", 0) -> pure (Need [("a.drv", Set.empty, BuildJob)])
              ("b.drv", 1) -> pure (Need [("x.drv", Set.singleton "bin", BuildJob)])
              _ -> pure Done
        }
  a <- discover "a.drv" Set.empty BuildJob
  b <- discover "b.drv" Set.empty BuildJob
  result <- timeout 3000000 (runScheduledShared Nothing 1 Nothing True discover [a, b] (threadDelay 3000000))
  assert "completed input widening completes" (result == Just ())
  actual <- filter ((== "x.drv") . fst) <$> readIORef calls
  assert "completed input reruns for out and bin"
    (actual == [("x.drv", Set.singleton "out"), ("x.drv", Set.fromList ["out", "bin"])])

held = do
  calls <- newIORef []
  phases <- newIORef Map.empty
  started <- newEmptyMVar
  requested <- newEmptyMVar
  firstDone <- newEmptyMVar
  let discover name wanted kind = pure JobSpec
        { jobId = name, jobWanted = wanted, jobKind = kind
        , jobRun = \wanted _ _ -> do
            modifyIORef' calls (++ [(name, wanted)])
            n <- atomicModifyIORef' phases
              (\p -> (Map.insertWith (+) name 1 p, Map.findWithDefault 0 name p))
            case (name, n) of
              ("x.drv", 0) -> putMVar started () >> takeMVar requested >> putMVar firstDone () >> pure Done
              ("x.drv", _) -> readMVar firstDone >> pure Done
              ("a.drv", 0) -> pure (Need [("x.drv", Set.singleton "out", BuildJob)])
              ("b.drv", 0) -> do
                takeMVar started
                putMVar requested ()
                pure (Need [("x.drv", Set.singleton "bin", BuildJob)])
              _ -> pure Done
        }
  a <- discover "a.drv" Set.empty BuildJob
  b <- discover "b.drv" Set.empty BuildJob
  result <- timeout 3000000
    (runScheduledShared Nothing 2 Nothing True discover [a, b] (threadDelay 3000000))
  assert "held input widening completes" (result == Just ())
  actual <- filter ((== "x.drv") . fst) <$> readIORef calls
  assert "held input reruns for out and bin"
    (actual == [("x.drv", Set.singleton "out"), ("x.drv", Set.fromList ["out", "bin"])])

widenedFailure = do
  started <- newEmptyMVar
  requested <- newEmptyMVar
  calls <- newIORef []
  let discover name wanted kind = pure JobSpec
        { jobId = name, jobWanted = wanted, jobKind = kind
        , jobRun = \wanted _ _ -> do
            modifyIORef' calls (++ [(name, wanted)])
            case name of
              "x.drv" -> putMVar started () >> takeMVar requested >> error "widened builder failed"
              "a.drv" -> pure (Need [("x.drv", Set.singleton "out", BuildJob)])
              "b.drv" -> takeMVar started >> putMVar requested () >>
                pure (Need [("x.drv", Set.singleton "bin", BuildJob)])
              _ -> pure Done
        }
  a <- discover "a.drv" Set.empty BuildJob
  b <- discover "b.drv" Set.empty BuildJob
  result <- timeout 3000000 $ try
    (runScheduledShared Nothing 2 Nothing True discover [a, b] (threadDelay 3000000))
  case result of
    Just (Left exception) -> assert "widened failure reports a failed dependant"
      (storeErrorMessage (exception :: StoreError) == "build of `a.drv' failed because an input failed")
    _ -> error "widened failure left its waiters unresolved"
  actual <- readIORef calls
  assert "widened failure ran each dependant once"
    (length [() | ("a.drv", _) <- actual] == 1 && length [() | ("b.drv", _) <- actual] == 1)
