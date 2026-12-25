{-# LANGUAGE GHC2024 #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}

-- | What a sandboxed build has in STATE/build beside its build directory: a
-- directory with the builder's root in it, and beside it the plan that the
-- sandbox helper reads.  Both go when the build ends, however it ends.  A
-- daemon that is killed leaves them behind, and the next one removes them.
module Goonix.Build.Leftovers
  ( sandboxName
  , planFile
  , removeSandbox
  , removeStaleSandboxes
  ) where

import Control.Concurrent (threadDelay)
import Control.Exception (IOException, catch, throwIO, try)
import Control.Monad (filterM, foldM, forM_, unless, when)
import Data.ByteString (ByteString)
import qualified Data.ByteString as B
import qualified Data.ByteString.Char8 as C
import qualified Data.Set as Set
import Goonix.Store.Open (pathExists)
import Goonix.Store.Files (deleteTree, directoryEntries)
import Goonix.Failure (logLine)
import System.IO.Error (isDoesNotExistError)
import System.Posix.ByteString (RawFilePath)
import qualified System.Posix.Files.ByteString as Files
import System.Posix.Process (getProcessID)

prefix :: ByteString
prefix = "goonix-sandbox-"

-- | The name of the sandbox directory of the build number SERIAL that the
-- daemon PID started at the time STAMP.
sandboxName :: Integer -> Integer -> Integer -> ByteString
sandboxName pid stamp serial =
  prefix <> B.intercalate "-" (map (C.pack . show) [pid, stamp, serial])

planFile :: RawFilePath -> RawFilePath
planFile directory = directory <> ".plan"

-- | The sandbox name an entry of STATE/build belongs to and the daemon that
-- made it, for names of 'sandboxName' only.
parseEntry :: ByteString -> Maybe (ByteString, Integer)
parseEntry entry = do
  let name = maybe entry id (B.stripSuffix ".plan" entry)
  numbers <- B.stripPrefix prefix name
  case C.split '-' numbers of
    fields@[pid, _, _] | all number fields -> Just (name, read (C.unpack pid))
    _ -> Nothing
  where
    number field = not (B.null field) && C.all (\c -> c >= '0' && c <= '9') field

-- | Remove a sandbox directory and its plan; either may be gone already.  The
-- namespace of a sandbox that was just killed can still be dying, and make
-- files in it: the removal is tried again for a while.
removeSandbox :: RawFilePath -> IO ()
removeSandbox directory = do
  Files.removeLink (planFile directory) `catch` \exception ->
    unless (isDoesNotExistError exception) (throwIO exception)
  removing (50 :: Int)
  where
    removing tries = deleteTree directory `catch` \(exception :: IOException) ->
      if tries == 0 then throwIO exception
      else threadDelay 100000 >> removing (tries - 1)

-- | Remove what daemons that no longer run left in the build directory of
-- STATE.  Kept are the names of a live daemon, and a sandbox that a build
-- which outlived its daemon still uses.  Build directories stay: one may have
-- been kept on purpose (--keep-failed), which nothing records.
--
-- To be called before the daemon starts any build: a name with its own
-- process ID is then an earlier daemon's.
removeStaleSandboxes :: RawFilePath -> IO ()
removeStaleSandboxes state = do
  let parent = state <> "/build"
  -- Without /proc nothing tells a live daemon from a dead one.
  known <- try @IOException (processFile "self" "cmdline")
  entries <- try @IOException (directoryEntries parent)
  case (known, entries) of
    (Right _, Right names) -> do
      own <- toInteger <$> getProcessID
      let left = Set.toList (Set.fromList [ parsed | Just parsed <- map parseEntry names ])
      -- First which of them are of daemons that are gone, and only then what
      -- is in use.  A daemon that is gone starts no further sandbox, so a
      -- reading made now shows each one that still runs.  One made earlier
      -- could miss the sandbox of a daemon which ended after it.
      gone <- filterM (\(_, pid) ->
        if pid == own then pure True else not <$> liveDaemon pid) left
      unless (null gone) $ do
        used <- sandboxesInUse
        removable <- filterM (\(name, _) -> do
          exists <- pathExists (parent <> "/" <> name)
          pure (not (exists && Set.member name used))) gone
        -- Say why the start takes its time.
        when (length removable > 10) $
          logLine (C.pack ("guix-daemon: removing " ++ show (length removable)
            ++ " sandboxes which earlier daemons left in ") <> parent)
        forM_ removable $ \(name, _) -> do
          let root = parent <> "/" <> name
          removeSandbox root `catch` \(exception :: IOException) ->
            logLine ("guix-daemon: cannot remove `" <> root <> "': " <> C.pack (show exception))
    _ -> pure ()

processFile :: String -> String -> IO ByteString
processFile process file = B.readFile ("/proc/" ++ process ++ "/" ++ file)

-- | Is process PID a daemon?  When that cannot be told, say that it is.
liveDaemon :: Integer -> IO Bool
liveDaemon pid = do
  result <- try (processFile (show pid) "cmdline")
  pure $ case result of
    Left exception -> not (isDoesNotExistError exception)
    Right line ->
      let program = snd (C.breakEnd (== '/') (C.takeWhile (/= '\0') line))
      in "guix-daemon" `B.isInfixOf` program

-- | The sandboxes that some process runs: the helper, which has the plan in
-- its command line, or a process whose mount namespace has one mounted.  Each
-- process is read once, however many sandboxes are asked after.
sandboxesInUse :: IO (Set.Set ByteString)
sandboxesInUse = do
  processes <- filter (C.all (\c -> c >= '0' && c <= '9')) <$> directoryEntries "/proc"
  foldM uses Set.empty processes
  where
    uses found process = do
      line <- readIfThere (C.unpack process) "cmdline"
      mounts <- readIfThere (C.unpack process) "mountinfo"
      let components = C.splitWith (`elem` ['/', ' ', '\n', '\0'])
          plans = [ name | Just name <- map (B.stripSuffix ".plan") (components line) ]
          named = filter (prefix `B.isPrefixOf`) (plans ++ components mounts)
      -- A copy: a part of the file read would keep all of it.
      pure $! foldr (Set.insert . B.copy) found named
    -- A process that has ended, or one that may not be looked at.
    readIfThere process file =
      processFile process file `catch` \(_ :: IOException) -> pure B.empty
