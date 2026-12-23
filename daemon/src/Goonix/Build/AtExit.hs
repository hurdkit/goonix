{-# LANGUAGE GHC2024 #-}
{-# LANGUAGE ScopedTypeVariables #-}

-- | What has to be done when a build ends, however it ends.
module Goonix.Build.AtExit
  ( withAtExit
  ) where

import Control.Exception (SomeException, bracket, catch, uninterruptibleMask_)
import qualified Data.ByteString.Char8 as C
import Data.IORef (atomicModifyIORef', newIORef, readIORef)
import Goonix.Failure (failureText)
import System.IO (hPutStrLn, stderr)

-- | Run a build with a way to register what has to be done when it ends,
-- however it ends; the last registered is done first.  Every one of them runs,
-- whatever the others throw.  What fails is said and left: the build's own
-- result or error stands.
withAtExit :: ((IO () -> IO ()) -> IO a) -> IO a
withAtExit build = bracket (newIORef []) finish $ \actions ->
  build $ \action -> atomicModifyIORef' actions (\registered -> (action : registered, ()))
  where
    finish actions = uninterruptibleMask_ $ readIORef actions >>= mapM_ (\action ->
      action `catch` \(exception :: SomeException) ->
        hPutStrLn stderr ("guix-daemon: after a build: " ++ C.unpack (failureText exception)))
