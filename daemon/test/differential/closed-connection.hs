{-# LANGUAGE GHC2024 #-}
{-# LANGUAGE OverloadedStrings #-}

-- Regression: threads other than the one which closes the connection of a client
-- hold it too: the copy of a build's log, a watcher.  Once it is closed, the
-- number of its descriptor can name something else, and what they do with the
-- connection afterwards must not reach that.  Closing must not wait for a client
-- which does not read, nor leave a waiting thread behind.
module Main (main) where

import Control.Concurrent
import Control.Exception
import Control.Monad
import qualified Data.ByteString as B
import Data.IORef
import Foreign.C.Error (Errno (..), eAGAIN, ePIPE)
import Foreign.C.Types (CInt (..))
import Foreign.Marshal.Array (allocaArray, peekArray)
import Foreign.Ptr (Ptr)
import GHC.IO.Exception (IOException (..))
import Goonix.Store.Socket
import System.Exit (die)
import System.IO
import System.IO.Error (isEOFError)
import System.Posix.IO (closeFd, dupTo, setFdOption, FdOption (NonBlockingRead))
import System.Posix.IO.ByteString (fdRead, fdWrite)
import System.Posix.Types (Fd (..))
import System.Timeout (timeout)

foreign import ccall unsafe "socketpair" c_socketpair :: CInt -> CInt -> CInt -> Ptr CInt -> IO CInt

pair :: IO (Fd, Fd)
pair = allocaArray 2 $ \fds -> do
  result <- c_socketpair 1 1 0 fds          -- AF_UNIX, SOCK_STREAM
  unless (result == 0) (die "socketpair failed")
  [left, right] <- peekArray 2 fds
  pure (Fd left, Fd right)

-- | A socket pair whose first end has the number FD, and the other end.
socketAt :: Fd -> IO (Fd, Fd)
socketAt number = do
  (a, b) <- pair
  if a == number then pure (a, b)
  else if b == number then pure (b, a)
  else do
    _ <- dupTo a number
    closeFd a
    pure (number, b)

-- | Whether what is written to the first end still arrives at the other.
alive :: (Fd, Fd) -> IO Bool
alive (near, far) = try (fdWrite near "alive") >>= \case
  Left (_ :: IOException) -> pure False
  Right _ -> (== "alive") <$> queued far

-- | Run ACTION in a thread of its own.
started :: IO a -> IO (MVar (Either SomeException a))
started action = do
  done <- newEmptyMVar
  _ <- forkIO (try action >>= putMVar done)
  pure done

-- | What it ended with; 'Nothing' if it still runs after five seconds.
ended :: MVar a -> IO (Maybe a)
ended = timeout 5000000 . readMVar

failed :: Either SomeException a -> Bool
failed = either (const True) (const False)

brokenPipe :: Either SomeException a -> Bool
brokenPipe (Left failure) =
  maybe False (\e -> ioe_errno e == Just (case ePIPE of Errno n -> n)) (fromException failure)
brokenPipe (Right _) = False

returned :: Eq a => a -> Maybe (Either SomeException a) -> Bool
returned value = maybe False (either (const False) (== value))

atEnd :: Maybe (Either SomeException B.ByteString) -> Bool
atEnd = maybe False (either (maybe False isEOFError . fromException) B.null)

-- | How much there is to read before the end.
drain :: Fd -> IO Int
drain fd = setFdOption fd NonBlockingRead True >> go 0
  where
    go count = try (fdRead fd 65536) >>= \case
      Left failure
        | ioe_errno failure == Just (case eAGAIN of Errno n -> n) -> threadWaitRead fd >> go count
        | otherwise -> pure count
      Right bytes
        | B.null bytes -> pure count
        | otherwise -> go (count + B.length bytes)

-- | What is queued on a descriptor, without waiting.
queued :: Fd -> IO B.ByteString
queued fd = either (\(_ :: IOException) -> B.empty) id <$>
  try (setFdOption fd NonBlockingRead True >> fdRead fd 4096)

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  failures <- newIORef (0 :: Int)
  let check name ok = do
        putStrLn ((if ok then "PASS " else "FAIL ") ++ name)
        unless ok (modifyIORef failures (+ 1))

  -- A writer waits for a client which does not read, and another one for it.
  (server, peer) <- pair
  connection <- clientFromFd server
  let size = 16 * 1024 * 1024
  first <- started (writeSocket connection (B.replicate size 97))
  threadDelay 200000
  second <- started (writeSocket connection "behind it")
  threadDelay 200000
  isEmptyMVar first >>= check "a write waits for a client which does not read"
  closing <- started (closeSocket connection)
  ended closing >>= check "closing does not wait for it" . returned ()
  ended first >>= check "the waiting write fails as with a client which has gone" . maybe False brokenPipe
  ended second >>= check "so does the one behind it" . maybe False brokenPipe
  received <- timeout 5000000 (drain peer)
  check "the client comes to the end of the connection" (maybe False (< size) received)

  -- A read and a watch wait while the connection is closed.
  (idle, _) <- pair
  waiting <- clientFromFd idle
  reading <- started (readSocket waiting 64)
  watching <- started (waitForDisconnect waiting)
  threadDelay 200000
  closeSocket waiting
  ended reading >>= check "a waiting read comes to the end" . atEnd
  ended watching >>= check "a waiting watch ends" . returned ()

  -- The number of a closed connection is taken again.
  (old, _) <- pair
  closed <- clientFromFd old
  closeSocket closed
  others <- replicateM 4 pair
  check "the number names another socket" (old `elem` concatMap (\(a, b) -> [a, b]) others)
  forM_ others $ \(a, b) -> fdWrite a "for b" >> fdWrite b "for a"
  try (writeSocket closed "stray") >>= check "a later write fails" . brokenPipe
  shutdownSocket closed
  later <- started (readSocket closed 64)
  ended later >>= check "a later read is at the end" . atEnd
  watch <- started (waitForDisconnect closed)
  ended watch >>= check "a later watch ends" . returned ()
  closeSocket closed
  kept <- forM others $ \(a, b) -> do
    atA <- queued a
    atB <- queued b
    pure (atA == "for a" && atB == "for b")
  check "no other socket is read or written" (and kept)
  usable <- forM others $ \(a, b) -> do
    sent <- try (fdWrite a "again")
    case sent of
      Left (_ :: IOException) -> pure False
      Right _ -> (== "again") <$> queued b
  check "no other socket is shut down or closed" (and usable)

  -- A second close does nothing, whatever has the number by then.
  (number, _) <- pair
  twice <- clientFromFd number
  closeSocket twice
  next <- socketAt number
  closeSocket twice
  alive next >>= check "closing again leaves what has the number then"

  -- Also after a close which failed: the number is closed here behind the
  -- connection's back, so that its own close cannot succeed.
  (gone, _) <- pair
  failing <- clientFromFd gone
  closeFd gone
  try (closeSocket failing) >>= check "a close which fails says so" . failed
  after <- socketAt gone
  try (writeSocket failing "stray") >>= check "a write after it fails" . brokenPipe
  closeSocket failing
  alive after >>= check "closing after it leaves what has the number then"

  count <- readIORef failures
  unless (count == 0) (die (show count ++ " failed"))
