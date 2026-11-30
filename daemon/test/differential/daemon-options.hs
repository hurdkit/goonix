{-# LANGUAGE GHC2024 #-}
{-# LANGUAGE OverloadedStrings #-}
-- Regression: the daemon takes its command line as C++ guix-daemon does
-- (argp, GNU getopt_long).  Reads daemon-options.cases and checks what
-- parseDaemonOptions does with each command line and the settings it gives
-- (see daemon-options-parse.sh).
module Main (main) where

import Control.Monad (forM, unless)
import Data.ByteString (ByteString)
import qualified Data.ByteString as B
import qualified Data.ByteString.Char8 as C
import Goonix.Store.Settings
import System.Environment (getArgs)
import System.Exit (exitFailure)

main :: IO ()
main = do
  arguments <- getArgs
  file <- case arguments of
    [path] -> pure path
    _ -> fail "usage: daemon-options CASES-FILE"
  text <- B.readFile file
  let cases = [ C.split '\t' (substitute line)
              | line <- C.lines text, not (B.null line), C.head line /= '#' ]
  results <- forM cases check
  let failures = length (filter not results)
  putStrLn (show (length results - failures) ++ " of " ++ show (length results)
            ++ " command lines taken as C++ takes them")
  unless (failures == 0) exitFailure

-- | @F@ stands for a directory of the test.
substitute :: ByteString -> ByteString
substitute line = case B.breakSubstring "@F@" line of
  (before, after)
    | B.null after -> before
    | otherwise -> before <> "/tmp/daemon-options" <> substitute (B.drop 3 after)

check :: [ByteString] -> IO Bool
check (expectation : checks : arguments) = do
  let expected = C.takeWhile (/= ',') expectation
      result = parseDaemonOptions arguments
      outcome = case result of
        Left (UsageError _) -> "usage"
        Left (ValueError _) -> "value"
        Right ShowHelp -> "help"
        Right ShowUsage -> "usage-text"
        Right ShowVersion -> "version"
        Right (RunDaemon _) -> "accept"
      wrong = case result of
        Right (RunDaemon options) | checks /= "-" ->
          [ (key, wanted, actual)
          | assertion <- C.split ';' checks
          , let (key, value) = C.break (== '=') assertion
                wanted = B.drop 1 value
                actual = observed options key
          , actual /= wanted ]
        _ -> []
      shown = C.unpack (C.unwords arguments)
  if outcome /= expected
    then do
      putStrLn ("FAIL: " ++ shown ++ ": expected " ++ C.unpack expected ++ ", got "
                ++ C.unpack outcome ++ either (\failure -> " (" ++ show failure ++ ")") (const "") result)
      pure False
    else if not (null wrong)
      then do
        mapM_ (\(key, wanted, actual) -> putStrLn ("FAIL: " ++ shown ++ ": " ++ C.unpack key
                ++ " is `" ++ C.unpack actual ++ "', expected `" ++ C.unpack wanted ++ "'")) wrong
        pure False
      else pure True
check fields = do
  putStrLn ("FAIL: malformed case: " ++ show fields)
  pure False

observed :: DaemonOptions -> ByteString -> ByteString
observed options key = case key of
  "listen" -> C.intercalate "," (listenOptions options)
  "debug" -> if debug options then "1" else "0"
  _ -> setting key "" (settings options)
