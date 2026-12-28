{-# LANGUAGE GHC2024 #-}
{-# LANGUAGE OverloadedStrings #-}
-- A sandbox plan is immutable once its helper has been spawned.  The parser
-- round-trip uses the actual C++ parser; the boundary check rejects the old
-- KVM rewrite after c_spawn_sandbox.  This deliberately does not claim to
-- force the timing window that exposed the 10a8d4f01c1 race.
module Main (main) where

import Control.Monad (unless)
import Data.Bits ((.|.))
import qualified Data.ByteString as B
import qualified Data.ByteString.Char8 as C
import Goonix.Build.Sandbox
import Control.Exception (bracket)
import System.Directory (createDirectory, removeDirectoryRecursive, getTemporaryDirectory)
import System.Environment (getArgs)
import System.Exit (ExitCode (..))
import System.Posix.Process (getProcessID)
import System.Process (rawSystem, readProcessWithExitCode)

main :: IO ()
main = do
  [helper, source] <- getArgs
  let planBytes = encodeSandboxPlan SandboxPlan
        { planFlags = sandboxFlagUserNamespace .|. sandboxFlagSetIds .|.
            sandboxFlagMountNamespace .|. sandboxFlagNetworkNamespace .|.
            sandboxFlagPidNamespace .|. sandboxFlagIpcNamespace .|.
            sandboxFlagUtsNamespace .|. sandboxFlagChroot,
          planProgram = "/ignored", planArguments = ["/ignored"]
        , planEnvironment = [], planWorkingDirectory = "/ignored", planStdinFile = "/dev/null"
        , planUid = 0, planGid = 0, planStdinFd = maxBound, planLogFd = maxBound
        , planGroups = [], planCloseFds = [], planUidMapInside = 0, planUidMapOutside = 0
        , planGidMapInside = 0, planGidMapOutside = 0
        , planRoot = "/ignored", planStoreDirectory = "/ignored"
        , planHostname = "localhost", planDomainname = "(none)"
        , planMounts = [], planSeccomp = [], planSlirpProgram = "", planSlirpSeccomp = [] }
  parent <- getTemporaryDirectory
  pid <- getProcessID
  let directory = parent <> "/sandbox-plan-stable-" <> show pid
  bracket (createDirectory directory >> pure directory) removeDirectoryRecursive $ \directory -> do
    let path = directory <> "/plan"
    B.writeFile path planBytes
    (parsed, _, message) <- readProcessWithExitCode helper ["--parse-plan", path] ""
    if parsed == ExitFailure 1 && message == "guix-sandbox: sandboxing is not supported on this platform\n"
      then putStrLn "SKIP: sandbox helper has no plan parser"
      else do
        unless (parsed == ExitSuccess) (ioError (userError ("real sandbox parser rejected a complete encoded plan: " ++ message)))
        B.writeFile path (B.take 4 planBytes)
        truncated <- rawSystem helper ["--parse-plan", path]
        unless (truncated /= ExitSuccess) (ioError (userError "parser accepted a truncated plan"))
  engine <- C.readFile source
  -- The ways the engine writes a file it names by a path: together they must
  -- name the plan exactly once, and before the helper is spawned.
  let writers = ["B.writeFile (C.unpack planPath)", "writePrivateBytes planPath"]
      writes text = length [() | rest <- C.tails text, any (`C.isPrefixOf` rest) writers]
      (beforeSpawn, afterSpawn) = B.breakSubstring "result <- c_spawn_sandbox" engine
  putStrLn ("plan boundary: writes=" ++ show (writes engine) ++ ", post-spawn-write=" ++
    show (writes afterSpawn > 0) ++ ", source=" ++ source)
  unless (writes engine == 1 && writes beforeSpawn == 1 && not (C.null afterSpawn)) $
    ioError (userError "sandbox plan must be written once before spawn and never rewritten after it")
  putStrLn "sandbox plan immutable after spawn: PASS"
