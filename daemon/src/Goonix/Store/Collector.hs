{-# LANGUAGE GHC2024 #-}
{-# LANGUAGE OverloadedStrings #-}

module Goonix.Store.Collector
  ( listPaths
  , GCLimitReached (..)
  , ClientGone (..)
  , collectPaths
  , deleteSpecificPaths
  , verifyStorePaths
  , busyItems
  ) where

import Control.Exception (Exception, Handler (..), IOException, SomeException, catches, finally, handle, mask_, throwIO, toException, try)
import Foreign.C.Error (Errno (..), eNOSPC, eXDEV)
import GHC.IO.Exception (ioe_errno)
import Data.Typeable (Typeable)
import Control.Monad (filterM, foldM, forM_, liftM2, unless, when)
import Data.ByteString (ByteString)
import qualified Data.ByteString as B
import qualified Data.ByteString.Char8 as C
import Data.IORef (IORef, modifyIORef', newIORef, readIORef, writeIORef)
import qualified Data.Set as Set
import Data.Word (Word64)
import Goonix.Store.Database (Value (Bytes, Integer), execute, retryBusy, withTransaction)
import Goonix.Store.GuixProgram (guixProgram)
import Goonix.Store.Hash (HashAlgorithm (SHA256))
import Goonix.Store.Base32 (encodeBase16)
import Goonix.Store.Files (createPipeCloseOnExec, deleteTreeCounted, makeWritable, removeUnusedLinks, withCollectorGCLock, announcedRoots, storeGcLockPathOf, directoryEntries)
import Goonix.Store.Hash (hashDigest)
import Goonix.Store.Nar (hashNar, hashNarSize)
import Goonix.Failure (failureText)
import Goonix.Store.Open (pathExists)
import Goonix.Store.ReadOnly
import Goonix.Store.Records (derivationsForPath, originalsForPath, chosenPaths, queryRecordsByResolved, BuildRecord (recordPath))
import Goonix.Store.Settings (Settings, settingBool)
import System.Exit (ExitCode (..))
import System.IO (hClose)
import System.IO.Error (isDoesNotExistError)
import System.Posix.IO.ByteString (fdToHandle)
import System.Process (CreateProcess (..), StdStream (..), proc, waitForProcess, withCreateProcess)
import qualified System.Posix.Directory.ByteString as Directory
import qualified System.Posix.Files.ByteString as Files
import System.Posix.User (getEffectiveUserID)

-- | The valid store items that running processes use, as 'guix gc --list-busy'
-- reports them (C++ addAdditionalRoots).  A collection takes them as roots, so
-- it fails when the program does not end with success.
busyItems :: Store -> IO [ByteString]
busyItems store = do
  program <- C.unpack <$> guixProgram
  (readEnd, writeEnd) <- createPipeCloseOnExec
  pipe <- fdToHandle readEnd
  helperOutput <- fdToHandle writeEnd
  (output, status) <- withCreateProcess
    (proc program ["gc", "--list-busy"]) { std_out = UseHandle helperOutput, close_fds = True }
    (\_ _ _ process -> do
      hClose helperOutput
      bytes <- B.hGetContents pipe
      (,) bytes <$> waitForProcess process)
    `finally` (hClose helperOutput >> hClose pipe)
  case status of
    ExitSuccess -> filterM (isValidPath store)
      [ toStorePath store line
      | line <- C.lines output
      , B.isPrefixOf (storeDirectory store <> "/") line ]
    ExitFailure code -> throwIO (storeError ("program `" ++ program ++ "' "
      ++ if code < 0 then "failed due to signal " ++ show (negate code)
         else "failed with exit code " ++ show code))

-- A collection begins with what is on disk.  A database row left
-- behind by a missing item is for verification to deal with.
storeEntries :: Store -> IO [ByteString]
storeEntries store = do
  let dir = storeDirectory store
  names <- directoryEntries dir
  pure [ dir <> "/" <> name | name <- names, name /= ".links", name /= "trash" ]

activeTempFile :: Set.Set ByteString -> ByteString -> Bool
activeTempFile held path = any active [".lock", ".chroot"]
  where
    active suffix = maybe False (`Set.member` held) (B.stripSuffix suffix path)

-- Return the collector's live and dead sets, including the entries
-- visited when following referrers.  An invalid entry may itself have a
-- temporary root.  Its lock and build directory belong to neither set.
listPaths :: Settings -> [ByteString] -> [ByteString] -> Store -> ByteString
  -> IO ([ByteString], [ByteString])
listPaths settings roots temporary store requester = do
  paths <- storeEntries store
  announced <- announcedRoots (gcPathOf store) requester
  let held = Set.fromList (temporary ++ announced)
      rootSet = Set.union held (Set.fromList roots)
      step reach path = do
        skip <- if activeTempFile held path then not <$> isValidPath store path else pure False
        if skip then pure reach else fst <$> canReachRoot settings rootSet store reach path
  reach <- foldM step (Reachability Set.empty Set.empty) paths
  pure (Set.toAscList (liveSet reach), Set.toAscList (deadSet reach))

-- Memoized reverse reachability, as C++ canReachRoot and tryToDelete
-- (gc.cc).  One set of visited paths serves the whole walk from a path: a path
-- already in it is not followed again, so a cycle ends the walk.  All that a
-- walk which finds no root visited is dead.  Nothing is dead before that: a
-- path left because of a cycle may yet prove to be reached.
data Reachability = Reachability
  { liveSet :: !(Set.Set ByteString)
  , deadSet :: !(Set.Set ByteString)
  }

canReachRoot :: Settings -> Set.Set ByteString -> Store -> Reachability
  -> ByteString -> IO (Reachability, Bool)
canReachRoot settings roots store before from = do
  (state, visited, live) <- go before Set.empty from
  pure (if live then state else state { deadSet = Set.union (deadSet state) visited }, live)
  where
    keepOutputs = settingBool "gc-keep-outputs" False settings
    -- On unless the daemon is told otherwise, as in C++ (globals.cc).
    keepDerivations = settingBool "gc-keep-derivations" True settings
    go state visited path
      | Set.member path visited = pure (state, visited, False)
      | Set.member path (liveSet state) = pure (state, visited, True)
      | Set.member path (deadSet state) = pure (state, visited, False)
      | Set.member path roots = pure (state { liveSet = Set.insert path (liveSet state) }, visited, True)
      | otherwise = do
          let seen = Set.insert path visited
          valid <- isValidPath store path
          if not valid then pure (state, seen, False) else goIncoming state seen path
    goIncoming state visited path = do
      incoming0 <- queryReferrers store path
      let db = database store
          isDrv = ".drv" `B.isSuffixOf` path
      -- gc-keep-outputs: an output is alive if any deriver is alive.  Beyond the
      -- historical derivers (queryValidDerivers), goonix keeps every derivation
      -- whose build records name the output (derivationsForPath) and every
      -- original derivation whose choice names it (originalsForPath) — so rooting
      -- the ORIGINAL derivation keeps a CA output whose historical deriver is the
      -- resolved one (C++ gc.cc:510-523).
      derivers <- if keepOutputs
        then do
          vd <- queryValidDerivers store path
          rd <- derivationsForPath db path
          od <- originalsForPath db path
          rdValid <- filterM (isValidPath store) rd
          odValid <- filterM (isValidPath store) od
          pure (vd ++ rdValid ++ odValid)
        else pure []
      -- gc-keep-derivations: a derivation is alive if any of its outputs is alive.
      -- Beyond the historical output:ID rows (queryDerivationOutputs filtered to
      -- those whose deriver is this drv), goonix keeps the chosen outputs
      -- (chosenPaths) and the outputs of the resolved derivation's build facts
      -- (queryRecordsByResolved) — CA output paths are not historical rows
      -- (C++ gc.cc:501-506, 528-535).
      outputs <- if keepDerivations && isDrv
        then do
          -- Only a valid output has a deriver to ask for (gc.cc:504).
          present <- queryDerivationOutputs store path >>= filterM (isValidPath store)
          historical <- filterM (fmap (== path) . queryDeriver store) present
          chosen <- chosenPaths db path >>= filterM (isValidPath store)
          records <- queryRecordsByResolved db path
          recValid <- filterM (isValidPath store) (map recordPath records)
          pure (historical ++ chosen ++ recValid)
        else pure []
      walk state visited path (filter (/= path) (incoming0 ++ derivers ++ outputs))
    walk state visited _ [] = pure (state, visited, False)
    walk state visited path (incoming:rest) = do
      (next, seen, live) <- go state visited incoming
      if live
        then pure (next { liveSet = Set.insert path (liveSet next) }, seen, True)
        else walk next seen path rest

data GCLimitReached = GCLimitReached deriving (Show, Typeable)
instance Exception GCLimitReached

-- | The client that asked for this collection went away.  The server
-- throws this into the connection thread when waitForDisconnect fires
-- (the Haskell analogue of C++'s SIGPOLL handler setting _isInterrupted,
-- nix-daemon.cc:128, which checkInterrupt() then raises inside the
-- collection, gc.cc:406).  The collector checks the flag between paths
-- and inside the counted walk; ClientGone unwinds through every bracket
-- (GC lock, root snapshot) so the collection stops where the client did.
data ClientGone = ClientGone deriving (Show, Typeable)
instance Exception ClientGone

-- | The errno of an IOException, by name -- never a literal number: on
-- GNU/Hurd errnos carry a subsystem prefix (ENOSPC is
-- 0x4000001c there), so 28/18 would silently never match.
errnoOf :: IOException -> Errno
errnoOf error' = Errno (fromIntegral (maybe 0 id (ioe_errno error')))

