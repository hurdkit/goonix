{-# LANGUAGE GHC2024 #-}
{-# LANGUAGE OverloadedStrings #-}

-- A database which another connection holds.  Arguments: a directory to work
-- in, and the VFS, under which a writer keeps readers out: the default one
-- (\"-\") on the Hurd, dot-file locks elsewhere.
module Main (main) where

import Control.Exception (SomeException, bracket, displayException, try)
import Control.Monad (unless)
import Data.IORef (modifyIORef', newIORef, readIORef)
import Goonix.Store.Database
import System.Directory (createDirectoryIfMissing)
import System.Environment (getArgs)
import System.Exit (exitFailure)
import System.FilePath ((</>))

main :: IO ()
main = do
  [directory, name] <- getArgs
  createDirectoryIfMissing True directory
  let vfs = if name == "-" then Nothing else Just name
      path = directory </> "db"
  failed <- newIORef (0 :: Int)
  let check label ok = do
        putStrLn ((if ok then "PASS: " else "FAIL: ") ++ label)
        unless ok (modifyIORef' failed (+ 1))
  bracket (openReadWriteIn vfs path) closeDatabase $ \writer ->
    bracket (openReadWriteIn vfs path) closeDatabase $ \reader -> do
      execute writer "create table t (v integer);" []
      execute writer "insert into t values (1);" []
      execute reader "pragma busy_timeout = 100;" []
      -- As a session keeps its statements: prepared once, used again.
      bracket (prepare reader "select v from t;") closeStatement $ \statement -> do
        before <- query reader statement []
        check "the statement answers" (before == [[Integer 1]])
        execute writer "begin exclusive;" []
        execute reader "begin;" []
        held <- try (query reader statement [])
        execute reader "rollback;" []
        check "it finds the database busy while another holds it"
          (either (\(DatabaseBusy _) -> True) (const False) held)
        execute writer "commit;" []
        after <- try (query reader statement [])
        check "the same statement answers once the other has let go"
          (either (\(_ :: SomeException) -> False) (== [[Integer 1]]) after)
        either (\(failure :: SomeException) -> putStrLn (displayException failure))
          (const (pure ())) after
  count <- readIORef failed
  unless (count == 0) exitFailure
