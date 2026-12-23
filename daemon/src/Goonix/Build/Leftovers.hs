{-# LANGUAGE GHC2024 #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}

-- | What a sandboxed build has in STATE/build beside its build directory: the
-- directory that becomes the builder's root, and beside it the plan that the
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
import Control.Monad (forM_, unless, when)
import Data.ByteString (ByteString)
import qualified Data.ByteString as B
import qualified Data.ByteString.Char8 as C
import qualified Data.Set as Set
import Goonix.Store.Files (deleteTree, directoryEntries)
import System.IO (hPutStrLn, stderr)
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
planFile root = root <> ".plan"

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
removeSandbox root = do
  ignoringAbsence (Files.removeLink (planFile root))
  removing (50 :: Int)
  where
    removing tries = ignoringAbsence (do
        -- A builder may have taken write permission from its root.
        Files.setFileMode root 0o700
        deleteTree root)
      `catch` \(exception :: IOException) ->
        if tries == 0 then throwIO exception
        else threadDelay 100000 >> removing (tries - 1)
    ignoringAbsence action = action `catch` \exception ->
      unless (isDoesNotExistError exception) (throwIO exception)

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
      forM_ left $ \(name, pid) -> do
        let root = parent <> "/" <> name
        remove <- do
          live <- if pid == own then pure False else liveDaemon pid
          if live then pure False else do
            exists <- Files.fileExist root
            if exists then not <$> inUse name else pure True
        when remove $ removeSandbox root `catch` \(exception :: IOException) ->
          hPutStrLn stderr ("guix-daemon: cannot remove `" ++ C.unpack root ++ "': " ++ show exception)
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

-- | Does some process run the sandbox NAME: the helper, which has the plan in
-- its command line, or a process whose mount namespace has it mounted?
inUse :: ByteString -> IO Bool
inUse name = do
  processes <- filter (C.all (\c -> c >= '0' && c <= '9')) <$> directoryEntries "/proc"
  anyM uses processes
  where
    uses process = do
      line <- readIfThere (C.unpack process) "cmdline"
      mounts <- readIfThere (C.unpack process) "mountinfo"
      let components = C.splitWith (`elem` ['/', ' ', '\n', '\0'])
      pure (planFile name `elem` components line || name `elem` components mounts)
    -- A process that has ended, or one that may not be looked at.
    readIfThere process file =
      processFile process file `catch` \(_ :: IOException) -> pure B.empty
    anyM _ [] = pure False
    anyM test (x:rest) = test x >>= \found -> if found then pure True else anyM test rest
