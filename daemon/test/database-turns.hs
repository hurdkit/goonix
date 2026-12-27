{-# LANGUAGE GHC2024 #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}

-- A database whose VFS locks exclusively (no shared memory, no WAL): one turn
-- for the whole process, in order of arrival.  Arguments: a directory to work
-- in and the VFS ("unix-dotfile" on Linux, "-" for the default VFS on the Hurd).
module Main (main) where

import Control.Concurrent (forkIO, killThread, threadDelay)
import Control.Exception (SomeException, bracket, catch, displayException, throwIO, try)
import Control.Monad (forM, forM_, unless, when)
import Data.IORef (IORef, modifyIORef', newIORef, readIORef, writeIORef)
import Data.List (isInfixOf)
import Data.Word (Word64)
import GHC.Clock (getMonotonicTimeNSec)
import Goonix.Store.Database
import System.Directory (createDirectoryIfMissing, listDirectory)
import System.Environment (getArgs)
import System.Exit (exitFailure)
import System.FilePath ((</>))
import System.IO (BufferMode (LineBuffering), hFlush, hSetBuffering, stdout)
import System.Timeout (timeout)

seconds :: Word64 -> Double
seconds ns = fromIntegral ns / 1e9

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  [directory, name] <- getArgs
  createDirectoryIfMissing True directory
  let vfs = if name == "-" then Nothing else Just name
      path = directory </> "db"
  failed <- newIORef (0 :: Int)
  let check label ok = do
        putStrLn ((if ok then "PASS: " else "FAIL: ") ++ label)
        hFlush stdout
        unless ok (modifyIORef' failed (+ 1))
      saying why = maybe False (either (isInfixOf why . displayException) (const False))

  bracket (openReadWriteIn vfs path) closeDatabase $ \initDb -> do
    execute initDb "create table t (v integer);" []
    execute initDb "insert into t values (1);" []

  handles <- forM [1 .. 6 :: Int] $ \_ -> do
    db <- openReadWriteIn vfs path
    execute db "pragma synchronous = off;" []
    execute db "pragma busy_timeout = 50;" []
    pure db
  let fifth = handles !! 5
      writers = take 4 handles
      w1 = handles !! 0
      w2 = handles !! 1
      w3 = handles !! 2
      w4 = handles !! 3

  -- 1. Four threads run transactions without a pause for three seconds on
  -- four connections; a fifth asks something small two hundred times.  Count
  -- how many writer transactions finish while a question of the fifth waits
  -- (machine-independent): with a turn in order of arrival that is at most one
  -- per writer and the one under way, well under the limit 8; without a turn
  -- writers keep overtaking the fifth and finish many more.
  stop <- newIORef False
  completed <- newIORef (0 :: Int)
  writerIds <- forM writers $ \db -> forkIO $ do
    tStart <- getMonotonicTimeNSec
    let loop = do
          now <- getMonotonicTimeNSec
          when (now - tStart < 3500000000) $ do
            _ <- try (retryBusy $ withTransaction db $ do
                        execute db "insert into t values (2);" []
                        forM_ [1 .. 120 :: Int] $ \_ -> do
                          execute db "update t set v = v + 1 where rowid = (select max(rowid) from t);" []
                          _ <- queryValues db "select v from t order by rowid desc limit 15;" []
                          pure ()) :: IO (Either SomeException ())
            modifyIORef' completed (+ 1)
            loop
    loop
  threadDelay 50000
  waits <- newIORef ([] :: [Double])
  writerCounts <- newIORef ([] :: [Int])
  askFailed <- newIORef (False :: Bool)
  forM_ [1 .. 200 :: Int] $ \_ -> do
    c0 <- readIORef completed
    t0 <- getMonotonicTimeNSec
    r <- try (retryBusy (withTransaction fifth $ do
      execute fifth "insert into t values (3);" []
      _ <- queryValues fifth "select count(*) from t;" []
      pure ())) :: IO (Either SomeException ())
    t1 <- getMonotonicTimeNSec
    c1 <- readIORef completed
    case r of
      Left e -> do
        writeIORef askFailed True
        putStrLn ("fifth ask failed: " ++ displayException e)
      Right _ -> do
        modifyIORef' waits (++ [seconds (t1 - t0)])
        modifyIORef' writerCounts (++ [c1 - c0])
    threadDelay 10000
  threadDelay 3100000
  writeIORef stop True
  threadDelay 100000
  mapM_ killThread writerIds
  ws <- readIORef waits
  wc <- readIORef writerCounts
  af <- readIORef askFailed
  let worst = if null ws then 0 else maximum ws
      med = if null ws then 0 else let s = sort ws in s !! (length s `div` 2)
      mostWriters = if null wc then 999999 else maximum wc
  putStrLn ("INFO: fifth 200 asks: count=" ++ show (length ws) ++
            " longest_s=" ++ show worst ++ " median_s=" ++ show med ++
            " max_writer_transactions_finished_while_one_waited=" ++ show mostWriters)
  hFlush stdout
  check "four writers running transactions for 3 s do not starve a fifth (200 asks all answered)"
    (not af && length ws == 200)
  check "writer transactions finished while one question waited: more than 8 is a failure" (mostWriters <= 8)

  -- 2. A thread killed holding the turn (never given its gate, so it is
  -- genuinely killed while still inside the critical section) leaves the turn
  -- to the next thread; a thread killed while waiting does too.
  let holderDb = w1
      waiterDb = w2
      nextDb = w3
  gate <- newIORef (False :: Bool)
  holding <- newIORef (False :: Bool)
  hId <- forkIO $ withTransaction holderDb (writeIORef holding True >> blockUntil gate)
  spinUntil (readIORef holding)
  wId <- forkIO $ do
    _ <- try (withTransaction waiterDb (pure ())) :: IO (Either SomeException ())
    pure ()
  nDone <- newIORef (False :: Bool)
  _ <- forkIO $ do
    withTransaction nextDb (pure ())
    writeIORef nDone True
  threadDelay 150000
  killThread wId
  killThread hId
  nFinished <- timeout 10000000 (waitTrue nDone)
  check "a thread killed holding the turn (never given its gate) lets the next thread in" (nFinished == Just True)
  writeIORef gate True

  -- 3. Closing handles while another thread holds the turn and our client
  -- has gone (withWaiter Waiter { waiterGone = True }): takes no turn, never
  -- throws, and loses no file descriptor (checked on Linux via /proc/self/fd).
  -- The 50 handles are opened first (opening takes the turn for its own setup
  -- pragmas), then closed under the gone client while the turn is held.
  fdStart <- fdCount
  opened50 <- forM [1 .. 50 :: Int] $ \_ -> openReadWriteIn vfs path
  fdsWithOpen <- fdCount
  heldGate <- newIORef (False :: Bool)
  heldNow <- newIORef (False :: Bool)
  _ <- forkIO $ withTransaction w4 (writeIORef heldNow True >> blockUntil heldGate)
  spinUntil (readIORef heldNow)
  let goneWaiter = Waiter (pure True) (\_ -> pure ()) False
  closeResults <- withWaiter goneWaiter $
    forM opened50 $ \h -> timeout 2000000 (try (closeDatabase h) :: IO (Either SomeException ()))
  fdEnd <- fdCount
  let allClosed = all (\r -> case r of Just (Right _) -> True; _ -> False) closeResults
  putStrLn ("INFO: closeDatabase under held turn and gone client: fds_start=" ++ show fdStart ++
            " fds_with_open=" ++ show fdsWithOpen ++ " fds_end=" ++ show fdEnd)
  check "50 handles closed under held turn with a gone client each return at once without throwing" allClosed
  if fdStart >= 0
    then check "after closing the 50 handles the number of open descriptors is what it was before opening them"
      (fdEnd == fdStart && fdsWithOpen >= fdStart)
    else pure ()
  writeIORef heldGate True

  -- 4. A waiting thread whose client has gone ends its wait.
  gone <- newIORef (False :: Bool)
  let waiter = Waiter (readIORef gone) (\_ -> pure ()) False
  setDatabaseWaitTimes 200000000 5000000000
  held <- newIORef (False :: Bool)
  releaseGate <- newIORef (False :: Bool)
  _ <- forkIO $ withTransaction w1 (writeIORef held True >> blockUntil releaseGate)
  spinUntil (readIORef held)
  res <- timeout 4000000 $ do
    _ <- forkIO (threadDelay 300000 >> writeIORef gone True)
    withWaiter waiter (try (retryBusy (withTransaction w2 (pure ()))) :: IO (Either SomeException ()))
  check "a thread waiting for its turn ends when its client has gone" (saying "client has gone" res)
  writeIORef releaseGate True
  _ <- timeout 2000000 (withTransaction w3 (pure ()))

  -- 5. Stop of the daemon ends turn waits LAST (endDatabaseWaits is global).
  endDatabaseWaits
  setDatabaseWaitTimes 100000000 500000000
  held2 <- newIORef (False :: Bool)
  gate2 <- newIORef (False :: Bool)
  _ <- forkIO $ withTransaction w1 (writeIORef held2 True >> blockUntil gate2)
  spinUntil (readIORef held2)
  began <- getMonotonicTimeNSec
  stopped <- timeout 4000000 (try (retryBusy (withTransaction w2 (pure ()))) :: IO (Either SomeException ()))
  now <- getMonotonicTimeNSec
  check "a stop of the daemon ends a turn wait after the grace time"
    (saying "daemon is stopping" stopped && seconds (now - began) >= 0.4)
  writeIORef gate2 True
  _ <- timeout 2000000 (withTransaction w3 (pure ()))

  held3 <- newIORef (False :: Bool)
  gate3 <- newIORef (False :: Bool)
  _ <- forkIO $ withTransaction w1 (writeIORef held3 True >> blockUntil gate3)
  spinUntil (readIORef held3)
  began' <- getMonotonicTimeNSec
  atOnce <- timeout 4000000 (withWaiter (Waiter (pure False) (\_ -> pure ()) True) (try (retryBusy (withTransaction w2 (pure ()))) :: IO (Either SomeException ())))
  now' <- getMonotonicTimeNSec
  check "one of a client not yet let in ends at once on a stop"
    (saying "daemon is stopping" atOnce && seconds (now' - began') < 1)
  writeIORef gate3 True
  _ <- timeout 2000000 (withTransaction w3 (pure ()))

  forM_ handles closeDatabase
  count <- readIORef failed
  unless (count == 0) exitFailure



catchMsg :: IO a -> (String -> IO a) -> IO a
catchMsg act handler = catch act (\(e :: SomeException) -> handler (displayException e))

fdCount :: IO Int
fdCount = do
  (r :: Either SomeException [FilePath]) <- try (listDirectory "/proc/self/fd")
  pure (either (const (-1)) length r)

blockUntil :: IORef Bool -> IO ()
blockUntil flag = do
  go <- readIORef flag
  unless go (threadDelay 20000 >> blockUntil flag)

spinUntil :: IO Bool -> IO ()
spinUntil act = do
  ok <- act
  unless ok (threadDelay 10000 >> spinUntil act)

waitTrue :: IORef Bool -> IO Bool
waitTrue ref = do
  ok <- readIORef ref
  if ok then pure True else threadDelay 10000 >> waitTrue ref

sort :: [Double] -> [Double]
sort [] = []
sort (x:xs) = sort [y | y <- xs, y <= x] ++ [x] ++ sort [y | y <- xs, y > x]