-- | Abort the collection if 'gone' has been set by the disconnect watcher.
checkClientGone :: IORef Bool -> IO ()
checkClientGone gone = do
  isGone <- readIORef gone
  when isGone $ throwIO ClientGone

collectPaths :: Settings -> [ByteString] -> [ByteString] -> Word64 -> Store -> ByteString -> IORef Bool -> IO ([ByteString], Word64)
collectPaths settings roots temporary maximumFreed store requester gone = do
  let rootSet = Set.fromList roots
  totals <- newTotals
  prepareTrash totals store
  -- A zero limit still empties the trash and cleans the links directory.
  when (maximumFreed > 0) $ handle (\GCLimitReached -> pure ()) $ do
    -- C++ reads the store directory first and deletes every entry that
    -- is not valid and not in use (gc.cc:736-756), before the valid
    -- paths: invalid entries are preferred for --max-freed because
    -- unreachable valid paths could become reachable again.
    paths <- sweepInvalidEntries rootSet (Set.fromList temporary) maximumFreed totals store requester gone
    forM_ paths $ \path -> do
      checkClientGone gone
      live <- canReachRootMemo settings rootSet store totals path
      unless live $ deleteRecursive settings rootSet maximumFreed totals store requester Set.empty path gone
  finishCollection totals store

