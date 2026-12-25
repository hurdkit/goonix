{-# LANGUAGE GHC2024 #-}
{-# LANGUAGE OverloadedStrings #-}

-- Regression: the wait for a build hook's build can be abandoned, as when the
-- build is cancelled, while the thread which reads the hook's output still waits
-- for it.  Once the hook is stopped, the number of that descriptor can name
-- something else, and the reader must not go on to read that.
module Main (main) where

import Control.Concurrent
import Control.Concurrent.STM (atomically)
import Control.Exception
import Control.Monad
import qualified Data.ByteString.Char8 as C
import Data.IORef
import Foreign.C.Types (CInt (..))
import Foreign.Marshal.Array (allocaArray, peekArray)
import Foreign.Ptr (Ptr)
import Goonix.Build.Offload
import System.Exit (die)
import System.IO
import System.Posix.IO (closeFd, createPipe, dupTo, fdToHandle, setFdOption, FdOption (NonBlockingRead))
import System.Posix.IO.ByteString (fdRead, fdWrite)
import System.Posix.Types (Fd (..))
import System.Process (createProcess, create_group, getPid, proc)
import System.Timeout (timeout)

foreign import ccall unsafe "socketpair" c_socketpair :: CInt -> CInt -> CInt -> Ptr CInt -> IO CInt

-- | A socket pair whose first end has the number FD, and the other end.
socketAt :: Fd -> IO (Fd, Fd)
socketAt number = do
  [a, b] <- allocaArray 2 $ \fds -> do
    result <- c_socketpair 1 1 0 fds          -- AF_UNIX, SOCK_STREAM
    unless (result == 0) (die "socketpair failed")
    map Fd <$> peekArray 2 fds
  if a == number then pure (a, b)
  else if b == number then pure (b, a)
  else do
    _ <- dupTo a number
    closeFd a
    pure (number, b)

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  failures <- newIORef (0 :: Int)
  let check name ok = do
        putStrLn ((if ok then "PASS " else "FAIL ") ++ name)
        unless ok (modifyIORef failures (+ 1))

  -- A hook which says nothing, in a process group of its own.  Its output's
  -- other end stays open here, as with a process which has left the group.
  (output, _held) <- createPipe
  setFdOption output NonBlockingRead True
  (builderRead, builderWrite) <- createPipe
  closeFd builderWrite
  (_, _, _, sleeper) <- createProcess (proc "sleep" ["60"]) { create_group = True }
  pid <- maybe (die "no process") pure =<< getPid sleeper
  input <- openFile "/dev/null" WriteMode
  builder <- fdToHandle builderRead
  stopped <- newMVar False
  let hook = Hook input output builder pid stopped

  taken <- newIORef []
  ended <- newEmptyMVar
  waiting <- forkFinally (finishOffload hook (\bytes -> modifyIORef taken (bytes :)) (\_ -> pure ()))
    (\_ -> putMVar ended ())
  threadDelay 200000
  cancelled <- timeout 5000000 (killThread waiting >> takeMVar ended)
  check "the wait for the build is abandoned" (cancelled == Just ())
  stopping <- timeout 5000000 (stopHook hook)
  check "the hook is stopped" (stopping == Just ())

  (next, peer) <- socketAt output
  setFdOption next NonBlockingRead True
  -- A wait for the new socket, as its owner has one.
  (wait, unregister) <- threadWaitReadSTM next
  _ <- fdWrite peer "a request"
  arrived <- timeout 5000000 (atomically wait `finally` unregister)
  check "the input arrives" (arrived == Just ())
  threadDelay 200000
  got <- try (fdRead next 64)
  check "it is left to the socket which now has the number"
    (either (\(_ :: IOException) -> False) (== "a request") got)
  others <- readIORef taken
  check ("nothing is taken for the stopped hook" ++ concatMap (\b -> " (" ++ C.unpack b ++ ")") others) (null others)

  count <- readIORef failures
  unless (count == 0) (die (show count ++ " failed"))
