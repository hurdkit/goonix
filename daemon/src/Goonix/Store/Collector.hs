{-# LANGUAGE GHC2024 #-}
{-# LANGUAGE OverloadedStrings #-}

module Goonix.Store.Collector
  ( livePaths
  , livePathsWithSettings
  , GCLimitReached (..)
  , collectPaths
  , deleteSpecificPaths
  , verifyStorePaths
  ) where

import Control.Exception (Exception, IOException, SomeException, displayException, fromException, handle, throwIO, try)
import Data.Typeable (Typeable)
import Control.Monad (filterM, foldM, forM_, unless, when)
import Data.ByteString (ByteString)
import qualified Data.ByteString as B
import qualified Data.ByteString.Char8 as C
import Data.IORef (IORef, modifyIORef', newIORef, readIORef)
import qualified Data.Set as Set
import Data.Word (Word64)
import Goonix.Store.Database (Value (Bytes, Integer), execute, retryBusy, withTransaction)
import Goonix.Store.Hash (HashAlgorithm (SHA256))
import Goonix.Store.Base32 (encodeBase16)
import Goonix.Store.Files (deleteTree, withCollectorGCLock, announcedRoots, storeGcLockPathOf)
import Goonix.Store.Hash (hashDigest)
import Goonix.Store.Nar (hashNar, hashNarSize)
import Goonix.Store.ReadOnly
import Goonix.Store.Records (derivationsForPath, originalsForPath, chosenPaths, queryRecordsByResolved, BuildRecord (recordPath))
import Goonix.Store.Settings (Settings, settingBool)
import System.IO.Error (isDoesNotExistError)
import qualified System.Posix.Files.ByteString as Files

livePaths :: [ByteString] -> Store -> IO [ByteString]
livePaths roots store = Set.toAscList <$> go Set.empty roots
  where
    go seen [] = pure seen
    go seen (path:rest)
      | Set.member path seen = go seen rest
      | otherwise = do
          valid <- isValidPath store path
          if not valid then go seen rest else do
            references <- queryReferences store path
            go (Set.insert path seen) (references ++ rest)

-- | The live set as C++ collectGarbage computes it for gcReturnLive /
-- gcReturnDead: every valid path that canReachRoot (which honours
-- gc-keep-outputs and gc-keep-derivations), not just the forward closure of
-- the roots.  With gc-keep-outputs an output whose derivation is rooted is
-- alive even though no root references it directly.
livePathsWithSettings :: Settings -> [ByteString] -> Store -> IO [ByteString]
livePathsWithSettings settings roots store = do
  paths <- queryAllValidPaths store
  reach <- foldM step (Reachability Set.empty Set.empty) paths
  pure (Set.toAscList (liveSet reach))
  where
    rootSet = Set.fromList roots
    step reach path = do
      (next, _) <- canReachRoot settings rootSet store reach path
      pure next

-- Memoized reverse reachability.  A path reached only through the current
-- recursion stack is not live; a known-live incoming edge makes it live.
data Reachability = Reachability
  { liveSet :: !(Set.Set ByteString)
  , deadSet :: !(Set.Set ByteString)
  }

canReachRoot :: Settings -> Set.Set ByteString -> Store -> Reachability
  -> ByteString -> IO (Reachability, Bool)
canReachRoot settings roots store = go
  where
    keepOutputs = settingBool "gc-keep-outputs" False settings
    keepDerivations = settingBool "gc-keep-derivations" False settings
    go state path
      | Set.member path (liveSet state) = pure (state, True)
      | Set.member path (deadSet state) = pure (state, False)
      | Set.member path roots = pure (state { liveSet = Set.insert path (liveSet state) }, True)
      | otherwise = do
          valid <- isValidPath store path
          if not valid then pure (state, False) else goIncoming state Set.empty path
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
          candidates <- queryDerivationOutputs store path
          valid <- mapM (isValidPath store) candidates
          actualDerivers <- mapM (queryDeriver store) candidates
          let historical = [candidate | (candidate, True, deriver) <- zip3 candidates valid actualDerivers, deriver == path]
          chosen <- chosenPaths db path >>= filterM (isValidPath store)
          records <- queryRecordsByResolved db path
          recValid <- filterM (isValidPath store) (map recordPath records)
          pure (historical ++ chosen ++ recValid)
        else pure []
      walk state (Set.insert path visited) path (filter (/= path) (incoming0 ++ derivers ++ outputs))
    walk state visited _ [] = pure (state { deadSet = Set.union (deadSet state) visited }, False)
    walk state visited path (incoming:rest)
      | Set.member incoming visited = walk state visited path rest
      | otherwise = do
          (next, live) <- go state incoming
          if live
            then pure (next { liveSet = Set.insert path (liveSet next) }, True)
            else walk next visited path rest

data GCLimitReached = GCLimitReached deriving (Show, Typeable)
instance Exception GCLimitReached

collectPaths :: Settings -> [ByteString] -> Word64 -> Store -> ByteString -> IO ([ByteString], Word64)
collectPaths settings roots maximumFreed store requester = do
  let rootSet = Set.fromList roots
  paths <- queryAllValidPaths store
  freed <- newIORef 0
  deleted <- newIORef []
  handle (\GCLimitReached -> collectResult freed deleted) $ do
    forM_ paths $ \path -> do
      (_, live) <- canReachRoot settings rootSet store (Reachability Set.empty Set.empty) path
      unless live $ deleteRecursive settings rootSet maximumFreed freed deleted store requester path
    collectResult freed deleted

collectResult :: IORef Word64 -> IORef [ByteString] -> IO ([ByteString], Word64)
collectResult freed deleted = do
  result <- reverse <$> readIORef deleted
  amount <- readIORef freed
  pure (result, amount)

deleteSpecificPaths :: Settings -> [ByteString] -> [ByteString] -> Word64 -> Store -> ByteString -> IO ([ByteString], Word64)
deleteSpecificPaths settings roots paths maximumFreed store requester = do
  let rootSet = Set.fromList roots
  mapM_ (assertStorePath store) paths
  freed <- newIORef 0
  deleted <- newIORef []
  forM_ paths $ \path -> do
    (_, live) <- canReachRoot settings rootSet store (Reachability Set.empty Set.empty) path
    when live $ throwIO (storeError ("cannot delete path `" ++ C.unpack path ++ "' since it is still alive"))
    deleteRecursive settings rootSet maximumFreed freed deleted store requester path
  collectResult freed deleted

deleteRecursive :: Settings -> Set.Set ByteString -> Word64 -> IORef Word64
  -> IORef [ByteString] -> Store -> ByteString -> ByteString -> IO ()
deleteRecursive settings roots maximumFreed freed deleted store requester path = do
  already <- elem path <$> readIORef deleted
  unless already $ do
    valid <- isValidPath store path
    when valid $ do
      (_, live) <- canReachRoot settings roots store (Reachability Set.empty Set.empty) path
      unless live $ do
        referrers <- queryReferrers store path
        forM_ (filter (/= path) referrers) $ \referrer ->
          deleteRecursive settings roots maximumFreed freed deleted store requester referrer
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
          -- C++ invalidates and schedules deletion without checking maxFreed.
          invalidatePathChecked store path
          modifyIORef' deleted (path:)
          modifyIORef' freed (+ infoNarSize info)
          deleteTree path
          amount' <- readIORef freed
          when (amount' > maximumFreed) $ throwIO GCLimitReached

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
verifyStorePaths :: Bool -> Bool -> (Int -> ByteString -> IO ()) -> (ByteString -> IO Bool) -> Store -> [ByteString] -> IO Bool
verifyStorePaths checkContents repair report repairPath store paths = do
  report 0 "reading the store..."
  -- C++ verifyStore holds the GC lock exclusively while it looks for missing
  -- paths and repairs them.  It is taken here as the collector takes it: a
  -- connection that opens its temporary-roots file meanwhile goes on without
  -- the shared lock, where it would wait for it holding tempRootLock, which a
  -- repair needs to add its temporary roots (appendTempRoot): every client of
  -- the daemon would then wait for ever.
  state <- withCollectorGCLock (rootLockPath store) $ do
    report 1 "checking path existence..."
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

    pathExists path = do
      result <- try (Files.getSymbolicLinkStatus path)
      case result of
        Right _ -> pure True
        Left error' | isDoesNotExistError error' -> pure False
                    | otherwise -> throwIO (error' :: IOException)

    verifyContents path = do
      registered <- isValidPath store path
      if not registered then pure False else do
        report 2 ("checking contents of `" <> path <> "'")
        info <- queryPathInfo store path
        (actualHash, actualSize) <- hashNarSize path
        if hashDigest actualHash /= infoHash info
          then do
            report 0 ("path `" <> path <> "' was modified! expected hash `"
                      <> encodeBase16 (infoHash info) <> "', got `"
                      <> encodeBase16 (hashDigest actualHash) <> "'")
            if repair then not <$> tryRepair path else pure True
          else do
            when (infoNarSize info == 0) $ do
              report 0 ("updating size field on `" <> path <> "' to " <> C.pack (show actualSize))
              execute (database store) "update ValidPaths set narSize = ? where path = ?;"
                [Integer (fromIntegral actualSize), Bytes path]
            pure False

    -- C++ verifyPath reports a repair that fails as a warning.
    tryRepair path = do
      result <- try (repairPath path)
      case result of
        Left (exception :: SomeException) -> do
          report 0 ("warning: " <> case fromException exception of
            Just failure -> storeErrorMessage failure
            Nothing -> C.pack (displayException exception))
          pure False
        Right False -> do
          report 0 ("warning: cannot repair path `" <> path <> "'")
          pure False
        Right True -> isValidPath store path
