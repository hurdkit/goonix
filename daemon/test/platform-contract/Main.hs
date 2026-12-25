{-# LANGUAGE GHC2024 #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE StrictData #-}

-- | Platform contract of a local build, as the C++ daemon states it
-- (nix/libstore/build.cc canBuildLocally, sameOperatingSystemKernel,
-- willBuildLocally; globals.cc thisSystem): the daemon builds only a
-- derivation for its own system, or for the 32-bit system of its kernel
-- pair on Linux, and never executes a builder of another operating system.
module Main (main) where

import Control.Monad (unless)
import Data.ByteString (ByteString)
import qualified Data.ByteString.Char8 as C
import qualified Data.Map.Strict as Map
import qualified Goonix.Config as Config
import Goonix.Build.Engine
  ( canBuildLocally
  , daemonSystem
  , sameOperatingSystemKernel
  , willBuildLocally
  )
import Goonix.Store.Derivation (Derivation (..))
import Goonix.Store.Settings (defaultSettings, setSetting)
import System.Exit (exitFailure)

check :: String -> Bool -> IO Bool
check name result = do
  putStrLn ((if result then "PASS: " else "FAIL: ") ++ name)
  pure result

derivationFor :: ByteString -> Bool -> Derivation
derivationFor system local = Derivation
  { outputs = Map.empty
  , inputDrvs = Map.empty
  , inputSrcs = mempty
  , platform = system
  , builder = "/gnu/store/00000000000000000000000000000000-bash/bin/bash"
  , args = []
  , environment = if local then Map.fromList [("preferLocalBuild", "1")] else Map.empty
  }

main :: IO ()
main = do
  let settings = defaultSettings True False
      configured = daemonSystem settings
      otherKernel = if configured == "x86_64-gnu" then "x86_64-linux" else "x86_64-pc-gnu"
      linux = configured == "x86_64-linux" || configured == "aarch64-linux"
  results <- sequence
    [ check "the default system is the configured Guix system type"
        (configured == C.pack Config.systemType),
      check "the system setting overrides the configured system type"
        (daemonSystem (setSetting "system" "x86_64-pc-gnu" settings) == "x86_64-pc-gnu"),
      check "the daemon builds for its own system"
        (canBuildLocally settings configured),
      check "a derivation for another operating system kernel is not local"
        (not (canBuildLocally settings otherKernel)),
      check "sameOperatingSystemKernel compares the part from the first hyphen"
        (sameOperatingSystemKernel "i686-linux" "x86_64-linux"
          && sameOperatingSystemKernel "x86_64-linux" "aarch64-linux"
          && not (sameOperatingSystemKernel "x86_64-pc-gnu" "x86_64-linux")
          && not (sameOperatingSystemKernel "x86_64-pc-gnu" "x86_64-gnu")),
      check "the i686-linux alias is local exactly on a Linux x86_64 daemon"
        (canBuildLocally settings "i686-linux" == (linux && configured == "x86_64-linux")),
      check "the armhf-linux alias is local exactly on a Linux aarch64 daemon"
        (canBuildLocally settings "armhf-linux" == (linux && configured == "aarch64-linux")),
      check "willBuildLocally requires preferLocalBuild and the local system"
        (willBuildLocally settings (derivationFor configured True)
          && not (willBuildLocally settings (derivationFor configured False))
          && not (willBuildLocally settings (derivationFor otherKernel True)))
    ]
  unless (and results) exitFailure
