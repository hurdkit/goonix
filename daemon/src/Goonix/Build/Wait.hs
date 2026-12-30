{-# LANGUAGE GHC2024 #-}
{-# LANGUAGE StrictData #-}

-- Waiting for a child process without holding a GHC capability.
--
-- The daemon is built -threaded -N.  getProcessStatus True False pid is a BLOCKING
-- waitpid: it holds the calling thread's capability until the child exits, and the
-- next GC needs EVERY capability to stop.  So one long-running build (the sandbox
-- helper) or offload hook would freeze every other client and build in the process
-- at its next GC.  C++ has no such problem because each client is its own process.
--
-- waitEndedNonBlocking waits in a SAFE foreign call: a blocking waitid (WEXITED |
-- WNOWAIT, without WNOHANG) on a thread of its own, whose answer this one takes from
-- an MVar, so that it can still be interrupted (a cancelled build, a time limit).
-- The thread left behind by an interruption waits on until the child ends and then
-- ends; the caller that lets go kills the builder.  WNOWAIT keeps the child
-- unreaped, so its number stays its own for whoever signals or waits for it.  A
-- signal that interrupts the call is waited on again in C.  A fork of the daemon
-- while such a thread waits (the C shims fork) leaves only the calling thread in the
-- child, so the wait is not there; in the parent it goes on.
--
-- waitProcessStatusNonBlocking polls with a NONBLOCKING waitpid (WNOHANG) and
-- threadDelay, which releases the capability between polls — the same pattern the
-- daemon already uses for the file-lock wait (Files.hs acquireExternal).  It gives
-- the decoded status (exited, signalled, stopped) that only the reaping waitpid
-- has.  waitForSandbox waits with waitEndedNonBlocking first, so its poll finds the
-- status at once; finishOffload and stopHook, which may both wait for the same
-- hook, still poll.
-- The RTS's own process support (System.Process.waitForProcess) is deliberately NOT
-- used: these children are spawned by the C shims goonix_spawn_sandbox /
-- goonix_spawn_offload, not by the process library, so there is no ProcessHandle to
-- wait on.  Re-registering the raw pid with the RTS would risk a double reap against
-- the existing waitpid calls.
--
-- A raw waitpid is used (not getProcessStatus False) because WNOHANG returns 0 while
-- the child still runs and -1/ECHILD when there is no child; getProcessStatus False
-- collapses both to Nothing, which would spin forever on a child that is gone.  The
-- status is decoded here (the child is already reaped by this waitpid).
module Goonix.Build.Wait
  ( waitProcessStatusNonBlocking
  , waitEndedNonBlocking
  ) where

import Control.Concurrent (forkIO, newEmptyMVar, putMVar, takeMVar, threadDelay)
import Control.Exception (throwIO)
import Data.Bits ((.&.), shiftR)
import Foreign.C.Error (eCHILD, eINTR, errnoToIOError, getErrno)
import Foreign.C.Types (CInt(..))
import Foreign.Marshal.Alloc (alloca)
import Foreign.Ptr (Ptr)
import Foreign.Storable (peek)
import System.Exit (ExitCode (..))
import System.Posix.Process (ProcessStatus (..))
import System.Posix.Types (ProcessID, CPid(..))

foreign import ccall safe "goonix_wait_ended"
  c_wait_ended :: CPid -> IO CInt

-- | Wait until the child PID has ended, and leave it to be reaped.  False,
-- at once, where that cannot be watched.
waitEndedNonBlocking :: ProcessID -> IO Bool
waitEndedNonBlocking (CPid raw) = do
  answer <- newEmptyMVar
  _ <- forkIO $ do
    ended <- c_wait_ended (fromIntegral raw)
    putMVar answer (ended == 1)
  takeMVar answer

foreign import ccall unsafe "waitpid"
  c_waitpid :: CInt -> Ptr CInt -> CInt -> IO CInt

wnohang :: CInt
wnohang = 1

-- | Wait for a child to exit or stop, polling without blocking a capability.
-- Returns the ProcessStatus once the child changes state; Nothing if there is no
-- such child (ECHILD).  Never holds the capability while the child runs.
--
-- waitpid -1 is NOT always ECHILD: EINTR means a signal interrupted the call and
-- it must be retried, and any other errno is a real error that must surface, not
-- be swallowed as "no child" (which would spin forever or mask a bug).  Only
-- ECHILD returns Nothing.
--
-- The status buffer is allocated ONCE, OUTSIDE the poll loop.  alloca keeps its
-- pinned buffer alive (touch#/keepAlive#) until its body returns, so a `go` that
-- recursed INSIDE alloca's body was not a tail call: every 10 ms poll pushed a new
-- stack frame and a new pinned buffer, none freed until the child exits (~360,000
-- per hour of build).  waitForSandbox and finishOffload run for the whole build, so
-- a multi-hour build grew the daemon's memory steadily in every concurrent build.
-- With alloca outside, `go` is a real tail call inside one buffer.
waitProcessStatusNonBlocking :: ProcessID -> IO (Maybe ProcessStatus)
waitProcessStatusNonBlocking (CPid raw) = alloca $ \statusPtr ->
  let go = do
        r <- c_waitpid (fromIntegral raw) statusPtr wnohang
        if r == 0
          then threadDelay 10000 >> go        -- still running; release the capability
          else if r < 0
            then do
              errno <- getErrno
              if errno == eINTR
                then go                       -- interrupted; retry
                else if errno == eCHILD
                  then pure Nothing           -- no child to wait for
                  else throwIO (errnoToIOError "waitpid" errno Nothing Nothing)
            else do
              status <- peek statusPtr
              pure (Just (decode (fromIntegral status)))
  in go
  where
    -- Linux wait status: low 7 bits = terminating signal (0 = exited),
    -- bits 8..15 = exit code, 0x7f = stopped (WIFSTOPPED).
    decode :: Int -> ProcessStatus
    decode status
      | status .&. 0x7f == 0 = Exited (exitCode (status `shiftR` 8))
      | status .&. 0xff == 0x7f = Stopped (fromIntegral (status `shiftR` 8))
      | otherwise = Terminated (fromIntegral (status .&. 0x7f)) False
    exitCode 0 = ExitSuccess
    exitCode n = ExitFailure n