-- | Is this store-directory entry named like a store path (a 32-character
-- hash part, a dash, then a name)?  C++ isStorePath (store-api.cc:27):
-- inside the store and no further slash.  The sweep only sees top-level
-- names, so the slash half is automatic.
isStoreEntryName :: ByteString -> Bool
isStoreEntryName name =
  B.length name > 33 && B.index name 32 == 45

-- | The invalid-entry sweep: walk the store directory once; for every
-- entry that is not a valid path, delete it unless it is in use, exactly
-- as C++ tryToDelete does for invalid paths (gc.cc):
--
--   * ".links" and "trash" are never touched;
--   * a ".lock" or ".chroot" sibling of a temporarily rooted path is kept
--     (isActiveTempFile);
--   * a rooted path itself is kept -- the roots snapshot plus the other
--     connections' STM announcements, re-read per entry, so a path a
--     build or download rooted after the snapshot (or after the listing
--     was taken: such an entry is not in the listing at all) is safe.
--     Builders temp-root their outputs before creating them
--     (Engine.hs appendTempRoot before runBuilder), and downloads hold
--     the output lock; the announced re-read is what closes the window
--     between the snapshot and the deletion.
--
-- Counting mirrors deletePathRecursive for an invalid path: a directory
-- moves to the trash with narSize 0 counted as bytesInvalidated (its
-- files are counted at threshold 1 when the trash is deleted), a file
-- deletes in place at threshold 2 for store-shaped names, 1 otherwise.
-- The -F limit is checked per entry, after the deletion step, under the
-- same mask as deleteRecursive's per-path step.
sweepInvalidEntries :: Set.Set ByteString -> Set.Set ByteString -> Word64 -> GCTotals
  -> Store -> ByteString -> IORef Bool -> IO [ByteString]
