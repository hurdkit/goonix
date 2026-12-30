{-# LANGUAGE CPP #-}
{-# LANGUAGE GHC2024 #-}
{-# LANGUAGE OverloadedStrings #-}
module Main (main) where

import Control.Concurrent (forkIO, throwTo, yield)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar)
import Control.Concurrent.STM (atomically)
import Control.Exception (AsyncException (ThreadKilled), SomeException, try)
import Control.Monad (unless)
import qualified Data.ByteString.Char8 as C
import Data.IORef (atomicModifyIORef', atomicWriteIORef, newIORef, readIORef)
import Foreign.C.String (withCString)
import GHC.Conc (BlockReason (BlockedOnException), ThreadStatus (..), threadStatus)
import Foreign.Marshal.Utils (copyBytes)
import qualified Data.Map.Strict as Map
import Goonix.Build.Users
import System.Directory (createDirectoryIfMissing, getTemporaryDirectory, removeDirectoryRecursive)
import System.Exit (die)
import System.Timeout (timeout)

check :: String -> Bool -> IO ()
check label condition = unless condition (die ("FAIL: " ++ label))

within :: String -> IO a -> IO a
within label action = timeout 2000000 action >>= maybe (die ("FAIL: timed out: " ++ label)) pure

releaseMaybe :: UserPool -> Maybe UserLease -> IO ()
releaseMaybe _ Nothing = pure ()
releaseMaybe pool (Just lease) = releaseLease pool lease

main :: IO ()
main = do
  let passwd = "root:x:0:0:root:/:/noshell\n# ignored\nbuilder-a:x:30001:39999:a:/:/noshell\nbuilder-b:x:30002:39999:b:/:/noshell\n"
      groups = "root:x:0:\n# ignored\nguixbuild:x:30000:builder-a,builder-b,builder-a\nkvm:x:31000:builder-a\n"
      users = parsePasswd passwd
  check "passwd numeric identities" (Map.lookup "builder-b" users == Just (30002, 39999))
  (groupGid, names) <- either die pure (parseGroup "guixbuild" groups)
  check "group GID and members" (groupGid == 30000 && names == ["builder-a", "builder-b", "builder-a"])
  selected <- either die pure (allocateUsers groupGid names users)
  check "group GID overrides primary group" (all ((== 30000) . buildUserGid) selected)
  check "duplicate build users allocated once" (length selected == 2)
  check "missing group rejected" (parseGroup "missing" groups == Left "build group not found: missing")
  check "root passwd entry rejected" (case allocateUsers 30000 ["root"] users of Left _ -> True; _ -> False)
  check "unknown build user rejected" (case allocateUsers 30000 ["absent"] users of Left _ -> True; _ -> False)

  tmp <- getTemporaryDirectory
  let state = tmp ++ "/goonix-build-users-test"
  createDirectoryIfMissing True state
  pool <- createUserPool (C.pack state) selected
  first <- acquireUser pool
  second <- acquireUser pool
  check "leased users count toward capacity" . (== 2) =<< atomically (userCapacity pool)
  check "distinct concurrent identities" (buildUserUid (userLease first) /= buildUserUid (userLease second))
  blocked <- try (acquireUser pool) :: IO (Either SomeException UserLease)
  check "exhausted pool reports an error" (case blocked of Left _ -> True; Right _ -> False)
  releaseLease pool first
  reused <- timeout 1000000 (acquireUser pool)
  check "release makes identity available" (maybe False ((== buildUserUid (userLease first)) . buildUserUid . userLease) reused)
  releaseLease pool second
  releaseMaybe pool reused

  held <- acquireUser pool
  other <- createUserPool (C.pack state) selected
  nextResult <- newEmptyMVar
  _ <- forkIO $ acquireUser other >>= putMVar nextResult
  next <- timeout 1000000 (takeMVar nextResult)
  check "second pool skips held UID" (maybe False ((/= buildUserUid (userLease held)) . buildUserUid . userLease) next)
  releaseMaybe other next
  releaseLease pool held

  -- As C++, the first free user of the group, not the one longest unused.
  one <- acquireUser pool
  two <- acquireUser pool
  releaseLease pool two
  releaseLease pool one
  again <- acquireUser pool
  check "the first free user of the group is taken" (buildUserUid (userLease again) == buildUserUid (userLease one))
  releaseLease pool again

  resumeCleanup <- newEmptyMVar
  putMVar resumeCleanup ()
  cleanupStarted <- newEmptyMVar
  cleanupFinished <- newEmptyMVar
  cleanupCalls <- newIORef (0 :: Int)
  let sweep _ = do
        count <- atomicModifyIORef' cleanupCalls (\n -> (n + 1, n))
        if count == 0 then pure () else do
          putMVar cleanupStarted ()
          takeMVar resumeCleanup
          putMVar cleanupFinished ()
  result <- try (withBuildUserUsing sweep pool (\_ -> error "builder failed")) :: IO (Either SomeException ())
  check "builder exception propagated" (case result of Left _ -> True; _ -> False)
  after <- timeout 1000000 (acquireUser pool)
  check "identity released after exception" (case after of Just _ -> True; Nothing -> False)
  releaseMaybe pool after

  -- The first sweep of the next build does nothing; its last one is cancelled.
  atomicWriteIORef cleanupCalls 0
  within "exception cleanup begins" (takeMVar cleanupStarted)
  within "exception cleanup ends" (takeMVar cleanupFinished)
  workerDone <- newEmptyMVar
  worker <- forkIO $ do
    result <- try (withBuildUserUsing sweep pool (\_ -> pure ())) :: IO (Either AsyncException ())
    putMVar workerDone result
  within "final cleanup begins" (takeMVar cleanupStarted)
  -- throwTo waits for delivery.  Hold the sweep until the exception is
  -- pending so that even a slow sender cannot miss the cleanup window.
  sender <- forkIO (throwTo worker ThreadKilled)
  let pending = threadStatus sender >>= \state -> case state of
        ThreadBlocked BlockedOnException -> pure ()
        ThreadFinished -> die "FAIL: cancellation interrupted cleanup"
        ThreadDied -> die "FAIL: cancellation sender died"
        _ -> yield >> pending
  within "cancellation pending" pending
  putMVar resumeCleanup ()
  outcome <- timeout 2000000 (takeMVar workerDone)
  check "cancellation is propagated after cleanup" (case outcome of Just (Left ThreadKilled) -> True; _ -> False)
  finished <- timeout 2000000 (takeMVar cleanupFinished)
  check "pending cancellation does not skip the final sweep" (case finished of Just () -> True; Nothing -> False)
  available <- timeout 1000000 (acquireUser pool)
  check "identity released after interrupted cleanup" (case available of Just _ -> True; Nothing -> False)
  releaseMaybe pool available

  -- A user externally locked by another pool is skipped, including reuse by
  -- the same Haskell thread; this is the nonblocking lease contract.
  lease <- acquireUser pool
  rival <- createUserPool (C.pack state) [userLease lease]
  excluded <- try (acquireUser rival) :: IO (Either SomeException UserLease)
  check "existing table entry excludes a rival pool" (case excluded of Left _ -> True; Right _ -> False)
  releaseLease pool lease
  removeDirectoryRecursive state

  -- A user whose processes cannot be ended is given to no other build.
  let retireState = tmp ++ "/goonix-build-users-retire-test"
  createDirectoryIfMissing True retireState
  retiring <- createUserPool (C.pack retireState) selected
  swept <- newIORef (0 :: Int)
  let failing _ = do
        count <- atomicModifyIORef' swept (\n -> (n + 1, n))
        unless (count == 0) (ioError (userError "processes remain"))
  retired <- newEmptyMVar
  outcome' <- try (withBuildUserUsing failing retiring (putMVar retired . buildUserUid)) :: IO (Either SomeException ())
  check "the failed sweep is reported" (case outcome' of Left _ -> True; Right _ -> False)
  gone <- takeMVar retired
  check "retirement reduces capacity" . (== 1) =<< atomically (userCapacity retiring)
  only <- acquireUser retiring
  check "the other identity is given out" (buildUserUid (userLease only) /= gone)
  none <- try (acquireUser retiring) :: IO (Either SomeException UserLease)
  check "the identity with processes left is not" (case none of Left _ -> True; Right _ -> False)
  releaseLease retiring only
  removeDirectoryRecursive retireState

  -- A process that takes long to end is waited for long, and it is said once
  -- which are waited for.
  waits <- newIORef []
  said <- newIORef []
  let ender answers seconds diag _ = do
        n <- atomicModifyIORef' waits (\seen -> (seen ++ [seconds], length seen))
        withCString "12, 13" $ \ids -> copyBytes diag ids 7
        pure (answers !! n)
      noted message = atomicModifyIORef' said (\seen -> (seen ++ [message], ()))
      waiting answers = do
        atomicWriteIORef waits []
        atomicWriteIORef said []
        failed <- waitedFor (ender answers) " of build user x" noted
        (,,) failed <$> readIORef waits <*> readIORef said
  let notice = "waiting for processes of build user x to end: 12, 13"
  atOnce <- waiting [0]
  check "nothing is said of processes that end at once" (atOnce == (Nothing, [10], []))
  later <- waiting [1, 0]
  check "a slow end is no failure" (later == (Nothing, [10, 110], [notice]))
  never <- waiting [1, 1]
  check "what stays is reported" (never == (Just "processes do not end: 12, 13", [10, 110], [notice]))

  -- killUser reports the failing step in the C++ form (util.cc killUser /
  -- statusToString), not a generic message.  uid 0 is refused deterministically
  -- before any fork, so this exercises the diagnostic path without root.
  let rootUser = BuildUser "root" 0 0 []
  killResult <- try (killUser rootUser) :: IO (Either SomeException ())
  case killResult of
    Left err -> do
      let msg = show err
      check "killUser names the uid in the C++ form" (contains msg "cannot kill processes for uid `0'")
#if defined(gnu_HOST_OS)
      check "killUser carries the failing step" (contains msg "not ending the processes of user 0")
#else
      check "killUser carries the failing step" (contains msg "refusing to kill processes for uid 0")
#endif
    Right () -> die "FAIL: killUser uid 0 unexpectedly succeeded"
  putStrLn "HS-6 build-user parsing, allocation, and cleanup: PASS"
  putStrLn "killUser diagnostic carries the failing step: PASS"

contains :: String -> String -> Bool
contains haystack needle = any (prefixOf needle) (tails haystack)
  where
    prefixOf [] _ = True
    prefixOf _ [] = False
    prefixOf (x:xs) (y:ys) = x == y && prefixOf xs ys

tails :: [a] -> [[a]]
tails [] = [[]]
tails xs@(_:rest) = xs : tails rest
