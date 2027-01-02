{-# LANGUAGE GHC2024 #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE StrictData #-}

-- Store filesystem operations use raw bytes, not locale-decoded Strings.
module Goonix.Store.Files
  ( restoreNar
  , openDirectory
  , newDirectoryAt
  , openParentDirectory
  , newFileAt
  , newSymlinkAt
  , writeDescriptor
  , makeExecutable
  , canonicaliseTree
  , createPipeCloseOnExec
  , createThreePipesCloseOnExec
  , withPathLock
  , withGCLock
  , withGCReadLock
  , withFileLock
  , tryFileLock
  , LockMode (..)
  , lockTableSize
  , withTempRootFile
  , readTemporaryRootFile
  , withTemporaryRoots
  , withOtherTemporaryRoots
  , readLock
  , appendTempRoot
  , announceRoot
  , announcedRoots
  , withdrawRoots
  , storeGcLockPathOf
  , withOwnCollector
  , withCollectorGCLock
  , deduplicateTree
  , dropDamagedLinks
  , putInPlace
  , besidePath
  , takeBack
  , exchangePaths
  , deleteTreeCounted
  , makeWritable
  , removeUnusedLinks
  , makeSymlinkAtomic
  , mkdirParents
  , deleteTree
  , directoryEntries
  , catchMissing
  , withWritableStore
  , writeBytes
  , replaceFile
  , writePrivateBytes
  , secureKeptTree
  , giveKeptTree
  , nodeKind
  ) where

import Control.Exception (IOException, bracket, bracket_, finally, mask, mask_, onException, throwIO, try, uninterruptibleMask_)
import Control.Concurrent (ThreadId, myThreadId, threadDelay)
import Control.Concurrent.MVar (MVar, newMVar, modifyMVar_, modifyMVar, withMVar)
import Control.Concurrent.STM (TVar, atomically, modifyTVar', newTVarIO, readTVar, readTVarIO, retry, throwSTM, writeTVar)
import qualified Data.Map.Strict as Map
import qualified Data.Set as Set
import Control.Monad (foldM, forM_, unless, when)
import System.Environment (lookupEnv)
import System.IO.Unsafe (unsafePerformIO)
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.ByteString (ByteString)
import qualified Data.ByteString as B
import qualified Data.ByteString.Char8 as C
import qualified Data.ByteString.Unsafe as BU
import Foreign.Marshal.Alloc (alloca, allocaBytes)
import Foreign.Marshal.Array (allocaArray)
import Foreign.C.Error (Errno (..), eAGAIN, eACCES, eNOENT, eEXIST, getErrno, eBUSY, throwErrnoIfMinus1_)
import Foreign.C.String (CString)
import Foreign.C.Types (CInt (..), CUInt (..), CSize (..))
import Data.Word (Word32, Word64, Word8)
import Foreign.Marshal.Utils (copyBytes)
import Foreign.Storable (peek, peekElemOff, poke, pokeByteOff)
import Foreign.Ptr (Ptr, castPtr, nullPtr)
import Data.Bits ((.&.), (.|.))
import Goonix.Failure (ownFailure, reject)
import Goonix.Store.Open (pathExists)
import qualified Goonix.Store.Plain as Plain
import Goonix.Store.Nar (Nar (..), hashNar)
import Goonix.Store.Base32 (encodeBase32)
import Goonix.Store.Hash (HashAlgorithm (..), hashBytes, hashDigest)
import System.Posix.ByteString (RawFilePath)
import qualified System.Posix.Directory.ByteString as Dir
import qualified System.Posix.Files.ByteString as Files
import System.IO.Error (isDoesNotExistError)
import System.Posix.IO.ByteString (closeFd, openFd, OpenMode (WriteOnly), OpenFileFlags (..), defaultFileFlags, fdWrite)
import System.Posix.Types (Fd (..), FileMode, UserID, GroupID, CUid (..), CGid (..))
import System.Posix.Process (getProcessID)
import System.Posix.Unistd (fileSynchronise)

foreign import ccall unsafe "goonix_pipe" c_pipe :: Ptr CInt -> IO CInt

-- | A pipe whose ends are close-on-exec from their birth, which are the only
-- pipes that the daemon makes: it has threads, and a program which one of them
-- starts keeps what another is about to mark.
createPipeCloseOnExec :: IO (Fd, Fd)
createPipeCloseOnExec = allocaArray 2 $ \fds -> do
  throwErrnoIfMinus1_ "pipe" (c_pipe fds)
  readEnd <- peekElemOff fds 0
  writeEnd <- peekElemOff fds 1
  pure (Fd readEnd, Fd writeEnd)

-- | The three pipes of a helper, or none: what is made is closed where a later
-- one cannot be.
createThreePipesCloseOnExec :: IO ((Fd, Fd), (Fd, Fd), (Fd, Fd))
createThreePipesCloseOnExec = mask_ $ do
  first@(a, b) <- createPipeCloseOnExec
  second@(c, d) <- createPipeCloseOnExec `onException` mapM_ closeFd [a, b]
  third <- createPipeCloseOnExec `onException` mapM_ closeFd [a, b, c, d]
  pure (first, second, third)

foreign import ccall safe "goonix_open_directory" c_open_directory :: CString -> IO CInt
foreign import ccall safe "goonix_new_directory" c_new_directory :: CInt -> CString -> IO CInt
foreign import ccall safe "goonix_open_parent" c_open_parent :: CInt -> IO CInt
foreign import ccall safe "goonix_new_file" c_new_file :: CInt -> CString -> IO CInt
foreign import ccall safe "goonix_new_symlink" c_new_symlink :: CString -> CInt -> CString -> IO CInt
foreign import ccall unsafe "goonix_make_executable" c_make_executable :: CInt -> IO CInt
-- The two which write are safe: they write what a client or a build made,
-- however long, and an unsafe call keeps its capability and holds up every
-- collection until it returns.
foreign import ccall safe "goonix_write_all" c_write_all :: CInt -> Ptr Word8 -> Word64 -> IO CInt
foreign import ccall safe "goonix_restore_node"
  c_restore_node :: CString -> CInt -> CInt -> Ptr () -> Word64 -> IO CInt
foreign import ccall unsafe "goonix_canonicalize" c_canonicalize :: CString -> IO CInt
foreign import ccall safe "goonix_lock_exclusive" c_lock_exclusive :: CString -> IO CInt
foreign import ccall unsafe "goonix_unlock_delete" c_unlock_delete :: CInt -> CString -> IO CInt
foreign import ccall unsafe "goonix_make_symlink" c_make_symlink :: CString -> CString -> IO CInt
foreign import ccall unsafe "goonix_rename" c_rename :: CString -> CString -> IO CInt
foreign import ccall unsafe "goonix_node_kind" c_node_kind :: CString -> IO CInt
foreign import ccall unsafe "goonix_make_writable" c_make_writable :: CString -> IO CInt
foreign import ccall safe "goonix_delete_tree" c_delete_tree :: CString -> Word64 -> Ptr Word64 -> IO CInt
foreign import ccall safe "goonix_keep_tree" c_keep_tree :: CString -> CInt -> CInt -> CUid -> CGid -> IO CInt
foreign import ccall unsafe "goonix_exchange" c_exchange :: CString -> CString -> IO CInt
foreign import ccall unsafe "goonix_mkdir_parents" c_mkdir_parents :: CString -> CUInt -> IO CInt
foreign import ccall unsafe "goonix_open_lock" c_open_lock :: CString -> CInt -> IO CInt
foreign import ccall unsafe "goonix_lock_stale" c_lock_stale :: CInt -> CString -> IO CInt
foreign import ccall safe "goonix_lock_shared" c_lock_shared :: CString -> CInt -> IO CInt
foreign import ccall safe "goonix_lock_upgrade" c_lock_upgrade :: CInt -> CInt -> IO CInt
foreign import ccall unsafe "goonix_lock_nonblocking" c_lock_nonblocking :: CInt -> CInt -> IO CInt
foreign import ccall unsafe "goonix_write_at_end" c_write_at_end :: CInt -> Ptr () -> Word64 -> IO CInt
foreign import ccall unsafe "goonix_restore_mtime" c_restore_mtime :: CString -> CInt -> IO CInt
foreign import ccall unsafe "goonix_dedup_link" c_dedup_link :: CString -> CString -> CString -> CSize -> IO CInt

-- | A descriptor which a function of files.c opened.
opened :: String -> IO CInt -> IO Fd
opened message action = do
  result <- action
  when (result < 0) (errnoIO message)
  pure (Fd result)

openDirectory :: RawFilePath -> IO Fd
openDirectory path = withCStringBytes path $ \path' ->
  opened "cannot open directory" (c_open_directory path')

-- | Make the directory NAME in the open directory AT, and open it.
newDirectoryAt :: Fd -> ByteString -> IO Fd
newDirectoryAt (Fd at) name = withCStringBytes name $ \name' ->
  opened "cannot restore directory" (c_new_directory at name')

openParentDirectory :: Fd -> IO Fd
openParentDirectory (Fd fd) = opened "cannot go back to a directory" (c_open_parent fd)

-- | Make the file NAME in the open directory AT, where there is nothing of
-- that name, and open it for writing.
newFileAt :: Fd -> ByteString -> IO Fd
newFileAt (Fd at) name = withCStringBytes name $ \name' ->
  opened "cannot restore regular file" (c_new_file at name')

newSymlinkAt :: Fd -> ByteString -> ByteString -> IO ()
newSymlinkAt (Fd at) name target = withCStringBytes name $ \name' ->
  withCStringBytes target $ \target' ->
    checkIO "cannot restore symlink" (c_new_symlink target' at name')

writeDescriptor :: Fd -> ByteString -> IO ()
writeDescriptor (Fd fd) bytes = BU.unsafeUseAsCStringLen bytes $ \(start, len) ->
  checkIO "cannot restore regular file" (c_write_all fd (castPtr start) (fromIntegral len))

makeExecutable :: Fd -> IO ()
makeExecutable (Fd fd) = checkIO "cannot restore regular file" (c_make_executable fd)

restoreNar :: RawFilePath -> Nar -> IO ()
restoreNar path = restore path
  where
    restore p (Regular executable contents) = withCStringBytes p $ \p' ->
      -- Where they are: a copy of a large file holds the capability too.
      BU.unsafeUseAsCStringLen contents $ \(bytes, len) -> checkIO "cannot restore regular file" $
        c_restore_node p' 0 (if executable then 1 else 0) (castBytes bytes) (fromIntegral len)
    restore p (Symlink target) = withCStringBytes p $ \p' ->
      withCStringBytes target $ \target' -> checkIO "cannot restore symlink" $
        c_restore_node p' 1 0 (castBytes target') (fromIntegral (B.length target))
    restore p (Directory entries) = do
      withCStringBytes p $ \p' -> checkIO "cannot restore directory" $ c_restore_node p' 2 0 nullPtr 0
      forM_ entries $ \(name, child) -> restore (p <> "/" <> name) child

-- Store-directory mode is shared mutable state. Only the short bookkeeping
-- sections are serialized; builders and hashers run concurrently. The final
-- holder restores the mode observed by the first holder.
withWritableStore :: RawFilePath -> IO a -> IO a
withWritableStore = withWritableDirectory

data DirectoryMode = DirectoryBusy | DirectoryWritable !FileMode !Int

{-# NOINLINE writableDirectories #-}
writableDirectories :: TVar (Map.Map RawFilePath DirectoryMode)
writableDirectories = unsafePerformIO (newTVarIO Map.empty)

-- A store path lock creates and removes a sibling .lock file. The daemon may
-- own the store directory while its normal mode denies writes. Save the mode
-- once, keep it writable through the final lock-file unlink, and restore it
-- after the last holder; builders and hashers themselves are not serialized.
withWritableDirectory :: RawFilePath -> IO a -> IO a
withWritableDirectory path action = bracket_ acquire release action
  where
    acquire = mask $ \restore -> do
      first <- atomically $ do
        current <- readTVar writableDirectories
        case Map.lookup path current of
          Nothing -> writeTVar writableDirectories (Map.insert path DirectoryBusy current) >> pure True
          Just (DirectoryWritable original count) -> do
            writeTVar writableDirectories (Map.insert path (DirectoryWritable original (count + 1)) current)
            pure False
          Just DirectoryBusy -> retry
      when first $ do
        original <- (do
          status <- Files.getSymbolicLinkStatus path
          let original = Files.fileMode status
          Files.setFileMode path (original .|. 0o700)
          pure original) `onException` atomically (modifyTVar' writableDirectories (Map.delete path))
        atomically $ modifyTVar' writableDirectories (Map.insert path (DirectoryWritable original 1))
        restore (pure ())
    release = uninterruptibleMask_ $ do
      final <- atomically $ do
        current <- readTVar writableDirectories
        case Map.lookup path current of
          Just (DirectoryWritable original count) | count > 1 -> do
            writeTVar writableDirectories (Map.insert path (DirectoryWritable original (count - 1)) current)
            pure Nothing
          Just (DirectoryWritable original _) -> do
            writeTVar writableDirectories (Map.insert path DirectoryBusy current)
            pure (Just original)
          _ -> throwSTM (userError "store directory mode released without a holder")
      forM_ final $ \original ->
        Files.setFileMode path original `finally` atomically (modifyTVar' writableDirectories (Map.delete path))

writeBytes :: RawFilePath -> ByteString -> IO ()
writeBytes = writeOpened noMore defaultFileFlags { System.Posix.IO.ByteString.creat = Just 0o666 }
  where noMore _ = pure ()

-- | Make PATH hold BYTES or leave it as it was: written beside it, synced and
-- renamed, so that a machine which dies leaves no part of the file there.  The
-- file beside it has this process's name: another daemon may do the same.
replaceFile :: RawFilePath -> ByteString -> IO ()
replaceFile path bytes = do
  process <- getProcessID
  let beside = path <> ".tmp-" <> C.pack (show process)
  writeOpened fileSynchronise defaultFileFlags
    { System.Posix.IO.ByteString.creat = Just 0o666, System.Posix.IO.ByteString.trunc = True } beside bytes
  Files.rename beside path

-- | Create PATH, which must not exist, for the daemon alone to read.
writePrivateBytes :: RawFilePath -> ByteString -> IO ()
writePrivateBytes = writeOpened (\_ -> pure ()) defaultFileFlags
  { System.Posix.IO.ByteString.creat = Just 0o600, System.Posix.IO.ByteString.exclusive = True }

-- | Write BYTES to PATH, opened with FLAGS, and hand the descriptor to DONE.
writeOpened :: (Fd -> IO ()) -> OpenFileFlags -> RawFilePath -> ByteString -> IO ()
writeOpened done flags path bytes = bracket (openFd path WriteOnly flags) closeFd $ \fd -> do
  let writeAll rest
        | B.null rest = pure ()
        | otherwise = do
            written <- fdWrite fd rest
            when (written == 0) (ioError (userError "cannot write file"))
            writeAll (B.drop (fromIntegral written) rest)
  writeAll bytes
  done fd

canonicaliseTree :: RawFilePath -> IO ()
canonicaliseTree path = do
  look <- Plain.lookAt path
  case look of
    Plain.TranslatorNode _ ->
      reject ("there is a translator on `" ++ C.unpack path ++ "'")
    _ -> pure ()
  withCStringBytes path (checkIO "cannot canonicalise store item" . c_canonicalize)
  when (Plain.isDirectory look) $ do
    entries <- directoryEntries path
    forM_ entries $ \entry -> canonicaliseTree (path <> "/" <> entry)

withPathLock :: RawFilePath -> IO a -> IO a
withPathLock path action = withWritableDirectory (parent path) $
  withFileLock (path <> ".lock") Exclusive True action

withGCLock :: RawFilePath -> IO a -> IO a
withGCLock = gcLock Exclusive

withGCReadLock :: RawFilePath -> IO a -> IO a
withGCReadLock = gcLock Shared

gcLock :: LockMode -> RawFilePath -> IO a -> IO a
gcLock mode path action = do
  mkdirParents (parent path)
  withFileLock path mode False action

-- POSIX locks belong to the process: they exclude nothing between threads,
-- and closing any descriptor of a file drops every process lock on it. Keep
-- one descriptor per lock path and close it only when the last holder leaves.
--
-- A path is absent, Busy (one thread is opening/locking or closing it), or
-- Held. Everybody else waits on this one table. Shared and exclusive holders
-- never coexist, so the kernel lock mode is never changed and needs no
-- downgrade. Re-entering an exclusive lock on one thread is refused.
data LockMode = Shared | Exclusive deriving (Eq, Show)
data LockSlot
  = LockBusy
  | LockHeld !CInt !LockMode !Int !(Maybe ThreadId)

{-# NOINLINE fileLocks #-}
fileLocks :: TVar (Map.Map RawFilePath LockSlot)
fileLocks = unsafePerformIO (newTVarIO Map.empty)

lockTableSize :: IO Int
lockTableSize = Map.size <$> readTVarIO fileLocks

withFileLock :: RawFilePath -> LockMode -> Bool -> IO a -> IO a
withFileLock path mode deleteOnRelease =
  bracket_ (acquireFileLock path mode) (releaseFileLock path deleteOnRelease)

-- Nonblocking acquisition for identities and other resources for which a
-- caller must try the next candidate instead of waiting.  The returned
-- release action keeps the table entry and descriptor until called.
tryFileLock :: RawFilePath -> IO (Maybe (IO ()))
tryFileLock path = mask $ \_restore -> do
  available <- atomically $ do
    table <- readTVar fileLocks
    case Map.lookup path table of
      Nothing -> writeTVar fileLocks (Map.insert path LockBusy table) >> pure True
      _ -> pure False
  if not available then pure Nothing else do
    acquired <- (do
      fd <- withCStringBytes path (\p -> c_open_lock p 1) `onException`
        atomically (modifyTVar' fileLocks (Map.delete path))
      when (fd < 0) (errnoIO "cannot open file lock")
      result <- c_lock_nonblocking fd 1
      if result == 0 then pure (Just fd) else do
        errno <- getErrno
        closeFd (Fd fd)
        if errno == eAGAIN || errno == eACCES then pure Nothing
          else errnoIO "cannot acquire file lock") `onException`
        atomically (modifyTVar' fileLocks (Map.delete path))
    case acquired of
      Nothing -> do
        atomically $ modifyTVar' fileLocks (Map.delete path)
        pure Nothing
      Just fd -> do
        self <- myThreadId
        atomically $ modifyTVar' fileLocks (Map.insert path (LockHeld fd Exclusive 1 (Just self)))
        pure (Just (releaseFileLock path False))


acquireFileLock :: RawFilePath -> LockMode -> IO ()
acquireFileLock path mode = mask $ \restore -> do
  self <- myThreadId
  -- A committed acquisition is followed by the cleanup handler while masked.
  first <- atomically $ do
    table <- readTVar fileLocks
    case Map.lookup path table of
      Nothing -> writeTVar fileLocks (Map.insert path LockBusy table) >> pure True
      Just (LockHeld fd Shared holders _) | mode == Shared -> do
        writeTVar fileLocks (Map.insert path (LockHeld fd Shared (holders + 1) Nothing) table)
        pure False
      Just (LockHeld _ Exclusive _ (Just owner)) | owner == self ->
        throwSTM (userError ("deadlock: this thread already holds the lock on " ++ show path))
      Just _ -> retry
  when first $ do
    fd <- acquireExternal restore path mode `onException`
      atomically (modifyTVar' fileLocks (Map.delete path))
    atomically $ modifyTVar' fileLocks $
      Map.insert path (LockHeld fd mode 1 (if mode == Exclusive then Just self else Nothing))

-- Only the wait for another process is interruptible. Its descriptor and the
-- Busy slot are removed if it is cancelled.
acquireExternal :: (IO () -> IO ()) -> RawFilePath -> LockMode -> IO CInt
acquireExternal restore path mode = do
  fd <- withCStringBytes path (\p -> c_open_lock p 1)
  when (fd < 0) (errnoIO "cannot open file lock")
  restore (waitLock fd 1000) `onException` closeFd (Fd fd)
  stale <- withCStringBytes path (c_lock_stale fd)
  case stale of
    0 -> pure fd
    1 -> closeFd (Fd fd) >> acquireExternal restore path mode
    _ -> closeFd (Fd fd) >> errnoIO "cannot examine file lock"
  where
    waitLock fd delay = do
      result <- c_lock_nonblocking fd (if mode == Exclusive then 1 else 0)
      when (result /= 0) $ do
        errno <- getErrno
        if errno == eAGAIN || errno == eACCES
          then threadDelay delay >> waitLock fd (min 50000 (delay * 2))
          else errnoIO "cannot acquire file lock"

releaseFileLock :: RawFilePath -> Bool -> IO ()
releaseFileLock path deleteOnRelease = uninterruptibleMask_ $ do
  final <- atomically $ do
    table <- readTVar fileLocks
    case Map.lookup path table of
      Just (LockHeld fd mode holders owner)
        | holders > 1 -> do
            writeTVar fileLocks (Map.insert path (LockHeld fd mode (holders - 1) owner) table)
            pure Nothing
        | otherwise -> writeTVar fileLocks (Map.insert path LockBusy table) >> pure (Just fd)
      _ -> throwSTM (userError ("file lock released without a holder: " ++ show path))
  forM_ final $ \fd ->
    closeLock fd `finally` atomically (modifyTVar' fileLocks (Map.delete path))
  where
    closeLock fd = do
      result <- if deleteOnRelease
        then withCStringBytes path (c_unlock_delete fd)
        else closeFd (Fd fd) >> pure 0
      when (result < 0) (errnoIO "cannot release file lock")

withTempRootFile :: RawFilePath -> RawFilePath -> (Fd -> IO a) -> IO a
withTempRootFile path gcPath action = do
  mkdirParents (parent path)
  bracket acquire release (action . rootDescriptor)
  where
    -- A new client skips the shared GC lock only while THIS process's own
    -- collector holds it (DECISIONS.md point 3): that collector reads the shared
    -- STM announcements, so a root registered during the collection is kept.
    -- Against another process's collector the shared lock is still taken, so a
    -- new client waits for that collection — the shared lock at creation is what
    -- guarantees no temporary-root file appears after the other collector has
    -- enumerated the directory.  The temporary-root file's own exclusive flock
    -- still excludes other processes.
    acquire = withMVar tempRootLock $ \() -> modifyMVar tempRoot $ \roots ->
      case Map.lookup path roots of
        Just root -> pure (Map.insert path root { rootUsers = rootUsers root + 1 } roots, root)
        Nothing -> do
          own <- ownCollectorHolds gcPath
          root <- if own then testDelay >> openRoot else withGCReadLock gcPath openRoot
          pure (Map.insert path root roots, root)
    -- Test-only: widen the flag-check -> file-creation window of a client that
    -- skips the shared GC lock (collector-release-race.sh).  No-op unless the
    -- env var is set.  With the pre-fix release (flag and lock released WITHOUT
    -- tempRootLock) this delay lets the collector release and another process's
    -- collector enumerate before this client's file exists.  With the fix the
    -- collector's release waits for tempRootLock, which this client holds across
    -- the delay and openRoot, so the file exists before the GC lock is freed.
    testDelay = do
      delay <- lookupEnv "GOONIX_TEST_TEMPROOT_CREATE_DELAY_US"
      forM_ delay $ \value -> case reads value of
        [(micros, "")] | micros > 0 -> threadDelay micros
        _ -> pure ()
    openRoot = do
      fd <- withCStringBytes path c_lock_exclusive
      if fd >= 0 then do
        let descriptor = Fd fd
        readLock descriptor
        pure (Root descriptor [] 1 gcPath)
      else do
        Errno errno <- getErrno
        if Errno errno == eAGAIN then Files.removeLink path `catchMissing` pure () >> openRoot
          else errnoIO "cannot acquire temporary roots lock"
    release _root = withMVar tempRootLock $ \() -> modifyMVar_ tempRoot $ \roots ->
      case Map.lookup path roots of
        Nothing -> throwIO (userError "temporary root file released without an owner")
        Just current
          | rootUsers current > 1 -> pure (Map.insert path current { rootUsers = rootUsers current - 1 } roots)
          | otherwise -> do
              closeFd (rootDescriptor current)
              Files.removeLink path `catchMissing` pure ()
              withdrawRoots (rootGcPath current) path
              pure (Map.delete path roots)

data Root = Root
  { rootDescriptor :: !Fd
  , rootPaths :: ![ByteString]
  , rootUsers :: !Int
  , rootGcPath :: !RawFilePath
  }

{-# NOINLINE tempRoot #-}
tempRoot :: MVar (Map.Map RawFilePath Root)
tempRoot = unsafePerformIO (newMVar Map.empty)

{-# NOINLINE tempRootLock #-}
tempRootLock :: MVar ()
tempRootLock = unsafePerformIO (newMVar ())

-- A running collector learns of new roots from the other threads of this
-- process through shared STM state (DECISIONS.md point 3, after parity).
-- Every temporary root appended by a build or upload, and every indirect root,
-- is announced here.  The table is keyed by the store's GC-lock path, then by
-- the announcing connection's temporary-root file path, so two daemons on one
-- store keep separate tables (they exclude each other through the lock files)
-- and the collector can omit the requesting connection's own roots exactly as
-- withOtherTemporaryRoots omits its temporary-root file.  The collector re-reads
-- the other connections' announcements before each deletion and treats them as
-- roots, so an item rooted while a collection runs is kept.  A connection's
-- announcements are dropped when its temporary-root file is released, so a
-- stale announcement cannot keep a dead item alive.  This is what lets builds
-- and new clients run during a collection instead of waiting on the GC lock;
-- the lock files still exclude other daemon processes.
{-# NOINLINE rootAnnouncements #-}
rootAnnouncements :: TVar (Map.Map RawFilePath (Map.Map RawFilePath (Set.Set ByteString)))
rootAnnouncements = unsafePerformIO (newTVarIO Map.empty)

-- | Announce a newly registered root for the store named by its GC-lock path,
-- attributed to the announcing connection's temporary-root file.
announceRoot :: RawFilePath -> RawFilePath -> ByteString -> IO ()
announceRoot gcPath owner path = atomically $
  modifyTVar' rootAnnouncements $
    Map.insertWith (Map.unionWith Set.union) gcPath
      (Map.singleton owner (Set.singleton path))

-- | The roots announced for this store by connections other than the requester
-- (identified by its temporary-root file path).  Mirrors withOtherTemporaryRoots.
announcedRoots :: RawFilePath -> RawFilePath -> IO [ByteString]
announcedRoots gcPath requester = do
  table <- readTVarIO rootAnnouncements
  let owners = Map.findWithDefault Map.empty gcPath table
      others = Map.delete requester owners
  pure (Set.toAscList (Set.unions (Map.elems others)))

-- | Drop a connection's announcements when its temporary-root file is released.
withdrawRoots :: RawFilePath -> RawFilePath -> IO ()
withdrawRoots gcPath owner = atomically $
  modifyTVar' rootAnnouncements $
    Map.adjust (Map.delete owner) gcPath

-- | The GC-lock path of a store, the key of its root-announcement table and
-- the file two daemons on one store exclude each other through.
storeGcLockPathOf :: ByteString -> ByteString -> ByteString
storeGcLockPathOf _storeDir stateDir = stateDir <> "/gc.lock"

-- While THIS process's collector holds the GC lock exclusively, a new client of
-- this process may create its temporary-root file without taking the shared GC
-- lock: the collector reads the shared STM announcements, so a root registered
-- during the collection is still kept (DECISIONS.md point 3).  Against another
-- process's collector the shared lock is still required — that collector cannot
-- see our announcements, and the shared lock at creation is what guarantees no
-- temporary-root file appears after it has enumerated the directory.  The flag
-- names the GC-lock paths our own collector currently holds.
{-# NOINLINE ownCollector #-}
ownCollector :: TVar (Set.Set RawFilePath)
ownCollector = unsafePerformIO (newTVarIO Set.empty)

-- | Run an action while recording that this process's collector holds the GC
-- lock on the given path.  Cleared on release, even on exception.
withOwnCollector :: RawFilePath -> IO a -> IO a
withOwnCollector gcPath =
  bracket_ (atomically (modifyTVar' ownCollector (Set.insert gcPath)))
           (atomically (modifyTVar' ownCollector (Set.delete gcPath)))

-- | Does this process's own collector currently hold the GC lock on this path?
ownCollectorHolds :: RawFilePath -> IO Bool
ownCollectorHolds gcPath = Set.member gcPath <$> readTVarIO ownCollector

-- | Run a collection under the exclusive GC lock, with the own-collector flag
-- set.  Acquire-and-flag-set is ONE step under tempRootLock; the collection body
-- runs without tempRootLock; release of BOTH the flag and the lock is under
-- tempRootLock.
--
-- The acquire ordering matters as much as the release.  A new client checks
-- ownCollectorHolds and then creates its temporary-root file (or takes the
-- shared GC lock), all under tempRootLock (withTempRootFile).  If the collector
-- took the exclusive GC lock and only THEN set the flag, a client arriving in
-- between would see the flag unset, take tempRootLock, and block in
-- withGCReadLock on the collector's exclusive lock — while still holding
-- tempRootLock.  The collector's release then waits for tempRootLock: deadlock.
-- Acquiring the lock and setting the flag together under tempRootLock means a
-- client enters either BEFORE (flag unset; it takes the shared lock and lets go
-- of it before the collector can get the exclusive one) or AFTER (flag set; it
-- skips the shared lock).  While the flag is set, new clients skip the GC lock
-- and never block inside tempRootLock, so the collection body's brief
-- tempRootLock uses (withOtherTemporaryRoots' snapshot, appendTempRoot) are
-- safe; the collection body itself runs outside tempRootLock
-- (withTemporaryRootsExcept releases it before the action).
--
-- The release ordering closes the cross-process gap: a client that saw the flag
-- set holds tempRootLock through openRoot, so it has finished creating its file
-- before this release completes; no other process can take the GC lock and
-- enumerate temproots/ until the file exists.
--
-- The lock is only tried under tempRootLock, and waited for outside it.  The
-- holder of the lock may need tempRootLock before it lets go (its body's
-- withOtherTemporaryRoots and appendTempRoot, a verification's repair): a
-- second collector or verification of this process that waited for the lock
-- holding tempRootLock stopped the first, and every client with it.
withCollectorGCLock :: RawFilePath -> IO a -> IO a
withCollectorGCLock gcPath action = do
  mkdirParents (parent gcPath)
  bracket (acquireLocked 1000) (const releaseLocked) $ \_ -> action
  where
    acquireLocked delay = do
      acquired <- withMVar tempRootLock $ \() -> do
        held <- tryFileLock gcPath
        case held of
          Nothing -> pure False
          Just _ -> flagLocked >> pure True
      unless acquired $ do
        threadDelay delay
        acquireLocked (min 50000 (delay * 2))
    flagLocked = do
      -- Test-only: widen the acquire -> flag-set window so the deadlock ordering
      -- can be stressed (collector-acquire-race.sh).  No-op unless the env var
      -- is set.  The delay is INSIDE tempRootLock, so a new client cannot enter
      -- between the acquire and the flag-set; with the pre-fix acquire (lock
      -- taken, flag set later, both outside tempRootLock) a client could.
      flagDelay <- lookupEnv "GOONIX_TEST_COLLECTOR_FLAG_DELAY_US"
      forM_ flagDelay $ \value -> case reads value of
        [(micros, "")] | micros > 0 -> threadDelay micros
        _ -> pure ()
      atomically (modifyTVar' ownCollector (Set.insert gcPath))
    releaseLocked = withMVar tempRootLock $ \() -> uninterruptibleMask_ $ do
      atomically (modifyTVar' ownCollector (Set.delete gcPath))
      releaseFileLock gcPath False

withTemporaryRoots :: RawFilePath -> ([ByteString] -> IO a) -> IO a
withTemporaryRoots = withTemporaryRootsExcept Nothing

-- C++ GC reopens its process's temporary-root file and can take its write
-- lock.  In this threaded daemon that descriptor belongs to one connection;
-- omit only that requester, not the other clients' live roots.
withOtherTemporaryRoots :: RawFilePath -> Fd -> ([ByteString] -> IO a) -> IO a
withOtherTemporaryRoots directory requester = withTemporaryRootsExcept (Just requester) directory

withTemporaryRootsExcept :: Maybe Fd -> RawFilePath -> ([ByteString] -> IO a) -> IO a
withTemporaryRootsExcept requester directory action = do
  -- Snapshot the roots and open the external temporary-root files under
  -- tempRootLock, then RELEASE it before running the caller's action.
  -- The action used to run inside tempRootLock, so a collection (whose
  -- action is the whole deletion loop) held the lock for its entire run:
  -- every new client's withTempRootFile waited on tempRootLock and never
  -- reached the own-collector skip below it, which is why new clients got
  -- no answer for the whole collection.  The external
  -- files stay locked (read) until the action ends, so their owners still
  -- cannot append unseen roots mid-action; roots appended by THIS
  -- process's connections during the action arrive through the STM
  -- announcements (appendTempRoot announces every root), which the
  -- collector re-reads before each deletion.
  -- The files which stay locked, closed however this ends: also when a later
  -- one cannot be opened.
  locks <- newIORef []
  flip finally (readIORef locks >>= mapM_ closeFd) $ do
    roots <- withMVar tempRootLock $ \() -> do
      own <- withMVar tempRoot $ pure . Map.filterWithKey (\path _ -> (directory <> "/") `B.isPrefixOf` path)
      let retained = case requester of
            Nothing -> own
            Just fd -> Map.filter ((/= fd) . rootDescriptor) own
      readRoots locks own retained
    action roots
  where
    readRoots locks own retained = do
      entries <- directoryEntries directory
      let external = [file | file <- entries, not (Map.member (directory <> "/" <> file) own)]
      foldM (readOne locks) (concatMap rootPaths (Map.elems retained)) external
    readOne locks roots file = mask_ $ do
      let path = directory <> "/" <> file
      fd <- withCStringBytes path (\p -> c_lock_shared p 0)
      if fd < 0 then do
        Errno errno <- getErrno
        if Errno errno == eNOENT then pure roots
          else errnoIO "cannot open temporary roots file"
      else do
        result <- c_lock_nonblocking fd 1
        if result == 0 then do
          flip finally (closeFd (Fd fd)) $ do
            Files.removeLink path `catchMissing` pure ()
            _ <- fdWrite (Fd fd) "d"
            pure roots
        else do
          modifyIORef' locks (Fd fd :)
          readLock (Fd fd)
          temporary <- readTemporaryRootFile (Fd fd)
          pure (roots ++ temporary)

readTemporaryRootFile :: Fd -> IO [ByteString]
readTemporaryRootFile (Fd fd) = allocaBytes size $ \buffer -> do
  -- A chunk is copied out of the buffer while the buffer is still allocated:
  -- after that the collector may give its memory to somebody else, and the
  -- names read would not be those of the file.
  let readChunks offset acc = do
        count <- c_read fd buffer (fromIntegral size) offset
        if count < 0 then errnoIO "cannot read temporary roots file"
          else if count == 0 then pure (filter (not . B.null) (B.split 0 (B.concat (reverse acc))))
            else do
              bytes <- B.packCStringLen (castPtr buffer, count)
              readChunks (offset + fromIntegral count) (bytes : acc)
  readChunks 0 []
  where
    size = 65536 :: Int

appendTempRoot :: Fd -> RawFilePath -> IO ()
readLock :: Fd -> IO ()
readLock (Fd fd) = checkIO "cannot acquire temporary roots read lock" (c_lock_upgrade fd 0)

appendTempRoot fd path = withMVar tempRootLock $ \() -> do
  found <- modifyMVar tempRoot $ \roots ->
    case [(name, root) | (name, root) <- Map.toList roots, rootDescriptor root == fd] of
      [] -> pure (roots, Nothing)
      (name, root):_ -> pure (Map.insert name root { rootPaths = path : rootPaths root } roots, Just (rootGcPath root, name))
  case found of
    Nothing -> throwIO (userError "cannot append to an unowned temporary roots file")
    Just (gcPath, owner) -> announceRoot gcPath owner path
  checkIO "cannot upgrade temporary roots lock" (c_lock_upgrade (case fd of Fd raw -> raw) 1)
  result <- B.useAsCStringLen (path <> "\0") $ \(bytes, len) -> c_write_at_end (case fd of Fd raw -> raw) (castPtr bytes) (fromIntegral len)
  when (result < 0) (errnoIO "cannot write temporary root")
  checkIO "cannot downgrade temporary roots lock" (c_lock_upgrade (case fd of Fd raw -> raw) 0)

foreign import ccall safe "pread"
  c_read :: CInt -> Ptr () -> Word64 -> Word64 -> IO Int

-- | Serialises the dedup shim's lstat(link_path) -> link(link_path, temp)
-- sequence against the collector's unused-links pass (removeUnusedLinks).
-- C++ gets this from the shared GC lock every writer takes before
-- optimisePath runs; Haskell writers do not take that lock (point 3 lets
-- them run during a collection), so the exclusion is this gate, taken for
-- the whole FFI call by deduplicateTree and per entry by the links pass.
-- The gate is process-wide; another daemon process's dedup during our
-- collector's links pass has the same narrow window C++ has (its pass runs
-- after the GC lock is dropped, gc.cc:790-798).
{-# NOINLINE dedupGate #-}
dedupGate :: MVar ()
dedupGate = unsafePerformIO (newMVar ())

-- | A name in STORE beside PATH, as long as its own, for an item on the way
-- there or away from it.  PURPOSE tells the names apart.
besidePath :: RawFilePath -> ByteString -> RawFilePath -> RawFilePath
besidePath store purpose path =
  let prefix = store <> "/"
      name = B.drop (B.length prefix + 32) path
      digest = encodeBase32 (hashBytes SHA256 (purpose <> ":" <> path))
  in prefix <> B.take 32 digest <> name

-- | Put the item at FRESH where PATH is, as C++ replaceValidPath (build.cc),
-- and return where the item that was at PATH is now, when there was one.
-- Where the system can exchange two names, PATH is there throughout; else the
-- old item is moved to ASIDE first, and back when the new one cannot take its
-- place.  All three are in one directory, which is writable.
putInPlace :: RawFilePath -> RawFilePath -> RawFilePath -> IO (Maybe RawFilePath)
putInPlace fresh path aside = do
  present <- pathExists path
  if not present then Files.rename fresh path >> pure Nothing else do
    exchanged <- exchangePaths fresh path
    if exchanged then pure (Just fresh) else do
      deleteTree aside
      Files.rename path aside
      moved <- try (Files.rename fresh path)
      case moved of
        Right () -> pure (Just aside)
        Left (failure :: IOException) -> do
          Files.rename aside path `onException` ioError (userError
            ("cannot put the new `" ++ C.unpack path ++ "' in place (" ++ show failure
             ++ ") and cannot move the old one back; it is at `" ++ C.unpack aside ++ "'"))
          ioError (userError ("cannot put the new `" ++ C.unpack path ++ "' in place ("
                              ++ show failure ++ "); the old one is kept"))

-- | Undo 'putInPlace', which returned OLD.
takeBack :: RawFilePath -> RawFilePath -> Maybe RawFilePath -> IO ()
takeBack fresh path old = case old of
  Nothing -> Files.rename path fresh
  Just place | place == fresh -> do
    exchanged <- exchangePaths fresh path
    unless exchanged $ ioError (userError ("cannot move `" ++ C.unpack fresh ++ "' back"))
  Just place -> Files.rename path fresh >> Files.rename place path

exchangePaths :: RawFilePath -> RawFilePath -> IO Bool
exchangePaths first second =
  withCStringBytes first $ \first' -> withCStringBytes second $ \second' -> do
    result <- c_exchange first' second'
    when (result < 0) (errnoIO ("cannot exchange `" ++ C.unpack first ++ "' and `" ++ C.unpack second ++ "'"))
    pure (result == 0)

-- | Before TREE, which was just made, is deduplicated in STORE: remove the
-- links of .links that its files would be replaced by although they no longer
-- hold what their name says, as those of a damaged item do.
dropDamagedLinks :: RawFilePath -> RawFilePath -> IO ()
dropDamagedLinks store = walk
  where
    walk p = do
      look <- Plain.lookAt p
      case look of
        Plain.TranslatorNode _ ->
          reject ("there is a translator on `" ++ C.unpack p ++ "'")
        _ -> pure ()
      if Plain.isDirectory look
        then directoryEntries p >>= mapM_ (\entry -> walk (p <> "/" <> entry))
        else when (looksDeduplicated look) $ do
          digest <- contentName p
          let link = store <> "/.links/" <> digest
          existing <- Plain.lookAt link
          case existing of
            Plain.NoNode -> pure ()
            _ -> do
              actual <- contentName link
              unless (actual == digest) $ Files.removeLink link

-- | The files that are deduplicated, and the name of one in .links.
looksDeduplicated :: Plain.NodeLook -> Bool
looksDeduplicated look = case look of
  Plain.PlainNode status ->
    Plain.isRegularFile look && Plain.plainSize status >= 8192
    && Plain.plainMode status .&. 0o200 == 0
  _ -> False

contentName :: RawFilePath -> IO ByteString
contentName path = encodeBase32 . hashDigest <$> hashNar path

deduplicateTree :: RawFilePath -> RawFilePath -> IO ()
deduplicateTree store path = do
  unless (store == path) $ do
    mkdirParents (store <> "/.links")
    walk path
  where
    walk p = do
      look <- Plain.lookAt p
      case look of
        Plain.TranslatorNode _ ->
          reject ("there is a translator on `" ++ C.unpack p ++ "'")
        _ -> pure ()
      if Plain.isDirectory look
        then directoryEntries p >>= mapM_ (\entry -> walk (p <> "/" <> entry))
        else when (looksDeduplicated look) $ do
          digest <- contentName p
          let linkPath = store <> "/.links/" <> digest
              temporary = store <> "/.tmp-goonix-dedup"
              -- The C shim appends a "-<pid>-<attempt>" suffix to the temp path.
              -- Reserve room for it: a CString buffer sized only strlen+1 (as
              -- B.useAsCString allocates) would be overflowed by the suffix,
              -- corrupting adjacent heap (the CI evacuate segfault).  Allocate
              -- the prefix plus 32 bytes for the suffix and pass the capacity.
              tempCap = B.length temporary + 32
          withMVar dedupGate $ \() ->
            withCStringBytes p $ \p' -> withCStringBytes linkPath $ \link' ->
            allocaBytes tempCap $ \temp' -> do
              B.useAsCStringLen temporary $ \(src, len) ->
                copyBytes temp' (castPtr src) len
              pokeByteOff temp' (B.length temporary) (0 :: Word8)
              mask_ $ do
                result <- c_dedup_link p' link' temp' (fromIntegral tempCap)
                when (result < 0) (errnoIO "cannot deduplicate store file")
                -- A rename changed the containing directory's timestamp.
                -- Restore it inside an item, never on the store itself.
                when (result == 2 && parent p /= store) $
                  withCStringBytes (parent p) $ \dir -> do
                    restored <- c_restore_mtime dir 1
                    when (restored < 0) (errnoIO "cannot restore store directory timestamp")

-- | A process-wide counter for temporary names.  The daemon serves every client
-- in a THREAD of one process (Server.hs forkFinally handleClient), so getpid()
-- alone does not distinguish callers: two clients adding the same indirect root
-- shared one fixed ".tmp-goonix" name and one of them failed with EEXIST on
-- symlink(), or lost its temp to the other's removeLink, or its rename() found
-- ENOENT.  C++ forks a process per client and uses link.tmp-<pid>-<rand>
-- (gc.cc makeSymlink); the pid plus this counter gives the same uniqueness
-- inside one process.
{-# NOINLINE symlinkTempCounter #-}
symlinkTempCounter :: TVar Word64
symlinkTempCounter = unsafePerformIO (newTVarIO 0)

nextSymlinkTempSuffix :: IO Word64
nextSymlinkTempSuffix = atomically $ do
  n <- readTVar symlinkTempCounter
  writeTVar symlinkTempCounter (n + 1)
  pure (n + 1)

makeSymlinkAtomic :: RawFilePath -> RawFilePath -> IO ()
makeSymlinkAtomic target link = do
  mkdirParents (parent link)
  pid <- getProcessID
  let attempt :: Int -> IO ()
      attempt n = do
        suffix <- nextSymlinkTempSuffix
        let temporary = link <> ".tmp-" <> C.pack (show pid) <> "-" <> C.pack (show suffix)
        created <- withCStringBytes target $ \target' ->
          withCStringBytes temporary $ \temporary' -> c_make_symlink target' temporary'
        if created < 0
          then do
            errno <- getErrno
            -- Someone else holds this name: take a fresh one.  Never remove a
            -- temp we did not create - it may belong to another thread.
            if errno == eEXIST && n < 100
              then attempt (n + 1)
              else errnoIO "cannot create symbolic link"
          else do
            renamed <- withCStringBytes temporary $ \from ->
              withCStringBytes link $ \to -> c_rename from to
            when (renamed < 0) $ do
              -- Read errno NOW: the cleanup below is another syscall and would
              -- overwrite it, so the message could report the unlink's errno
              -- (e.g. ENOENT) instead of the rename's.
              Errno number <- getErrno
              Files.removeLink temporary `catchMissing` pure ()
              ioError (userError ("cannot rename symbolic link: errno=" ++ show number))
  attempt 0

mkdirParents :: RawFilePath -> IO ()
mkdirParents path = withCStringBytes path $ \path' -> checkIO "cannot create directories" (c_mkdir_parents path' 0o755)

-- | Take the set-id and write-by-others bits from the directory PATH and what
-- is in it, C++ secureFilePerms.  A file with a name elsewhere too that is not
-- the user BUILDER's stays as it is.
secureKeptTree :: RawFilePath -> Maybe Word32 -> IO ()
secureKeptTree path builder = keepTree path builder False 0 0

-- | Give the directory PATH and what is in it to OWNER and GROUP (-1 leaves
-- it), with the exception of 'secureKeptTree'.
giveKeptTree :: RawFilePath -> Maybe Word32 -> UserID -> GroupID -> IO ()
giveKeptTree path builder = keepTree path builder True

keepTree :: RawFilePath -> Maybe Word32 -> Bool -> UserID -> GroupID -> IO ()
keepTree path builder owning owner group = withCStringBytes path $ \path' -> do
  done <- c_keep_tree path' (maybe (-1) fromIntegral builder) (if owning then 1 else 0) owner group
  when (done < 0) $ errnoIO ("cannot keep `" ++ C.unpack path ++ "'")

deleteTree :: RawFilePath -> IO ()
deleteTree path = () <$ deleteTreeCounted 0 path

-- | Remove what is at PATH, as C++ deletePath does, and count the freed bytes
-- as C++ _deletePathAt does (nix/libutil/util.cc): every file, directories
-- apart, whose link count is at most 'threshold' at unlink time contributes
-- its st_size.  Directories contribute 0 (C++ counts a moved directory's
-- narSize separately, as bytesInvalidated).  Nothing there is no error.
--
-- The walk is in C (cbits/files.c): every name is looked up in an open
-- directory and no symbolic link is followed.  Files are never chmod'ed: a
-- store file is often deduplicated, sharing one inode with other store paths,
-- and a mode set through one of them is the mode of all (a sandbox exec of the
-- same file failed with EACCES while the collector removed another link).
-- Removing a name needs the directory writable, which for PATH's own the
-- counted section provides that every writer of the store shares: a mode of
-- its own, put back as found, raced with the other writers.
deleteTreeCounted :: Word64 -> RawFilePath -> IO Word64
deleteTreeCounted threshold path = do
  -- Asked in C, not by fileExist: a symlink to another store path is dangling
  -- outside the private sandbox root, but its directory entry still has to go,
  -- and on the Hurd even lstat starts a passive translator.
  kind <- nodeKind path
  case kind of
    0 -> pure 0
    1 -> delete
    _ -> withWritableDirectory (parent path) delete
  where
    delete = alloca $ \freed -> do
      poke freed 0
      withCStringBytes path $ \path' -> do
        done <- c_delete_tree path' threshold freed
        when (done < 0) $ do
          failure <- getErrno
          when (failure == eBUSY) $ ioError (userError ("cannot delete `" ++ C.unpack path
            ++ "': a file system is mounted in it (on the Hurd, a directory has a translator) or it is busy; what is left stays"))
          errnoIO ("cannot delete `" ++ C.unpack path ++ "'")
      peek freed

-- | Let the daemon write the directory PATH, so that it can be moved.
makeWritable :: RawFilePath -> IO ()
makeWritable path = withCStringBytes path $ \path' -> do
  done <- c_make_writable path'
  when (done < 0) $ errnoIO ("cannot make `" ++ C.unpack path ++ "' writable")

-- | What is at PATH: 0 nothing, 1 a directory, 2 anything else.
nodeKind :: RawFilePath -> IO CInt
nodeKind path = withCStringBytes path $ \path' -> do
  kind <- c_node_kind path'
  when (kind < 0) $ errnoIO ("cannot look at `" ++ C.unpack path ++ "'")
  pure kind

-- | C++ LocalStore::removeUnusedLinks (nix/libstore/gc.cc:587): unlink
-- every .links entry whose link count is 1, and every entry below
-- deduplicationMinSize (8192) whatever its link count, counting st_size
-- per unlink.  Returns the counted bytes.  Each entry's stat+unlink runs
-- under dedupGate so an in-process deduplicateTree cannot see the entry
-- vanish between its lstat and its link (see dedupGate).  The caller holds
-- the collector's exclusive GC lock, as for the deletions themselves.
removeUnusedLinks :: RawFilePath -> IO Word64
removeUnusedLinks store = do
  let dir = store <> "/.links"
  exists <- pathExists dir
  if not exists then pure 0 else do
    entries <- directoryEntries dir
    foldM step (0 :: Word64) entries
  where
    step acc name = do
      let path = store <> "/.links/" <> name
      counted <- withMVar dedupGate $ \() -> do
        result <- try (Files.getSymbolicLinkStatus path)
        case result of
          Left error' | isDoesNotExistError error' -> pure 0
                      | otherwise -> throwIO (error' :: IOException)
          Right status
            | Files.linkCount status /= 1
              && Files.fileSize status >= 8192 -> pure 0
            | otherwise -> do
                withWritableDirectory (store <> "/.links") (Files.removeLink path)
                pure (fromIntegral (Files.fileSize status))
      pure (acc + counted)

directoryEntries :: RawFilePath -> IO [RawFilePath]
directoryEntries path = bracket (Dir.openDirStream path) Dir.closeDirStream $ \stream -> do
  let loop acc = do
        entry <- Dir.readDirStream stream
        if B.null entry then pure (reverse acc)
          else if entry == "." || entry == ".." then loop acc else loop (entry:acc)
  loop []

parent :: RawFilePath -> RawFilePath
parent path = case B.breakEnd (== 47) path of
  ("", _) -> "."
  (directory, _) -> if directory == "/" then "/" else B.init directory

catchMissing :: IO a -> IO a -> IO a
catchMissing action fallback = do
  result <- try action
  case result of
    Right value -> pure value
    Left error' | isDoesNotExistError error' -> fallback
                | otherwise -> throwIO (error' :: IOException)

withCStringBytes :: RawFilePath -> (CString -> IO a) -> IO a
withCStringBytes = B.useAsCString

castBytes :: Ptr a -> Ptr ()
castBytes = castPtr

checkIO :: String -> IO CInt -> IO ()
checkIO message action = do
  result <- action
  when (result < 0) (errnoIO message)

errnoIO :: String -> IO a
errnoIO message = do
  Errno number <- getErrno
  ioError (ownFailure number (message ++ ": errno=" ++ show number))