sweepInvalidEntries roots temporary maximumFreed totals store requester gone = do
  paths <- storeEntries store
  filterM keepValid paths
  where
    keepValid path = do
      checkClientGone gone
      valid <- isValidPath store path
      if valid then pure True else do
        _ <- deleteInvalidEntry roots temporary maximumFreed totals store requester path
        pure False

-- False means the entry belongs to a root.  A sweep skips that entry,
-- whereas a client asking for its deletion must be told it is still live.
deleteInvalidEntry :: Set.Set ByteString -> Set.Set ByteString -> Word64
  -> GCTotals -> Store -> ByteString -> ByteString -> IO Bool
deleteInvalidEntry roots temporary maximumFreed totals store requester path = do
  announced <- Set.fromList <$> announcedRoots (gcPathOf store) requester
  let held = Set.union temporary announced
      inUse = Set.union roots announced
      name = snd (B.breakEnd (== 47) path)
  if activeTempFile held path || Set.member path inUse
    then pure False
    else mask_ $ do
      let threshold = if isStoreEntryName name then 2 else 1
      deleteGarbageEntry totals store 0 threshold path
      amount <- liftM2 (+) (readIORef (totalsFreed totals)) (readIORef (totalsInvalidated totals))
      when (amount > maximumFreed) $ throwIO GCLimitReached
      pure True

-- | The collector's two C++ accumulators (gc.cc): bytesFreed counts what
-- deletePath/_deletePathAt freed (link-count-thresholded st_size per file,
-- plus the trash deletion and the unused-links pass); bytesInvalidated
-- counts the narSize of directories moved to the trash, which counts
-- toward the maxFreed limit but is never reported as freed.
data GCTotals = GCTotals
  { totalsFreed :: IORef Word64
  , totalsInvalidated :: IORef Word64
  -- | C++ GCState::moveToTrash: false only when the trash directory could
  -- not be created (ENOSPC, gc.cc:708-711); directories are then deleted
  -- in place.
  , totalsMoveToTrash :: IORef Bool
  , totalsDeleted :: IORef (Set.Set ByteString)
  -- | One liveness memo for the whole collection (C++ GCState::alive/dead,
  -- gc.cc:550), shared by every canReachRoot in collectPaths and
  -- deleteRecursive.  The pre-fix collector built a fresh Reachability per
  -- path, which is quadratic over a reference chain.  Deletions move the
  -- path from the live set to the dead set, so a memoised path is never
  -- resurrected after its files are gone.
  , totalsReach :: IORef Reachability
  }

newTotals :: IO GCTotals
newTotals = GCTotals <$> newIORef 0 <*> newIORef 0 <*> newIORef True
  <*> newIORef Set.empty <*> newIORef (Reachability Set.empty Set.empty)

