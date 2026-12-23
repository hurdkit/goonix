{-# LANGUAGE ScopedTypeVariables #-}

-- | A sandbox whose namespace is still dying, so that files appear in it while
-- it is removed: it goes once they stop.
module Main (main) where

import Control.Concurrent (forkIO)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar)
import Control.Exception (IOException, catch)
import Control.Monad (forM_, unless, when)
import qualified Data.ByteString.Char8 as C
import Data.Time.Clock.POSIX (getPOSIXTime)
import Goonix.Build.Leftovers (planFile, removeSandbox)
import System.Directory (createDirectoryIfMissing, doesDirectoryExist)
import System.Environment (getArgs)
import System.Exit (die)

main :: IO ()
main = do
  [directory] <- getArgs
  let sandbox = directory ++ "/goonix-sandbox-1-1-1"
      top = sandbox ++ "/top"
  createDirectoryIfMissing True top
  writeFile (C.unpack (planFile (C.pack sandbox))) ""
  forM_ [1 .. 2000 :: Int] $ \n -> writeFile (top ++ "/before-" ++ show n) ""
  began <- getPOSIXTime
  writing <- newEmptyMVar
  stopped <- newEmptyMVar
  let dying n = do
        writeFile (top ++ "/late-" ++ show n) "" `catch` \(_ :: IOException) -> pure ()
        when (n == 1) $ putMVar writing ()
        now <- getPOSIXTime
        if now - began < 1.5 then dying (n + 1 :: Int) else putMVar stopped ()
  _ <- forkIO (dying 1)
  takeMVar writing
  removeSandbox (C.pack sandbox)
  takeMVar stopped
  left <- doesDirectoryExist sandbox
  unless (not left) $ die "FAIL: the sandbox is there"
  putStrLn "SANDBOX_REMOVAL_PASS: a sandbox with late files goes"
