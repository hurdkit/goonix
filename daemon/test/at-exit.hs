-- Regression: every action registered for the end of a build runs, whatever
-- the others throw, and the build's own error is the one that comes out.
module Main (main) where

import Control.Exception
import Control.Monad (unless)
import Data.IORef
import Goonix.Build.AtExit (withAtExit)
import System.Exit

check :: String -> Bool -> IO ()
check what ok = do
  putStrLn ((if ok then "PASS " else "FAIL ") ++ what)
  unless ok exitFailure

run :: Bool -> IO ([String], Either String Int)
run fails = do
  ran <- newIORef []
  result <- try $ withAtExit $ \atExit -> do
    atExit (modifyIORef ran ("first" :))
    atExit (throwIO (ErrorCall "an action fails"))
    atExit (modifyIORef ran ("last" :))
    if fails then throwIO (ErrorCall "the build fails") else pure 7
  order <- reverse <$> readIORef ran
  pure (order, either (\(ErrorCall message) -> Left message) Right result)

main :: IO ()
main = do
  (order, result) <- run True
  check "failed build: every action runs, the last first" (order == ["last", "first"])
  check "failed build: its own error" (result == Left "the build fails")
  (order', result') <- run False
  check "successful build: every action runs" (order' == ["last", "first"])
  check "successful build: its result" (result' == Right 7)