-- | Prepare the trash directory at the start of a deleting collection, as
-- C++ does (gc.cc:703-711): remove what has its name (a collection a
-- disconnect stopped leaves invalidated directories there, and only this
-- start-of-collection sweep is guaranteed to run before the next collection
-- moves more), then make it.  On ENOSPC turn moving off for this collection.
-- The directory is made with mkdir, so that it is one of the daemon's own.
prepareTrash :: GCTotals -> Store -> IO ()
prepareTrash totals store = do
  let trashDir = trashDirectory store
  removeTrash totals trashDir
  created <- try (Directory.createDirectory trashDir 0o755)
  case created of
    Right () -> pure ()
    Left error'
      | errnoOf error' == eNOSPC -> writeIORef (totalsMoveToTrash totals) False
      | otherwise -> throwIO error'

trashDirectory :: Store -> ByteString
trashDirectory store = storeDirectory store <> "/trash"

-- | Remove what is under the trash directory's name, C++ deleteGarbage
-- (gc.cc:704,793): a directory with what it holds, anything else as what it
-- is itself; no symbolic link is followed, and nothing there is no error.
-- Files count at threshold 1: the trash directory is not a store path.
removeTrash :: GCTotals -> ByteString -> IO ()
removeTrash totals trashDir = do
  counted <- deleteTreeCounted 1 trashDir
  modifyIORef' (totalsFreed totals) (+ counted)

