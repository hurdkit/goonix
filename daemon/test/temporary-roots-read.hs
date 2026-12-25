{-# LANGUAGE GHC2024 #-}
{-# LANGUAGE OverloadedStrings #-}
-- A collection reads the roots of other processes from their files: a file of
-- several chunks, with a name across each border between two, is read as it
-- was written.
module Main (main) where

import Control.Exception (bracket)
import Control.Monad (forM_, unless)
import qualified Data.ByteString as B
import qualified Data.ByteString.Char8 as C
import Goonix.Store.Files (readTemporaryRootFile)
import System.Environment (getArgs)
import System.Exit (die)
import System.Posix.IO (OpenMode (ReadOnly), closeFd, defaultFileFlags, openFd)

chunk :: Int
chunk = 65536

main :: IO ()
main = do
  [path] <- getArgs
  let names = [ C.pack ("/gnu/store/" ++ replicate 32 'a' ++ "-root-" ++ show i) | i <- [1 .. 5000 :: Int] ]
      file = B.concat [ name <> "\0" | name <- names ]
      borders = [ chunk, 2 * chunk .. B.length file - 1 ]
  unless (length borders >= 3) $ die "FAIL: the file is not of several chunks"
  forM_ borders $ \border ->
    unless (B.index file (border - 1) /= 0 && B.index file border /= 0) $
      die ("FAIL: no name is across the border at " ++ show border)
  B.writeFile path file
  -- Several times: what the collector does with a buffer is not the same each time.
  forM_ [1 .. 20 :: Int] $ \_ -> do
    got <- bracket (openFd path ReadOnly defaultFileFlags) closeFd readTemporaryRootFile
    unless (got == names) $ do
      let wrong = [ (i, name) | (i, (name, expected)) <- zip [1 :: Int ..] (zip got names), name /= expected ]
      die ("FAIL: " ++ show (length got) ++ " names read of " ++ show (length names) ++ ", "
           ++ show (length wrong) ++ " of them wrong" ++ concat [ ", the first at " ++ show i | (i, _) <- take 1 wrong ])
  putStrLn ("PASS: " ++ show (length names) ++ " temporary roots read from a file of " ++ show (B.length file) ++ " bytes")