-- | Whether PATH itself is a directory of the daemon's own.
ownDirectory :: ByteString -> IO Bool
ownDirectory path = do
  result <- try (Files.getSymbolicLinkStatus path)
  case result of
    Left error' | isDoesNotExistError error' -> pure False
                | otherwise -> throwIO (error' :: IOException)
    Right status -> do
      self <- getEffectiveUserID
      pure (Files.isDirectory status && Files.fileOwner status == self)

-- | C++ collectGarbage tail (gc.cc:792-798): delete the trash directory, run
-- the unused-links pass, then report.  Runs on normal completion and after
-- GCLimitReached alike, under the caller's GC lock.
finishCollection :: GCTotals -> Store -> IO ([ByteString], Word64)
finishCollection totals store = do
  removeTrash totals (trashDirectory store)
  linked <- removeUnusedLinks (storeDirectory store)
  modifyIORef' (totalsFreed totals) (+ linked)
  collectResult totals

collectResult :: GCTotals -> IO ([ByteString], Word64)
collectResult totals = do
  result <- Set.toAscList <$> readIORef (totalsDeleted totals)
  amount <- readIORef (totalsFreed totals)
  pure (result, amount)

-- | canReachRoot against the collection's shared memo, writing the
-- updated memo back.  A deleted path is moved to the dead set first (see
-- deleteRecursive), so memoised answers stay true as paths are invalidated.
canReachRootMemo :: Settings -> Set.Set ByteString -> Store -> GCTotals -> ByteString -> IO Bool
canReachRootMemo settings roots store totals path = do
  reach <- readIORef (totalsReach totals)
  (next, live) <- canReachRoot settings roots store reach path
  writeIORef (totalsReach totals) next
  pure live

deleteSpecificPaths :: Settings -> [ByteString] -> [ByteString] -> [ByteString]
  -> Word64 -> Store -> ByteString -> IORef Bool -> IO ([ByteString], Word64)
deleteSpecificPaths settings roots temporary paths maximumFreed store requester gone = do
  let rootSet = Set.fromList roots
      held = Set.fromList temporary
      stillAlive path = throwIO (storeError ("cannot delete path `" ++ C.unpack path ++ "' since it is still alive"))
  mapM_ (assertStorePath store) paths
  totals <- newTotals
  prepareTrash totals store
  -- GCLimitReached is not caught here.  C++ catches it only around a whole
  -- collection, so an explicit deletion which passes the limit gives the
  -- client no result: the server ends the connection, and the next
  -- collection empties the trash.
  forM_ (Set.toAscList (Set.fromList paths)) $ \path -> do
    checkClientGone gone
    valid <- isValidPath store path
    if valid then do
      live <- canReachRootMemo settings rootSet store totals path
      when live (stillAlive path)
      deleteRecursive settings rootSet maximumFreed totals store requester Set.empty path gone
    else do
      dead <- deleteInvalidEntry rootSet held maximumFreed totals store requester path
      unless dead (stillAlive path)
  finishCollection totals store

-- | C++ deletePathRecursive: the referrers of a path first.  ABOVE holds the
-- paths whose referrers are being deleted; one of them again means that paths
-- name one another, which ends the collection with nothing of them deleted.
deleteRecursive :: Settings -> Set.Set ByteString -> Word64 -> GCTotals
  -> Store -> ByteString -> Set.Set ByteString -> ByteString -> IORef Bool -> IO ()
deleteRecursive settings roots maximumFreed totals store requester above path gone = do
  checkClientGone gone
  when (Set.member path above) $
    throwIO (storeError ("cycle detected in the references of `" ++ C.unpack path ++ "'"))
  already <- Set.member path <$> readIORef (totalsDeleted totals)
  unless already $ do
    valid <- isValidPath store path
    when valid $ do
      live <- canReachRootMemo settings roots store totals path
      unless live $ do
        referrers <- queryReferrers store path
        forM_ (filter (/= path) referrers) $ \referrer ->
          deleteRecursive settings roots maximumFreed totals store requester
            (Set.insert path above) referrer gone
        -- A root may have been registered by another thread of this process
        -- since the live set was computed (DECISIONS.md point 3).  Re-read the
        -- other connections' shared STM announcements before each deletion and
        -- keep a newly rooted path.  The requester's own announcements are
        -- omitted, exactly as withOtherTemporaryRoots omits its temporary-root
        -- file, so a client can still collect its own dead items.
        announced <- Set.fromList <$> announcedRoots (gcPathOf store) requester
        rooted <- if Set.member path announced
          then isValidPath store path
          else pure False
        unless rooted $ do
          info <- queryPathInfo store path
          -- Masked: ClientGone (thrown by the disconnect watcher) must not
          -- land between invalidating this path and deleting its files --
          -- the path would stay invalid until the next sweep.  The flag
          -- check stops the collection between paths.  A pending ClientGone is
          -- delivered when the mask lifts at the next check.  C++ gets the
          -- same synchrony from checkInterrupt being called only at chosen
          -- points.
          mask_ $ do
            -- C++ invalidates and schedules deletion without checking maxFreed.
            invalidatePathChecked store path
            -- Keep the shared liveness memo true: the path just deleted is
            -- dead now, whatever it was memoised as.
            modifyIORef' (totalsReach totals) $ \reach -> reach
              { liveSet = Set.delete path (liveSet reach)
              , deadSet = Set.insert path (deadSet reach) }
            deleteGarbagePath totals store info path
            amount' <- liftM2 (+) (readIORef (totalsFreed totals)) (readIORef (totalsInvalidated totals))
            when (amount' > maximumFreed) $ throwIO GCLimitReached

-- | Delete one invalidated store path's files the way C++ deletePathRecursive
-- does (gc.cc:404): a directory is moved into the trash directory and its
-- narSize counted as bytesInvalidated (the files are counted when the trash
-- is deleted at the end, at threshold 1); anything else is deleted in place
-- at threshold 2 (a deduplicated store file has its store link plus its
-- .links link, gc.cc:395-399; the Haskell daemon deduplicates on every
-- write).  A failed trash move falls back to deleting in place, as C++ does
-- on ENOSPC/EXDEV (gc.cc:451-457).
deleteGarbagePath :: GCTotals -> Store -> ValidPathInfo -> ByteString -> IO ()
deleteGarbagePath totals store info path =
  deleteGarbageEntry totals store (infoNarSize info) 2 path

-- | As deleteGarbagePath, for one entry the sweep found in the store
-- directory: 'narSize' is the bytesInvalidated estimate (0 for an invalid
-- entry, as in C++ deletePathRecursive), and 'threshold' is the C++
-- link-count threshold (2 for store paths, 1 otherwise, gc.cc:395-399).
deleteGarbageEntry :: GCTotals -> Store -> Word64 -> Word64 -> ByteString -> IO ()
deleteGarbageEntry totals store narSize threshold path = do
  status <- try (Files.getSymbolicLinkStatus path)
  case status of
    Left error' | isDoesNotExistError error' -> pure ()
                | otherwise -> throwIO (error' :: IOException)
    Right st -> do
      -- A registration without an item can be invalidated, but contributes
      -- no name to the list of files removed.
      modifyIORef' (totalsDeleted totals) (Set.insert path)
      if Files.isDirectory st
        then do
          let trashDir = trashDirectory store
          -- Move only into a trash directory of the daemon's own.
          move <- (&&) <$> readIORef (totalsMoveToTrash totals) <*> ownDirectory trashDir
          if not move then deleteInPlace totals path else do
            -- Renaming a directory into another parent updates its ".."
            -- entry, which needs write permission on the directory
            -- itself; store directories are 0555 (C++ chmods before the
            -- rename, gc.cc:445-446).
            makeWritable path
            moved <- try (Files.rename path (trashDir <> "/" <> baseName path))
            case moved of
              Right () -> modifyIORef' (totalsInvalidated totals) (+ narSize)
              -- Fall back only where C++ does (gc.cc:451-457): ENOSPC or
              -- EXDEV; anything else is a real error.
              Left error'
                | errnoOf error' == eNOSPC || errnoOf error' == eXDEV ->
                    deleteInPlace totals path
                | otherwise -> throwIO error'
        else deleteInPlace totals path
  where
    deleteInPlace totals' p = do
      counted <- deleteTreeCounted threshold p
      modifyIORef' (totalsFreed totals') (+ counted)
    baseName = snd . B.breakEnd (== 47)

gcPathOf :: Store -> ByteString
gcPathOf store = storeGcLockPathOf (storeDirectory store) (storeStateDirectory store)

invalidatePath :: Store -> ByteString -> IO ()
invalidatePath store = retryBusy . withTransaction (database store) . invalidatePathSQL store

invalidatePathSQL :: Store -> ByteString -> IO ()
invalidatePathSQL store path = do
  execute (database store) "delete from Refs where referrer in (select id from ValidPaths where path = ?);" [Bytes path]
  execute (database store) "delete from ValidPaths where path = ?;" [Bytes path]

invalidatePathChecked :: Store -> ByteString -> IO ()
invalidatePathChecked store path = retryBusy $ withTransaction (database store) $ do
  valid <- isValidPath store path
  when valid $ do
    referrers <- filter (/= path) <$> queryReferrers store path
    unless (null referrers) $ throwIO (storeError ("cannot delete path `" ++ C.unpack path ++ "' because it is in use by " ++ C.unpack (C.intercalate ", " referrers)))
    invalidatePathSQL store path

data VerifyState = VerifyState
  { verifyDone :: !(Set.Set ByteString)
  , verifyValid :: !(Set.Set ByteString)
  , verifyErrors :: !Bool
  }

-- | C++ LocalStore::verifyStore and verifyPath.  REPORT takes a message for
-- the client and its C++ level (0 lvlError, 1 lvlInfo, 2 lvlTalkative); the
-- messages are those of C++.
verifyStorePaths :: Bool -> Bool -> (Int -> ByteString -> IO ()) -> (ByteString -> IO Bool) -> Store -> IO Bool
verifyStorePaths checkContents repair report repairPath store = do
  report 0 "reading the store..."
  -- C++ verifyStore holds the GC lock exclusively while it looks for missing
  -- paths and repairs them.  It is taken here as the collector takes it: a
  -- connection that opens its temporary-roots file meanwhile goes on without
  -- the shared lock, where it would wait for it holding tempRootLock, which a
  -- repair needs to add its temporary roots (appendTempRoot): every client of
  -- the daemon would then wait for ever.
  state <- withCollectorGCLock (rootLockPath store) $ do
    report 1 "checking path existence..."
    paths <- queryAllValidPaths store
    foldM verifyExistence (VerifyState Set.empty Set.empty False) paths
  contentErrors <- if checkContents
    then do
      report 1 "checking hashes..."
      or <$> mapM verifyContents (Set.toAscList (verifyValid state))
    else pure False
  pure (verifyErrors state || contentErrors)
  where
    rootLockPath store' = storeStateDirectory store' <> "/gc.lock"

    verifyExistence state path
      | Set.member path (verifyDone state) = pure state
      | Left message <- storePath store path = do
          report 0 (C.pack message)
          invalidatePath store path
          pure state { verifyDone = Set.insert path (verifyDone state) }
      | otherwise = do
          exists <- pathExists path
          if exists
            then pure state { verifyDone = Set.insert path (verifyDone state)
                            , verifyValid = Set.insert path (verifyValid state) }
            else do
              referrers <- filter (/= path) <$> queryReferrers store path
              next <- foldM verifyExistence
                state { verifyDone = Set.insert path (verifyDone state) } referrers
              let hasValidReferrers = any (`Set.member` verifyValid next) referrers
              if not hasValidReferrers
                then do
                  report 0 ("path `" <> path <> "' disappeared, removing from database...")
                  invalidatePath store path >> pure next
                else do
                  report 0 ("path `" <> path <> "' disappeared, but it still has valid referrers!")
                  if repair
                    then do
                      repaired <- tryRepair path
                      if repaired
                        then pure next { verifyValid = Set.insert path (verifyValid next) }
                        else pure next { verifyErrors = True }
                    else pure next { verifyErrors = True }

    -- The collector may have removed this item since the existence
    -- check.  Report the failure and continue checking the other items.
    verifyContents path = checkContentsOf path `catches`
      [ Handler (failed :: StoreError -> IO Bool)
      , Handler (failed :: IOException -> IO Bool) ]
      where
        failed :: Exception e => e -> IO Bool
        failed exception = do
          valid <- isValidPath store path
          let prefix = if valid then "error: " else "warning: "
          report 0 (prefix <> failureText (toException exception))
          pure True

    checkContentsOf path = do
      info <- queryPathInfo store path
      report 2 ("checking contents of `" <> path <> "'")
      (actualHash, actualSize) <- hashNarSize path
      let missingHash = unknownNarHash (infoHash info)
          missingSize = infoNarSize info == 0
      if not missingHash && hashDigest actualHash /= infoHash info
        then do
          report 0 ("path `" <> path <> "' was modified! expected hash `"
                    <> encodeBase16 (infoHash info) <> "', got `"
                    <> encodeBase16 (hashDigest actualHash) <> "'")
          if repair then not <$> tryRepair path else pure True
        else do
          when missingHash $
            report 0 ("fixing missing hash on `" <> path <> "'")
          when missingSize $
            report 0 ("updating size field on `" <> path <> "' to " <> C.pack (show actualSize))
          -- Fill the missing fields together.  The lock is no longer
          -- held here, so only change the registration that we read.
          when (missingHash || missingSize) $
            execute (database store)
              "update ValidPaths set hash = ?, narSize = coalesce(nullif(narSize, 0), ?) \
              \where id = ? and hash = ?;"
              [Bytes ("sha256:" <> encodeBase16 (hashDigest actualHash)),
               Integer (fromIntegral actualSize), Integer (infoId info),
               Bytes ("sha256:" <> encodeBase16 (infoHash info))]
          pure False

    -- C++ verifyPath reports a repair that fails as a warning.
    tryRepair path = do
      result <- try (repairPath path)
      case result of
        Left (exception :: SomeException) -> do
          report 0 ("warning: " <> failureText exception)
          pure False
        Right False -> do
          report 0 ("warning: cannot repair path `" <> path <> "'")
          pure False
        Right True -> isValidPath store path
