{-# LANGUAGE GHC2024 #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE StrictData #-}

module Goonix.Store.Server
  ( serve
  , serveSocket
  , serveListener
  , idleLimitSeconds
  , openListener
  , activationSockets
  , prepareStore
  , repairDatabase
  , Lifecycle
  , newLifecycle
  , requestStop
  , connectedClients
  , handleConnection
  , ServerConfig (..)
  , defaultConfig
  , readExactly
  , writeFrame
  ) where

import Control.Concurrent (forkFinally, forkIO, getNumCapabilities, killThread, myThreadId, throwTo, yield)
import Control.Concurrent.STM (STM, TVar, atomically, check, modifyTVar', newTVarIO, orElse, readTVar, readTVarIO, registerDelay, writeTVar)
import Control.Exception (Exception (displayException), Handler (..), IOException, SomeAsyncException, SomeException, bracket, bracket_, catch, catches, finally, fromException, handle, throwIO, toException, try)
import Control.Monad (forM_, unless, when)
import Data.Bits ((.&.))
import Data.Either (isRight)
import Data.ByteString (ByteString)
import qualified Data.ByteString as B
import qualified Data.ByteString.Internal as BI
import qualified Data.ByteString.Unsafe as BU
import qualified Data.ByteString.Char8 as C
import Data.IORef (IORef, newIORef, readIORef, writeIORef, modifyIORef')
import Data.Maybe (isJust)
import qualified Data.Map.Strict as Map
import Data.Containers.ListUtils (nubOrd)
import Data.Word (Word32, Word64, Word8)
import Foreign.C.Error (Errno, errnoToIOError, getErrno)
import Foreign.C.String (CString)
import Foreign.C.Types (CInt (..))
import Foreign.Marshal.Utils (copyBytes)
import Foreign.Ptr (Ptr, castPtr, plusPtr)
import GHC.Clock (getMonotonicTimeNSec)
import GHC.IO.Exception (IOException (ioe_description))
import Goonix.Store.GuixProgram (absPath, canonPath)
import Goonix.Store.Database (DatabaseBusy (..), Value (Bytes), Waiter (..), endDatabaseWaits, setBackFromWal, walLocksOut, withWaiter)
import Goonix.Store.Base32 (encodeBase16)
import Goonix.Store.Config (ServerConfig (..), defaultConfig)
import Goonix.Failure (failureText, logLine)
import Goonix.Store.Open (readPlainFile)
import qualified Goonix.Store.Plain as Plain
import Goonix.Store.ReadOnly
import Goonix.Store.Settings
import Goonix.Store.Socket
import Goonix.Store.Substitute (substitutablePaths, substitutableInfo, substitutableInfos)
import Goonix.Store.Archive (exportPathTo, importPathsFrom)
import Goonix.Build.Engine (BuildMode (..), BuildTrace (..), Held (..), buildThings, buildThingsWithCancel, ensureStorePath, repairBySubstitute)
import Goonix.Build.Users (loadUserPool, userCapacity)
import Goonix.Build.Shared (Shared, goalWorkers, newShared, newSharedWithDefault)
import Goonix.Store.Hash (algorithmFromName, Hash (..), HashAlgorithm (..))
import Goonix.Store.Wire
import Goonix.Store.Writing
import qualified Goonix.Store.Collector as Collector
import Goonix.Store.Path (validateStoreName)
import Goonix.Store.Ca (assertNotReserved, isReservedStorePath)
import Goonix.Store.CaStore (initCaRecords, realisedOutputPath, Selection (..), queryGoonixBuildGraphWithLog, goonixRecordFields)
import Goonix.Store.Derivation (parseDerivation)
import Goonix.Store.Records (queryRecords)
import System.Posix.Env.ByteString (getEnv)
import Goonix.Store.Files (withTempRootFile, withGCReadLock, withCollectorGCLock, withOtherTemporaryRoots, appendTempRoot, mkdirParents, directoryEntries, deduplicateTree, withPathLock, withGCLock, tryFileLock)
import System.FilePath (takeDirectory)
import System.Posix.IO (closeFd, dup, stdError)
import System.Posix.Resource (Resource (ResourceOpenFiles), ResourceLimit (ResourceLimit), getResourceLimit, softLimit)
import qualified System.Posix.Directory.ByteString as Directory
import qualified System.Posix.Files.ByteString as Files
import System.Posix.User (getUserEntryForID, getUserEntryForName, userID, userName, getGroupEntryForName, groupID)
import System.Posix.Process (getProcessID)
import System.Posix.Types (Fd (..), UserID)
import System.Posix.User (getEffectiveUserID, getRealUserID)
import System.IO.Error (isAlreadyExistsError, isDoesNotExistError)
import System.Timeout (timeout)

-- | What the accept loops and the connections of one daemon process share so
-- that the daemon can stop in an orderly way.
--
-- The C++ daemon gives each client a process of its own, in a session of its
-- own, and installs its termination-signal handler in each such process
-- (nix-daemon.cc, processConnection); the listening process keeps the
-- default action and dies at once on SIGTERM, while the per-client
-- processes are never signalled and serve their clients to the end.  Here
-- every client is a thread of the one process that listens, so a stop
-- request cannot both end the process and keep serving.  The divergence,
-- chosen deliberately: stop accepting, and serve each client until it
-- disconnects or has had no work for 'idleLimitSeconds' without a break
-- (goal workers finish theirs).  Waiting for every client to disconnect of
-- its own accord is not an option: a container shell (a browser sandbox)
-- holds its connection indefinitely with nothing in flight, and a stop that
-- waits for it never completes -- the daemon then refuses new clients
-- forever without ever exiting.  Closing a session as soon as it is idle is
-- none either: a client between two requests, `guix build' after its build
-- for one, would be cut off.  A client whose connection is closed sees a
-- clean end-of-file and can reconnect; a current operation, result
-- included, is never interrupted.
data Lifecycle = Lifecycle
  { lifecycleStopping :: !(TVar Bool)
  , lifecycleSessions :: !(TVar (Map.Map Integer Session))
  -- ^ The connected clients, by session number.
  , lifecycleNextSession :: !(TVar Integer)
  }

-- | One connected client.
--
-- The C++ daemon has a process per session.  `guix processes' finds those
-- processes in /proc: the client's PID is the second argument of each, the
-- lock files of its builds are among its open files, its builders among its
-- children.  The sessions of this daemon are threads of one process, with
-- one PID, one table of open files and one set of children, so the daemon
-- keeps the same facts itself and gives them to a client that asks
-- (operation 85, 'sessionReport').
data Session = Session
  { sessionNumber :: !Integer
  -- ^ Tells the sessions of this process apart; never used twice.  The
  -- session's file of temporary roots is named after it.
  , sessionClient :: !Int
  -- ^ The PID of the client, from the socket's peer credentials; 0 when
  -- the socket has none (TCP).
  , sessionHeld :: !(TVar (Map.Map Held Int))
  -- ^ What the engine holds for this session now, each with the number of
  -- times it is held.
  , sessionBusy :: !(TVar Int)
  -- ^ Operations this session is executing now: incremented for the whole
  -- of one request/response turn (dispatch and its result), so zero means
  -- the session thread is blocked waiting for the client's next request.
  -- Together with 'sessionHeld' this is what "this session holds no work"
  -- means at shutdown.
  , sessionChanged :: !(TVar Word64)
  -- ^ When 'sessionBusy' or 'sessionHeld' last changed, on the monotonic
  -- clock in nanoseconds; when the client connected, if neither has.
  , sessionSocket :: !Socket
  -- ^ The client's socket, kept so that a stop can shut an idle session
  -- down (see 'drainSessions'); only the session's own thread closes it.
  , sessionOthers :: !(TVar (Map.Map Integer Session))
  -- ^ The table this session is in.
  }

newLifecycle :: IO Lifecycle
newLifecycle = Lifecycle <$> newTVarIO False <*> newTVarIO Map.empty <*> newTVarIO 1

-- | Ask the daemon to stop.  Returns whether this call was the first to ask.
requestStop :: Lifecycle -> IO Bool
requestStop lifecycle = do
  endDatabaseWaits
  atomically $ do
    stopping <- readTVar (lifecycleStopping lifecycle)
    writeTVar (lifecycleStopping lifecycle) True
    pure (not stopping)

-- | The PIDs of the clients connected now, one per session.
connectedClients :: Lifecycle -> IO [Int]
connectedClients lifecycle = map sessionClient . Map.elems <$> readTVarIO (lifecycleSessions lifecycle)

-- | Enter a client that has just been accepted into the table.
openSession :: Lifecycle -> Socket -> IO Session
openSession lifecycle client = do
  pid <- maybe 0 fromIntegral <$> peerPid client
  held <- newTVarIO Map.empty
  busy <- newTVarIO 0
  changed <- getMonotonicTimeNSec >>= newTVarIO
  atomically $ do
    number <- readTVar (lifecycleNextSession lifecycle)
    writeTVar (lifecycleNextSession lifecycle) (number + 1)
    let session = Session number pid held busy changed client (lifecycleSessions lifecycle)
    modifyTVar' (lifecycleSessions lifecycle) (Map.insert number session)
    pure session

closeSession :: Session -> IO ()
closeSession session = atomically $
  modifyTVar' (sessionOthers session) (Map.delete (sessionNumber session))

-- | Adjust a session's in-flight operation count (see 'sessionBusy').
adjustBusy :: Session -> Int -> IO ()
adjustBusy session delta = changing session $
  modifyTVar' (sessionBusy session) (max 0 . (+ delta))

-- | Change what a session is doing, and note when.
changing :: Session -> STM () -> IO ()
changing session change = do
  now <- getMonotonicTimeNSec
  atomically $ change >> writeTVar (sessionChanged session) now

-- | Run an action with something on the session's record.
holding :: Session -> Held -> IO a -> IO a
holding session held = bracket_ (count 1) (count (-1))
  where
    count change = changing session $ modifyTVar' (sessionHeld session) $ Map.alter
      (\current -> case maybe 0 id current + change of
        0 -> Nothing
        times -> Just (times :: Int)) held

-- | The answer to operation 85: what `guix processes' prints of this
-- daemon's sessions, as a list of strings.  First the version of this
-- layout and the PID of the daemon.  Then, for each session other than the
-- asking one, in the order of their numbers: the session's number, the PID
-- of its client, the number of its lock files followed by their names, and
-- the number of its child processes followed by their PIDs.  Numbers are in
-- decimal.
--
-- The lock files go to a trusted client only.  `guix processes' reads them
-- from the open files of the C++ session processes, which /proc shows to
-- root and to the user the daemon runs as: the same clients.
sessionReport :: Session -> Bool -> IO [ByteString]
sessionReport asking withLocks = do
  pid <- getProcessID
  sessions <- atomically $ do
    others <- Map.elems . Map.delete (sessionNumber asking) <$> readTVar (sessionOthers asking)
    mapM (\session -> (,) session . Map.keys <$> readTVar (sessionHeld session)) others
  pure ("1" : number pid : concatMap row sessions)
  where
    number value = C.pack (show (toInteger value))
    row (session, held) =
      let locks = if withLocks then [path | HeldLock path <- held] else []
          children = [child | HeldChild child <- held]
      in [number (sessionNumber session), number (sessionClient session), number (length locks)]
           ++ locks ++ (number (length children) : map number children)

serve :: ServerConfig -> Lifecycle -> IO ()
serve config lifecycle =
  -- C++ listening_sockets with no options uses settings.nixDaemonSocketFile,
  -- derived from nixStateDir (guix-daemon.cc:396, globals.cc:68).  The
  -- client's GUIX_DAEMON_SOCKET must not redirect this daemon elsewhere.
  serveSocket config lifecycle (configStateDirectory config <> "/daemon-socket/socket")

serveSocket :: ServerConfig -> Lifecycle -> ByteString -> IO ()
serveSocket config lifecycle path = do
  listener <- openListener path
  serveListener config lifecycle listener

-- | Serve the clients of one listening socket.  Returns once the daemon has
-- been asked to stop and has nothing left to do: the socket is closed, every
-- client has disconnected or been without work for 'idleLimitSeconds' and
-- had its connection closed, every session has left the table, and no build a
-- departed client left behind is still being cleaned up (see
-- 'drainSessions').
serveListener :: ServerConfig -> Lifecycle -> Socket -> IO ()
serveListener config lifecycle listener = do
  initialiseState config
  users <- loadUserPool (configStateDirectory config) (setting "build-users-group" "" (configDefaultSettings config))
  -- Without an explicit limit each request gets one job of its own.
  -- If every user has been retired let one job report the exhaustion
  -- through acquireUser instead of leaving all requests queued forever.
  let defaults = configDefaultSettings config
  shared <- if Map.member "build-max-jobs" (values defaults)
    then newShared (settingInt "build-max-jobs" 1 defaults)
    else do
      caps <- getNumCapabilities
      newSharedWithDefault $ case users of
        Nothing -> pure caps
        Just pool -> max 1 . min caps <$> userCapacity pool
  let sharedConfig = config { configBuildUsers = users, configSharedScheduler = Just shared }
  -- Whether it has been said that clients have to wait, and still holds.
  failing <- newIORef False
  (room, limit) <- clientRoom
  let stopping = readTVar (lifecycleStopping lifecycle) >>= check
      sayFailure failure = logLine (C.pack ("guix-daemon: " ++ failure))
      sayFull = sayFailure (show room ++ " clients are served, as many as the limit of "
        ++ show limit ++ " open files leaves room for: the next ones wait")
      hasRoom = readTVar (lifecycleSessions lifecycle) >>= check . (< room) . Map.size
      accept = do
        free <- waitForRoom failing sayFull hasRoom stopping listener
        next <- if free then acceptSocketUnless failing sayFailure stopping listener else pure Nothing
        case next of
          Nothing -> pure ()
          Just client -> do
            -- Entered here, not in the client's thread: once this loop has
            -- returned, no client is still on its way into the table.
            session <- openSession lifecycle client
            -- The session leaves the table before the socket is closed: a
            -- client that has seen the end of its connection is no longer
            -- reported.  `guix processes' asks on a connection of its own
            -- and waits for that end before it looks again.
            _ <- forkFinally (handleClient sharedConfig session client)
              (const (closeSession session `finally` closeSocket client))
            accept
  accept
  -- Later clients are refused, as they are once the C++ listening process is
  -- gone.  The socket file stays, as it does there.
  closeSocket listener
  drainSessions lifecycle shared

-- | How many clients at once leave descriptors for their work, and the limit
-- of open files which this comes from.  A client takes four while it only
-- waits: its socket, its temporary roots, the database and the database's log.
-- An eighth of the limit, at least 24, stays for what builds, substitutions
-- and collections open.
clientRoom :: IO (Int, Integer)
clientRoom = do
  limits <- getResourceLimit ResourceOpenFiles
  -- The lowest number which is free: how many are open now.
  taken <- bracket (dup stdError) closeFd (pure . toInteger)
  pure $ case softLimit limits of
    ResourceLimit limit ->
      (fromInteger (max 1 ((limit - taken - max 24 (limit `quot` 8)) `quot` 4)), limit)
    _ -> (maxBound, 0)

-- | Wait until there is room for another client; False when the daemon is to
-- stop instead.  A C++ daemon has a process for each client, and this one has
-- one limit of open files for all: a client which would take the descriptors
-- of the others' work waits.  That one waits is said once, until nobody does.
waitForRoom :: IORef Bool -> IO () -> STM () -> STM () -> Socket -> IO Bool
waitForRoom said sayFull hasRoom stopping listener = do
  free <- atomically ((True <$ hasRoom) `orElse` pure False)
  if free then pure True else do
    (arrival, forget) <- awaitClient listener
    first <- atomically ((Just False <$ stopping) `orElse` (Just True <$ hasRoom)
                          `orElse` (Nothing <$ arrival)) `finally` forget
    case first of
      Just room -> pure room
      Nothing -> do
        told <- readIORef said
        unless told $ sayFull >> writeIORef said True
        atomically ((False <$ stopping) `orElse` (True <$ hasRoom))

-- | How long a session without work is kept once the daemon was asked to
-- stop, counted from the end of its last work, before or after the request.
idleLimitSeconds :: Int
idleLimitSeconds = 30

-- | Wait for an orderly stop to complete: no session still has work in
-- flight, no daemon-owned goal worker is still running, and every session
-- has left the table (so its temporary roots, store handle and socket
-- have been cleaned up by its own thread).
--
-- A session is busy while it executes an operation ('sessionBusy') or
-- holds locks or children ('sessionHeld'); a build in flight inside a
-- goal worker is busy work even when its starter has gone.  A session that
-- has been neither for 'idleLimitSeconds' without a break is shut down --
-- its blocked read wakes with end-of-file, its cleanups run, and it leaves
-- the table -- rather than waited on: it may be a container shell that will
-- never disconnect on its own, and a stop that waits for it would never
-- complete.  A client which keeps asking is served to the end.  The wait is
-- for a change of the sessions or for the time of the next one which is due.
-- The snapshot and the shutdown are not atomic together: a session that
-- starts an operation in between has that turn fail with a broken
-- connection on a daemon that is stopping anyway; its locks and children are
-- released by the same cleanups, and any goal it started outlives it in its
-- worker, which this wait still covers.
drainSessions :: Lifecycle -> Shared -> IO ()
drainSessions lifecycle shared = go
  where
    limit = fromIntegral idleLimitSeconds * 1000000000 :: Word64
    go = do
      now <- getMonotonicTimeNSec
      (settled, idle, before) <- atomically observe
      let ends = [(changed + limit, socket) | (changed, socket) <- idle]
          later = [end - now | (end, _) <- ends, end > now]
      forM_ [socket | (end, socket) <- ends, end <= now] shutdownSocket
      unless settled $ do
        timer <- traverse (\wait -> registerDelay (fromIntegral (wait `div` 1000) + 1))
                          (if null later then Nothing else Just (minimum later))
        atomically $ do
          (_, _, current) <- observe
          due <- maybe (pure False) readTVar timer
          check (due || current /= before)
        go
    observe = do
      sessions <- readTVar (lifecycleSessions lifecycle)
      workers <- goalWorkers shared
      rows <- mapM (\session -> (,,,)
                    <$> readTVar (sessionBusy session)
                    <*> readTVar (sessionHeld session)
                    <*> readTVar (sessionChanged session)
                    <*> pure session)
                (Map.elems sessions)
      let idle = [(changed, sessionSocket session)
                  | (busy, held, changed, session) <- rows, busy == 0, Map.null held]
          token = (workers, [(sessionNumber session, busy, Map.size held)
                              | (busy, held, _, session) <- rows])
      pure (Map.null sessions && workers == 0, idle, token)

-- | The first two steps of the C++ LocalStore constructor
-- (local-store.cc:72-73), which every other one follows: create the store
-- directory, then ensureStoreWritable (local-store.cc:313-337).  When the
-- store is on a read-only mount, as Guix System and NixOS mount it, a root
-- daemon remounts it writable in a mount namespace of its own, and a daemon
-- that is not root fails with C++'s message.  C++ takes these steps in each
-- connection's process, before anything there writes to the store; this
-- daemon takes them once, at start-up, before it opens a socket or starts a
-- helper, and goonix_make_store_writable (cbits/sockets.c) then starts the
-- daemon again so that all of its threads and children are in that
-- namespace.  The messages are C++'s, as StoreError.
prepareStore :: ByteString -> IO ()
prepareStore store = do
  mkdirParents store
  result <- B.useAsCString store c_make_store_writable
  errno <- getErrno
  let failed message = throwIO (storeError (message ++ ": " ++ describe errno))
  case result of
    0 -> pure ()
    1 -> throwIO (storeError ("'" ++ C.unpack store ++ "' is read-only; make sure to mount it read-write for proper guix-daemon operation"))
    -1 -> failed "getting info about the store mount point"
    -2 -> failed "setting up a private mount namespace"
    -3 -> failed ("remounting " ++ C.unpack store ++ " writable")
    _ -> failed "executing the daemon again in its private mount namespace"
  checkStoreNotSymlink store
  where
    describe :: Errno -> String
    describe errno = ioe_description (errnoToIOError "" errno Nothing Nothing)

foreign import ccall unsafe "goonix_make_store_writable"
  c_make_store_writable :: CString -> IO CInt

-- | Before a client is served: a database which a client left in
-- write-ahead-log mode, where this SQLite cannot read one so, is set back.
-- Every client would be refused.  It is done under the C++ daemon's big lock.
repairDatabase :: FilePath -> IO ()
repairDatabase database = repair `catches`
    [ Handler $ \(failure :: IOException) -> refuse (displayException failure)
    , Handler $ \(DatabaseBusy message) -> refuse message ]
  where
    repair = do
      lockedOut <- walLocksOut Nothing database
      when lockedOut $ do
        let bigLock = C.pack (takeDirectory database <> "/big-lock")
            setBack = setBackFromWal Nothing database
        free <- tryFileLock bigLock
        case free of
          Just release -> setBack `finally` release
          Nothing -> do
            logLine "guix-daemon: waiting for the big store lock..."
            withGCLock bigLock setBack
    refuse reason = throwIO (storeError ("the store database `" ++ database
      ++ "' is in write-ahead-log mode, which cannot be read here, and setting it back failed: "
      ++ reason ++ "; stop whatever else uses the database and start the daemon again"))

-- | C++ checkStoreNotSymlink (local-store.cc:44-58), which that constructor
-- runs too: neither the store directory nor one above it may be a symbolic
-- link, unless NIX_IGNORE_SYMLINK_STORE is 1.  A client names such a store by
-- where the link leads and the daemon does not, so that no output is where the
-- daemon wants it.  C++ refuses each connection with the message; this daemon
-- ends with it at start-up, before it changes the store's owner or mode.
checkStoreNotSymlink :: ByteString -> IO ()
checkStoreNotSymlink store = do
  ignored <- getEnv "NIX_IGNORE_SYMLINK_STORE"
  unless (ignored == Just "1") (check (canonPath store))
  where
    check "/" = pure ()
    check path = do
      status <- Files.getSymbolicLinkStatus path
      when (Files.isSymbolicLink status) $
        throwIO (storeError ("the path `" ++ C.unpack path
          ++ "' is a symlink; this is not allowed for the store and its parent directories"))
      check (above path)
    above path =
      let parent = B.init (fst (C.breakEnd (== '/') path))
      in if B.null parent then "/" else parent

-- | Make STORE/.links, which C++ makes when the store is opened
-- (local-store.cc:74): before anything is built.  Deduplication and the
-- collector work on what is in it, so it is to be a directory of the daemon's
-- own.
prepareLinks :: ByteString -> IO ()
prepareLinks store = do
  let links = store <> "/.links"
  mkdirParents links
  status <- Files.getSymbolicLinkStatus links
  self <- getEffectiveUserID
  unless (Files.isDirectory status && Files.fileOwner status == self) $
    throwIO (storeError ("`" ++ C.unpack links ++ "' is not a directory of the daemon's own"))

initialiseState :: ServerConfig -> IO ()
initialiseState config = do
  mkdirParents (configStore config)
  -- C++ LocalStore ctor (local-store.cc:88-111): for a multi-user install
  -- (root daemon + build-users-group), the store is owned root:buildUsersGroup
  -- with mode 01775 so build users can create outputs (a builtin runs outside
  -- the chroot and writes the store directly).  Without this a root daemon's
  -- builtin build fails "Permission denied" writing /gnu/store/<output>.  As
  -- there, the store is changed only when its owner, group or mode differs.
  uid <- getRealUserID
  let buildGroup = setting "build-users-group" "" (configDefaultSettings config)
  when (uid == 0 && not (B.null buildGroup)) $ do
    found <- try (getGroupEntryForName (C.unpack buildGroup))
    groupEntry <- case found of
      Right entry -> pure entry
      Left lookupError
        | isDoesNotExistError lookupError -> throwIO (storeError ("the group `" ++ C.unpack buildGroup ++ "' specified in `build-users-group' does not exist"))
        | otherwise -> throwIO lookupError
    let gid = groupID groupEntry
    status <- Files.getFileStatus (configStore config)
    when (Files.fileOwner status /= 0 || Files.fileGroup status /= gid
          || Files.fileMode status .&. 0o7777 /= 0o1775) $ do
      Files.setOwnerAndGroup (configStore config) 0 gid
      Files.setFileMode (configStore config) 0o1775
  prepareLinks (configStore config)
  let state = configStateDirectory config
  user <- getUserEntryForID uid
  mkdirParents (state <> "/gcroots/auto")
  mkdirParents (state <> "/profiles/per-user/" <> C.pack (userName user))
  Files.setFileMode (state <> "/profiles/per-user") 0o755
  Files.setFileMode (state <> "/profiles/per-user/" <> C.pack (userName user)) 0o755

-- | The profile directory of a user, STATE/profiles/per-user/NAME, as C++
-- LocalStore::createUser: it is given its mode and owner only where it is made
-- here, and one whose owner cannot be set is removed again, with a message.
createUserProfile :: ByteString -> ByteString -> UserID -> IO (Maybe ByteString)
createUserProfile state name owner = do
  let directory = state <> "/profiles/per-user/" <> name
  -- The directory is the user's own, and so may be a translator on it: that
  -- one is not asked.  A link to a directory is followed, as C++ does.
  present <- Plain.lookAt directory
  let absent = case present of Plain.NoNode -> True; _ -> False
  made <- if not absent then pure False else do
    mkdirParents (state <> "/profiles/per-user")
    (Directory.createDirectory directory 0o777 >> pure True) `catch` \failure ->
      if isAlreadyExistsError failure then pure False else throwIO failure
  isDirectory <- case present of
    Plain.TranslatorNode _ -> pure False
    _ -> Files.isDirectory <$> Files.getFileStatus directory
  unless isDirectory $
    throwIO (storeError ("`" ++ C.unpack directory ++ "' is not a directory"))
  if not made then pure Nothing else do
    Files.setFileMode directory 0o755
    (Files.setOwnerAndGroup directory owner (-1) >> pure Nothing) `catch` \failure -> do
      Directory.removeDirectory directory
      pure (Just ("failed to change owner of directory '" <> directory <> "' to "
        <> C.pack (show owner) <> ": " <> C.pack (ioe_description failure)))

-- | What is said of a user without an entry.  As in C++, whatever the lookup
-- reports is taken for that: a name service which fails must not keep its
-- users from the daemon.
userNotFound :: ByteString -> IOException -> ByteString
userNotFound who failure = who <> " not found"
  <> if isDoesNotExistError failure then "" else ": " <> C.pack (ioe_description failure)

-- | The profile directory of a client with the user id UID, made before the
-- greeting ends (C++ processConnection), and what the client is told of it.
-- An error of the system is passed on only where the daemon is not root and
-- the user is not its own.
createClientProfile :: ByteString -> UserID -> IO (Maybe ByteString)
createClientProfile state uid = do
  found <- try (getUserEntryForID uid)
  case found of
    Left failure -> pure (Just (userNotFound ("user with UID " <> C.pack (show uid)) failure))
    Right entry -> do
      daemonUid <- getRealUserID
      createUserProfile state (C.pack (userName entry)) uid `catch` \(failure :: IOException) ->
        if daemonUid == 0 || uid == daemonUid then pure Nothing else throwIO failure

-- | As 'createClientProfile', for a client without credentials, which names
-- its user in its options (nix-daemon.cc, "user-name").
createNamedProfile :: ByteString -> ByteString -> IO ()
createNamedProfile state name = do
  found <- try (getUserEntryForName (C.unpack name))
  case found of
    Left failure -> logLine (userNotFound ("user name " <> name) failure)
    Right entry -> createUserProfile state (C.pack (userName entry)) (userID entry) >>= mapM_ logLine

activationSockets :: IO [Socket]
activationSockets = do
  listenPid <- getEnv "LISTEN_PID"
  listenFds <- getEnv "LISTEN_FDS"
  pid <- getProcessID
  case (listenPid, listenFds >>= readMaybeInt . C.unpack) of
    (Just value, Just count) | value == C.pack (show pid) && count > 0 -> do
      let sockets = map (fromFd . fromIntegral) [3 .. 2 + count]
      pure sockets
    _ -> pure []

readMaybeInt :: String -> Maybe Int
readMaybeInt value = case reads value of
  [(number, "")] -> Just number
  _ -> Nothing

openListener :: ByteString -> IO Socket
openListener path
  | not (B.isPrefixOf "/" path) = case breakLastColon path of
      Just (host, port) -> listenTcp (C.unpack host) (C.unpack port)
      Nothing -> listenTcp (C.unpack path) "44146"
  | otherwise = listenUnix path

breakLastColon :: ByteString -> Maybe (ByteString, ByteString)
breakLastColon path = case B.break (== 58) (B.reverse path) of
  (reversedPort, rest) | not (B.null rest) -> Just (B.reverse (B.drop 1 rest), B.reverse reversedPort)
  _ -> Nothing

handleClient :: ServerConfig -> Session -> Socket -> IO ()
handleClient config session client = handle report $ do
  isTcpClient <- isTcp client
  credential <- peerUid client
  group <- peerGid client
  uid <- getRealUserID
  let isTrusted = not isTcpClient && maybe False (\peer -> peer == 0 || fromIntegral peer == uid) credential
      user = if isTcpClient then Nothing
        else (\u g -> (fromIntegral u, fromIntegral g)) <$> credential <*> group
      settings = (configDefaultSettings config) { trusted = isTrusted, remote = isTcpClient, clientUser = user }
  (clientVersion, reserve) <- greet client
  settingsRef <- newIORef settings
  pid <- getProcessID
  let rootName = C.pack (show pid <> "-" <> show (sessionNumber session))
  refused <- newIORef False
  -- Whether the client has had the answer to its greeting, or is about to get
  -- it from the code which serves it.
  answered <- newIORef False
  -- A wait for the database ends with the client it is for.  Before the
  -- greeting is answered there is nowhere for a line about it to go, and a stop
  -- ends it at once: clients wait in line for the store to be opened.
  withWaiter (Waiter (hasHungUp client) (const (pure ())) True) $ handle (unserved clientVersion answered) $ do
    let dbDir = C.pack (takeDirectory (configDatabase config))
    mkdirParents dbDir
    B.useAsCString (dbDir <> "/reserved") $ \file ->
      c_reserve_space file (if reserve then 1 else 0)
    withTempRootFile (temporaryRootsPath config <> "/" <> rootName) (storeGcLockPath config) $ \rootFd ->
      bracket (try (openStore (configStore config) (configDatabase config) (configStateDirectory config)))
        (either (\(_ :: StoreError) -> pure ()) closeStore) $ \case
          -- As C++ processConnection: a client whose store cannot be opened
          -- is told why.
          Left failure -> do
            report (toException failure)
            writeIORef answered True
            tellRefusal client clientVersion (storeErrorMessage failure)
          Right store -> do
            -- goonix: the records tables are created if absent (HS-11).
            initCaRecords store
            writeIORef answered True
            catch (handleConnection config session store client clientVersion settingsRef rootFd (temporaryRootsPath config <> "/" <> rootName)
                    >>= writeIORef refused) report
  -- Here the roots of the session are gone, as with the C++ process.
  dropRest <- readIORef refused
  when dropRest (discardInput client `catch` report)
  where
    report exception = logLine ("guix-daemon: " <> failureText exception)
    -- What the session needs before it can serve, its temporary roots or the
    -- tables of records: the client is told what could not be had, as one is
    -- whose store cannot be opened, and as C++ tells it.
    unserved clientVersion answered exception = do
      report exception
      had <- readIORef answered
      unless (had || isJust (fromException exception :: Maybe SomeAsyncException)) $
        tellRefusal client clientVersion (failureText exception) `catch` report

reportOperation :: String -> SomeException -> IO ()
reportOperation where' exception = logLine
  (C.pack ("guix-daemon operation " ++ where' ++ ": ") <> failureText exception)

temporaryRootsPath :: ServerConfig -> ByteString
temporaryRootsPath config = configStateDirectory config <> "/temproots"

storeGcLockPath :: ServerConfig -> ByteString
storeGcLockPath config = configStateDirectory config <> "/gc.lock"

-- | An operation that this daemon does not serve to the client that sent it:
-- one that it does not have, one of goonix from a client that did not give
-- the signal, or the session query from a remote client.  The client is told
-- "invalid operation N" and the connection ends: nothing of the operation was
-- read, so what follows it on the connection cannot be told from the next
-- operation.  The C++ daemon does the same, as upstream's: the error is
-- thrown before startWork, and processConnection sends it and stops
-- (nix-daemon.cc, "if (!errorAllowed) throw").
newtype InvalidOperation = InvalidOperation Word32

instance Show InvalidOperation where
  show (InvalidOperation operation) = "invalid operation " ++ show operation

instance Exception InvalidOperation

-- | A refusal of a request before its work began.  Where C++ refuses one
-- before startWork, the request may not have been read to its end: the client
-- is told and the connection ends (nix-daemon.cc, processConnection, "if
-- (!errorAllowed) throw").  An error of the work itself leaves it open.
newtype RefusedRequest = RefusedRequest StoreError
  deriving (Show)

instance Exception RefusedRequest where
  displayException (RefusedRequest failure) = displayException failure

-- | Run a step which C++ takes before startWork.
beforeWork :: IO a -> IO a
beforeWork step = step `catch` (throwIO . RefusedRequest)

-- | Read and drop what the client still sends of a refused request, until it
-- has been quiet for a second: closing on input not read would make its write
-- fail, and it would not come to read the refusal.
discardInput :: Socket -> IO ()
discardInput client = do
  next <- timeout 1000000 (readSocket client 65536)
  case next of
    Just bytes | not (B.null bytes) -> discardInput client
    _ -> pure ()

foreign import ccall safe "goonix_reserve_space"
  c_reserve_space :: CString -> CInt -> IO ()

-- | Get the client's version and reservation request before opening
-- the database.  A collector needs the space for the open itself.
greet :: Socket -> IO (Word32, Bool)
greet client = do
  magic <- readIntSocket client
  unless (magic == workerMagic1) (throwIO (userError "protocol mismatch"))
  -- goonix: upstream's version below the signal (Wire.hs).
  writeSocket client (encodeInt workerMagic2 <> encodeInt (goonixVersionWord protocolVersion))
  clientVersion <- readIntSocket client
  let minor = clientVersion .&. 0xff
  when (minor >= 14) $ do
    affinity <- readIntSocket client
    when (affinity /= 0) (void (readIntSocket client))
  reserve <- if minor >= 11 then (/= 0) <$> readIntSocket client else pure True
  pure (clientVersion, reserve)

-- | Send MESSAGE as the refusal of a greeted client.
tellRefusal :: Socket -> Word32 -> ByteString -> IO ()
tellRefusal client clientVersion message =
  writeSocket client (encodeInt stderrError <> encodeString message
    <> if clientVersion .&. 0xff >= 8 then encodeInt 1 else B.empty)

-- | Serve the operations of one client.  True when the connection is to end
-- because a request was refused and not read to its end.
handleConnection :: ServerConfig -> Session -> Store -> Socket -> Word32 -> IORef Settings -> Fd -> ByteString -> IO Bool
handleConnection config session store client clientVersion settingsRef rootFd rootPath = do
  -- The client's profile directory, made before the greeting ends.
  user <- clientUser <$> readIORef settingsRef
  made <- (Right <$> maybe (pure Nothing) (createClientProfile (configStateDirectory config) . fromIntegral . fst) user)
    `catches`
      [ Handler (\(StoreError message _) -> pure (Left message))
      , Handler (\(failure :: IOException) -> pure (Left (failureText (toException failure))))
      ]
  case made of
    Left message -> do
      logLine ("guix-daemon: " <> message)
      tellRefusal client clientVersion message
      pure False
    Right note -> do
      mapM_ (\message -> writeSocket client (encodeInt stderrNext <> encodeString (message <> "\n"))) note
      startup <- try (writeFrame client stderrLast)
      case startup of
        Left exception -> throwIO (exception :: IOException)
        Right () -> loop
  where
    loop = do
      next <- try (readIntSocket client)
      case next of
        Left (_ :: IOError) -> pure False
        Right operation -> do
          -- The whole turn -- dispatch and its result -- is bracketed as
          -- busy, so a stop knows this session is not the idle one it may
          -- close: it is either blocked above in the read (idle), or in
          -- here finishing an operation whose result is still owed.
          -- Nothing to go on, or whether the rest of a refused request is
          -- still to be dropped.
          ended <- bracket_ (adjustBusy session 1) (adjustBusy session (-1)) $ do
            -- An operation reads the database before it answers, so a line
            -- about a wait can go among its messages.
            settings <- readIORef settingsRef
            result <- try $ withWaiter (Waiter (hasHungUp client) (stderrEmit client) False) $
              dispatch config session (registrationStore settings store) client settingsRef rootFd rootPath clientVersion operation
            case result of
              Left exception -> do
                reportOperation (show operation) exception
                case fromException exception of
                  Just Collector.GCLimitReached -> throwIO exception
                  Nothing -> case fromException exception of
                    -- The client is gone; ending the connection is the whole
                    -- response (there is nobody left to write an error to).
                    Just Collector.ClientGone -> throwIO exception
                    Nothing -> pure ()
                let fail' message status = writeSocket client (encodeInt stderrError <> encodeString message
                      <> if clientVersion .&. 0xff >= 8 then encodeInt status else B.empty)
                case fromException exception of
                  Just refusal@(InvalidOperation _) -> do
                    -- Tell the client and end the connection.
                    fail' (C.pack (show refusal)) 1
                    pure (Just False)
                  Nothing -> case fromException exception of
                    Just (RefusedRequest (StoreError message status)) -> do
                      fail' message status
                      pure (Just True)
                    Nothing -> do
                      case fromException exception of
                        Just (StoreError message status) -> fail' message status
                        Nothing -> fail' (failureText exception) 1
                      pure Nothing
              Right () -> pure Nothing
          maybe loop pure ended

dispatch :: ServerConfig -> Session -> Store -> Socket -> IORef Settings -> Fd -> ByteString -> Word32 -> Word32 -> IO ()
dispatch config session store client settingsRef rootFd rootPath clientVersion operation = case operation of
  -- goonix: for a client that did not give the signal, an operation of the
  -- fork is one that does not exist (Wire.hs).  Nothing of it is read.
  _ | goonixPeerLevel clientVersion < goonixOperationLevel operation ->
      throwIO (InvalidOperation operation)
  19 -> do
    settings <- readIORef settingsRef
    fields <- readSetOptions client clientVersion
    case applySetOptions clientVersion fields settings of
      Left message -> beforeWork (throwIO (StoreError (C.pack message) 1))
      Right updated -> do
        mapM_ (beforeWork . createNamedProfile (configStateDirectory config)) (namedUser updated)
        writeIORef settingsRef updated { namedUser = Nothing }
    writeFrame client stderrLast
  7 -> do
    name <- readStringSocket client
    fixed <- readIntSocket client
    recursiveField <- readIntSocket client
    algorithmField <- readStringSocket client
    -- The NAR is read before anything is refused: left unread, it would be
    -- taken for the next requests.
    dump <- readNarSocket client
    -- Compatibility hack (nix-daemon.cc wopAddToStore): when the obsolete
    -- `fixed' field is not 1, C++ forces BOTH sha256 AND recursive = true.
    -- Overriding only the algorithm leaves recursive false and changes the
    -- resulting path.
    let recursive = fixed /= 1 || recursiveField == 1
        algorithmName' = if fixed /= 1 then "sha256" else algorithmField
    algorithm <- either (throwIO . storeError) pure (algorithmFromName algorithmName')
    either (throwIO . storeError) pure (validateStoreName name)
    settings <- readIORef settingsRef
    path <- addNarToStore settings rootFd store name recursive algorithm dump
    writeFrame client stderrLast
    writeSocket client (encodeString path)
  9 -> do
    things <- readStringsSocket client
    mode <- if clientVersion .&. 0xff >= 15 then readIntSocket client else pure 0
    settings <- readIORef settingsRef
    when (mode == 1 && not (trusted settings)) (beforeWork (throwIO (storeError "repairing is a privileged operation")))
    -- goonix: buildThings separates an output name from its optional
    -- derivation/output suffix.  Validate the path before either becomes a
    -- job: an output job would otherwise hand an arbitrary string to the
    -- substituter, whose EOF is then reported as the client's error.  This is
    -- a StoreError, so handleConnection sends it and serves the next request.
    beforeWork (mapM_ (assertStorePath store) things)
    mapM_ (checkBuildThing store) things
    buildThingsWithCancel config rootFd store settings (buildTrace settings session client) things (if mode == 1 then Repair else if mode == 2 then Check else Normal) (waitForDisconnect client)
    writeFrame client stderrLast
    writeSocket client (encodeInt 1)
  10 -> do
    path <- readStorePathStrict store client
    settings <- readIORef settingsRef
    ensureStorePath config rootFd store settings (buildTrace settings session client) path
    writeFrame client stderrLast
    writeSocket client (encodeInt 1)
  8 -> do
    name <- readStringSocket client
    contents <- readStringSocket client
    references <- readStorePathsStrict store client
    settings <- readIORef settingsRef
    path <- addTextToStore settings rootFd store name contents references
    writeFrame client stderrLast
    writeSocket client (encodeString path)
  11 -> do
    path <- readStorePath store client
    appendTempRoot rootFd path
    writeFrame client stderrLast
    writeSocket client (encodeInt 1)
  12 -> do
    -- C++ wopAddIndirectRoot: `Path path = absPath(readString(from))'.  The
    -- auto root's name is SHA1 of THIS string, so an uncanonicalised value
    -- registers a second root under a different name -- and that root does not
    -- protect the item, because findRoots resolves the link the client made.
    path <- readStringSocket client >>= absPath
    addIndirectRoot store path
    writeFrame client stderrLast
    writeSocket client (encodeInt 1)
  13 -> do
    withGCReadLock (storeGcLockPath config) (pure ())
    writeFrame client stderrLast
    writeSocket client (encodeInt 1)
  16 -> do
    path <- readStringSocket client
    sign <- readIntSocket client
    checkStorePathStrict store path
    -- Stream the export to the socket in bounded STDERR_WRITE frames (C++
    -- TunnelSink), never materialising the whole NAR: a large output must not
    -- pin output-size bytes in the daemon heap and OOM mid-export.
    exportPathTo store path (sign == 1) (writeSocket client)
    writeFrame client stderrLast
    writeSocket client (encodeInt 1)
  27 -> do
    settings <- readIORef settingsRef
    (paths, _) <- importPathsFrom settings store (appendTempRoot rootFd) (readArchiveChunk client)
    writeFrame client stderrLast
    writeSocket client (encodeStrings paths)
  20 -> do
    action <- readIntSocket client
    paths <- readStringsSocket client
    ignoreLiveness <- readIntSocket client
    minFreed <- readWord64Socket client
    _obsolete1 <- readIntSocket client
    when (clientVersion .&. 0xff >= 5) $ do
      _obsolete2 <- readIntSocket client
      _obsolete3 <- readIntSocket client
      pure ()
    -- Nothing is refused until the whole request is read: what is left of it
    -- would be taken for the next requests.  C++ refuses a remote client
    -- before reading, and then ends the connection.
    settings <- readIORef settingsRef
    when (remote settings) (beforeWork (throwIO (storeError "Garbage collection is disabled for remote hosts.")))
    -- C++ readStorePathsStrict, whatever the action.
    beforeWork (mapM_ (assertStorePathStrict store) paths)
    when (ignoreLiveness /= 0) (throwIO (storeError "you are not allowed to ignore liveness"))
    -- A client that goes away mid-collection ends it, as in C++ (the
    -- SIGPOLL handler sets _isInterrupted and checkInterrupt() raises
    -- inside the collection, nix-daemon.cc:128 / gc.cc:406).  The watcher
    -- sets 'gone' and throws ClientGone into this thread; every bracket
    -- (GC lock, root snapshot) unwinds as it passes.
    gone <- newIORef False
    self <- myThreadId
    watcher <- forkIO $ do
      waitForDisconnect client
      writeIORef gone True
      throwTo self Collector.ClientGone
    -- The per-path step (invalidate, move-or-delete, account) is masked
    -- inside the collector (deleteRecursive): the watcher'\''s ClientGone
    -- is asynchronous and must not land inside it.  Between paths the
    -- flag check stops the collection promptly, as C++ checkInterrupt
    -- does.
    (deleted, freed) <- (withCollectorGCLock (storeGcLockPath config) $ do
      roots <- scanRoots
      -- Items that running processes use are roots too, as in C++.
      busy <- Collector.busyItems store
      withOtherTemporaryRoots (temporaryRootsPath config) rootFd $ \temporary -> do
        let rootPaths = map snd roots ++ busy ++ temporary
        case action of
          3 -> Collector.deleteSpecificPaths settings rootPaths temporary paths minFreed store rootPath gone
          2 -> Collector.collectPaths settings rootPaths temporary minFreed store rootPath gone
          _ | action <= 1 && minFreed == 0 -> pure ([], 0)
          _ | action <= 1 -> do
            (alive, dead) <- Collector.listPaths settings rootPaths temporary store rootPath
            pure (if action == 0 then alive else dead, 0)
          _ -> throwIO (storeError "unsupported garbage-collection action"))
      `finally` killThread watcher
    writeFrame client stderrLast
    writeSocket client (encodeStrings deleted <> encodeWord64 freed <> encodeWord64 0)
  -- C++ wopIsValidPath (nix-daemon.cc:315) is the ONE single-path op that
  -- reads with readString + assertStorePath, NOT readStorePath: it does not
  -- refuse reserved names, so querying a placeholder answers #f instead of
  -- an error (the ca-grafts unrealised-placeholder tests rely on this).
  1 -> do
    path <- readStringSocket client
    _ <- assertStorePath store path
    reply <- encodeBool <$> if isRight (storePathStrict store path)
      then isValidPath store path else pure False
    writeFrame client stderrLast
    writeSocket client reply
  4 -> queryStrictPath $ \path -> encodeString . encodeBase16 <$> queryPathHash store path
  5 -> queryItemPath $ \path -> encodeStrings <$> queryReferences store path
  6 -> queryPathOrNothing $ queryReferrers store
  14 -> queryAll $ \_ -> encodeStringPairs <$> scanRoots
  18 -> queryStrictPath $ \path -> encodeString <$> queryDeriver store path
  22 -> queryItemPath $ \path -> encodeStrings <$> queryDerivationOutputs store path
  23 -> queryAll $ \_ -> encodeStrings <$> queryAllValidPaths store
  24 -> queryAll $ \_ -> encodeStrings <$> queryFailedPaths store
  25 -> do
    -- Not store paths: "*" stands for all of them (C++ readStrings).
    paths <- readStringsSocket client
    clearFailedPaths store paths
    writeFrame client stderrLast
    writeSocket client (encodeInt 1)
  26 -> queryStrictPath $ \path -> do
    info <- queryPathInfo store path
    pure (encodeString (infoDeriver info) <> encodeString (encodeBase16 (infoHash info))
      <> encodeStrings (infoReferences info) <> encodeInt (fromIntegral (infoRegistrationTime info))
      <> encodeWord64 (infoNarSize info))
  28 -> queryStrictPath $ \path -> encodeStrings <$> queryDerivationOutputNames store path
  29 -> do
    hashPart <- readStringSocket client
    path <- queryPathFromHashPart store hashPart
    writeFrame client stderrLast
    writeSocket client (encodeString path)
  3 -> do
    path <- readStorePathStrict store client
    settings <- readIORef settingsRef
    result <- if settingBool "build-use-substitutes" False settings
      then substitutablePaths config settings (stderrEmit client) [path] else pure []
    writeFrame client stderrLast
    writeSocket client (encodeBool (path `elem` result))
  -- The single-path operation predates the list reply.  The name is
  -- implicit and clients before 1.7 expect only the download size.
  21 -> do
    path <- readStringSocket client >>= absPath
    _ <- assertStorePathStrict store path
    settings <- readIORef settingsRef
    info <- if settingBool "build-use-substitutes" False settings
      then substitutableInfo config settings (stderrEmit client) path else pure Nothing
    writeFrame client stderrLast
    writeSocket client $ case info of
      Nothing -> encodeInt 0
      Just (deriver, refs, download, size) ->
        encodeInt 1 <> encodeString deriver <> encodeStrings refs <> encodeWord64 download
          <> (if clientVersion .&. 0xff >= 7 then encodeWord64 size else B.empty)
  30 -> do
    paths <- readSubstitutablePaths store client
    settings <- readIORef settingsRef
    infos <- if settingBool "build-use-substitutes" False settings
      then substitutableInfos config settings (stderrEmit client) paths else pure []
    writeFrame client stderrLast
    writeSocket client (encodeInt (fromIntegral (length infos)) <> foldMap encodeInfo infos)
  31 -> do
    paths <- readStorePathsSocket store client
    result <- queryValidPaths store paths
    writeFrame client stderrLast
    writeSocket client (encodeStrings result)
  32 -> do
    paths <- readSubstitutablePaths store client
    settings <- readIORef settingsRef
    result <- if settingBool "build-use-substitutes" False settings
      then substitutablePaths config settings (stderrEmit client) paths else pure []
    writeFrame client stderrLast
    writeSocket client (encodeStrings result)
  33 -> queryPathOrNothing $ queryValidDerivers store
  34 -> do
    -- C++ optimiseStore: each path is made a temporary root and then tested,
    -- so that a collection which runs meanwhile does not remove it under the
    -- linking.
    paths <- queryAllValidPaths store
    forM_ paths $ \path -> do
      appendTempRoot rootFd path
      present <- isValidPath store path
      when present $ deduplicateTree (storeDirectory store) path
    writeFrame client stderrLast
    writeSocket client (encodeInt 1)
  35 -> do
    checkContents <- (/= 0) <$> readIntSocket client
    repair <- (/= 0) <$> readIntSocket client
    settings <- readIORef settingsRef
    when (repair && not (trusted settings)) (throwIO (storeError "you are not privileged to repair paths"))
    -- C++ printMsg: a message is shown when its level is within the
    -- client's verbosity.
    let report level message = when (level <= verbosity settings) (stderrEmit client message)
    errors <- Collector.verifyStorePaths checkContents repair report
      (repairStorePath config session rootFd store settings (stderrEmit client) (waitForDisconnect client)) store
    writeFrame client stderrLast
    writeSocket client (encodeBool errors)
  80 -> do
    writeFrame client stderrLast
    writeSocket client (encodeStrings ["download", "git-download"])
  81 -> do
    settings <- readIORef settingsRef
    writeFrame client stderrLast
    writeSocket client (encodeStrings (substituteURLs settings))
  -- goonix: resolved-output and signed-record queries (HS-11).  No client
  -- registration (C++ nix-daemon/goonix-operations.inc).
  82 -> do
    drvPath <- readStringSocket client
    output <- readStringSocket client
    checkStorePathStrict store drvPath
    -- C++ derivationFromPath: ensured before it is read.
    settings <- readIORef settingsRef
    ensureStorePath config rootFd store settings (buildTrace settings session client) drvPath
    drv <- readDerivationFile drvPath
    -- A question is not a build: it answers with any valid result, but does
    -- not make the choice of one which only a check has made, or a later
    -- check would compare with it.
    path <- realisedOutputPath ForQuestion store drvPath drv output
    writeFrame client stderrLast
    writeSocket client (encodeString path)
  83 -> do
    resolvedHash <- readStringSocket client
    output <- readStringSocket client
    records <- queryRecords (database store) resolvedHash output
    writeFrame client stderrLast
    writeSocket client (encodeStrings (goonixRecordFields records False))
  84 -> do
    drvPath <- readStorePathStrict store client
    (records, hints) <- queryGoonixBuildGraphWithLog store (stderrEmit client) drvPath
    writeFrame client stderrLast
    writeSocket client (encodeStrings (goonixRecordFields records True) <> encodeStrings hints)
  -- goonix: this daemon's sessions, for `guix processes' (DIFFERENCES.md).
  -- The C++ daemon answers the operation with no session.  The PIDs mean
  -- nothing on another host, so a remote client is refused as for an
  -- operation that does not exist; the C++ daemon does the same.
  85 -> do
    settings <- readIORef settingsRef
    when (remote settings) (throwIO (InvalidOperation operation))
    report <- sessionReport session (trusted settings)
    writeFrame client stderrLast
    writeSocket client (encodeStrings report)
  _ -> throwIO (InvalidOperation operation)
  where
    scanRoots = do
      settings <- readIORef settingsRef
      findRoots store $ \message -> when (verbosity settings >= 1) (stderrEmit client message)
    readDerivationFile path = do
      bytes <- readPlainFile path
      either (throwIO . storeError) pure (parseDerivation bytes)
    encodeInfo (path, deriver, references, downloadSize, narSize) = encodeString path
      <> encodeString deriver <> encodeStrings references <> encodeWord64 downloadSize <> encodeWord64 narSize
    queryAll action = do
      reply <- action store
      writeFrame client stderrLast
      writeSocket client reply
    answer reply = do
      writeFrame client stderrLast
      writeSocket client reply
    -- The operations on one path, as C++ reads it: strictly;
    queryStrictPath action = readStorePathStrict store client >>= action >>= answer
    -- loosely and then strictly (which tells a reserved name apart);
    queryItemPath action = do
      path <- readStorePath store client
      _ <- assertStorePathStrict store path
      action path >>= answer
    -- or loosely, with an empty answer for a path that names no item.
    queryPathOrNothing action = do
      path <- readStorePath store client
      items <- if isRight (storePathStrict store path) then action path else pure []
      answer (encodeStrings items)

buildTrace :: Settings -> Session -> Socket -> BuildTrace
buildTrace settings session client = BuildTrace
  { traceStarted = \drv platform log pid -> emit ("@ build-started " <> drv <> " - " <> platform <> " " <> log <> " " <> C.pack (show pid))
  , traceSucceeded = \drv -> emit ("@ build-succeeded " <> drv <> " -")
  , traceFailed = \drv reason -> emit ("@ build-failed " <> drv <> " - " <> C.pack reason)
  , traceError = \line -> writeSocket client (encodeInt stderrNext <> encodeString (line <> "\n"))
  , traceOutput = \bytes ->
      -- C++ handleChildOutput sends builder output to the client only when
      -- verbosity >= buildVerbosity (build.cc).  Sending it unconditionally
      -- gives the client @ build-log lines for builds whose @ build-started
      -- trace it did not receive, and the client's status.scm update-build
      -- then fails on a missing build id.
      when (verbosity settings >= buildVerbosity settings) $
        writeSocket client (encodeInt stderrNext <> encodeString bytes)
  , traceNotice = stderrEmit client
  , traceHashMismatch = \path algorithm expected actual ->
      emit ("@ hash-mismatch " <> path <> " " <> algorithm <> " " <> expected <> " " <> actual)
  , traceHolding = holding session
  }
  where
    -- C++ printMsg_ appends "\n" to every trace message (util.cc), so each
    -- "@ build-..." line reaches the client terminated.  The client's
    -- build-event-output-port splits on newlines and drops the trailing one;
    -- without it, a build-started line runs into the following "@ build-log"
    -- header and its pid token parses as #f (guix-pack.sh crash).
    emit message = when (printBuildTrace settings) $ writeSocket client (encodeInt stderrNext <> encodeString (message <> "\n"))

-- | Forward a helper's diagnostics to the client as STDERR_NEXT frames, the way
-- the C++ daemon tunnels writeToStderr (nix-daemon.cc tunnelStderr).  Used for
-- the substituter's log pipe, which receiveLine drains in its select loop while
-- reading the reply.  Unlike the build trace this is not gated on
-- print-build-trace: C++ forwards substituter diagnostics unconditionally
-- (getLineFromSubstituter).
stderrEmit :: Socket -> ByteString -> IO ()
stderrEmit client bytes = writeSocket client (encodeInt stderrNext <> encodeString line)
  where
    -- Guix flushes STDERR_NEXT only when it contains a newline, as C++'s
    -- writeToStderr always does.  Do not leave a diagnostic buffered until
    -- after its HTTP response has been handled.
    line = if B.null bytes || B.last bytes == 10 then bytes else bytes <> "\n"

-- | C++ LocalStore::repairPath: substitute PATH again, or else build its
-- deriver in repair mode.  CANCEL returns when the client has gone, as for
-- a build request.
repairStorePath :: ServerConfig -> Session -> Fd -> Store -> Settings -> (ByteString -> IO ()) -> IO () -> ByteString -> IO Bool
repairStorePath config session rootFd store settings emit cancel path = do
  let trace = BuildTrace
        { traceStarted = \_ _ _ _ -> pure ()
        , traceSucceeded = \_ -> pure ()
        , traceFailed = \_ _ -> pure ()
        , traceError = \line -> emit (line <> "\n")
        , traceOutput = emit
        , traceNotice = emit
        , traceHashMismatch = \_ _ _ _ -> pure ()
        , traceHolding = holding session
        }
  substituted <- if not (settingBool "build-use-substitutes" False settings) then pure False
    else repairBySubstitute config rootFd store settings trace path
  if substituted then pure True else do
    deriver <- queryDeriver store path
    valid <- if B.null deriver then pure False else isValidPath store deriver
    if valid
      then do
        -- registerPath updates the existing valid entry after repair.
        -- Cancelled when the client goes away, as a build request is.  The
        -- runtime cancels a build as soon as its cancel action returns, so
        -- an action that returns at once cancels the repair before it starts.
        buildThingsWithCancel config rootFd store settings trace [deriver] Repair cancel
        -- The build can succeed and leave PATH as it was: a result that
        -- is not reproducible has another path when content-addressed.
        pathContentsGood store path
      else throwIO (storeError ("cannot repair path `" ++ C.unpack path ++ "'"))

readSetOptions :: Socket -> Word32 -> IO [ByteString]
readSetOptions client clientVersion = do
  let minor = clientVersion .&. 0xff
      base :: Int
      base = 4 + (if minor < 0x61 then 2 else 0) + (if minor >= 2 then 1 else 0)
        + (if minor >= 4 then 3 else 0) + (if minor >= 6 && minor < 0x61 then 1 else 0)
        + (if minor >= 10 then 1 else 0)
  fields <- mapM (const (readExactly client 8)) [1 .. base]
  if minor >= 12
    then do
      count :: Int <- fromIntegral <$> readIntSocket client
      pairs <- mapM (const readPair) [1 .. count]
      pure (fields <> [encodeInt (fromIntegral count)] <> concat pairs)
    else pure fields
  where
    readPair = do
      key <- readStringSocket client
      value <- readStringSocket client
      pure [key, value]

readIntSocket :: Socket -> IO Word32
readIntSocket client = beforeWork $ do
  bytes <- readExactly client 8
  case decodeInt bytes of
    Left message -> throwIO (StoreError message 1)
    Right value -> pure value

readWord64Socket :: Socket -> IO Word64
readWord64Socket client = beforeWork $ do
  bytes <- readExactly client 8
  case decodeWord64 bytes of
    Left message -> throwIO (StoreError message 1)
    Right value -> pure value

readStringSocket :: Socket -> IO ByteString
readStringSocket client = beforeWork $ do
  size <- fromIntegral <$> readIntSocket client
  when (size > 64 * 1024 * 1024) (throwIO (StoreError "wire string is too large" 1))
  readPadded client size

-- | Read SIZE bytes and their padding, which C++ readPadding takes only as
-- zeros.
readPadded :: Socket -> Int -> IO ByteString
readPadded client size = do
  contents <- readExactly client (size + paddingLength size)
  when (B.any (/= 0) (B.drop size contents)) (throwIO (StoreError "non-zero padding" 1))
  pure (B.take size contents)

-- | As B.concat, letting other threads in now and then: joining the pieces of
-- a large upload need not allocate, and so would keep the capability until the
-- last one is copied.
joinPieces :: [ByteString] -> IO ByteString
joinPieces pieces = BI.create (sum (map B.length pieces)) (copy 0 pieces)
  where
    copy :: Int -> [ByteString] -> Ptr Word8 -> IO ()
    copy _ [] _ = pure ()
    copy since (piece : rest) out = do
      BU.unsafeUseAsCStringLen piece $ \(from, len) -> copyBytes out (castPtr from) len
      let done = since + B.length piece
      when (done >= 131072) yield
      copy (if done >= 131072 then 0 else done) rest (out `plusPtr` B.length piece)

-- | The archive which a client uploads, checked as it is read.  What has been
-- read is kept in pieces and joined once at the end: joining each node to
-- those around it copied the archive over and over, a directory's entries each
-- time with all which follow.
readNarSocket :: Socket -> IO ByteString
readNarSocket client = beforeWork $ do
  pieces <- newIORef []
  let emit piece = modifyIORef' pieces (piece :)
      -- The contents of a file, as they come.
      emitExactly size
        | size < 0 = throwIO (StoreError "negative read size" 1)
        | size == 0 = pure ()
        | otherwise = do
            chunk <- readSocket client (min size 65536)
            if B.null chunk then throwIO (userError "unexpected end-of-file")
              else emit chunk >> emitExactly (size - B.length chunk)
      readNarNode = do
        open <- readWireStringRaw
        typeTag <- readWireStringRaw
        kind <- readWireStringRaw
        when (B.take 8 open /= encodeInt 1 || B.take 8 typeTag /= encodeInt 4 || B.take 8 kind /= encodeInt (fromIntegral (B.length (wireValue kind)) :: Word32))
          (throwIO (storeError "invalid NAR node"))
        mapM_ emit [open, typeTag, kind]
        case wireValue kind of
          "regular" -> do
            first <- readWireStringRaw
            tag <- if wireValue first == "executable"
              then do
                empty <- readWireStringRaw
                when (not (B.null (wireValue empty))) (throwIO (storeError "non-empty executable marker"))
                next <- readWireStringRaw
                mapM_ emit [first, empty]
                pure next
              else pure first
            when (wireValue tag /= "contents") (throwIO (storeError "invalid NAR contents"))
            emit tag
            lenBytes <- readExactly client 8
            let len = either (const 0) fromIntegral (decodeWord64 lenBytes) :: Int
            emit lenBytes
            emitExactly (len + paddingLength len)
            close <- readWireStringRaw
            when (wireValue close /= ")") (throwIO (storeError "missing regular close"))
            emit close
          "symlink" -> do
            tag <- readWireStringRaw
            target <- readWireStringRaw
            close <- readWireStringRaw
            when (wireValue tag /= "target" || wireValue close /= ")") (throwIO (storeError "invalid symlink"))
            mapM_ emit [tag, target, close]
          "directory" -> readDirectoryEntries
          _ -> throwIO (storeError "unknown NAR node type")
      readDirectoryEntries = do
        tag <- readWireStringRaw
        emit tag
        unless (wireValue tag == ")") $ do
          open <- readWireStringRaw
          nameTag <- readWireStringRaw
          name <- readWireStringRaw
          nodeTag <- readWireStringRaw
          when (wireValue tag /= "entry" || wireValue open /= "(" || wireValue nameTag /= "name" || wireValue nodeTag /= "node")
            (throwIO (storeError "invalid directory entry"))
          mapM_ emit [open, nameTag, name, nodeTag]
          readNarNode
          close <- readWireStringRaw
          emit close
          readDirectoryEntries
  -- C++ parseDump: whatever is wrong with the first string, its length
  -- included, this is what it says.
  version <- readWireStringRaw `catch` \(_ :: StoreError) -> notAnArchive
  when (B.length version < 16 || B.take 8 version /= encodeInt 13 || B.take 13 (B.drop 8 version) /= "nix-archive-1")
    notAnArchive
  emit version
  readNarNode
  joinPieces . reverse =<< readIORef pieces
  where
    notAnArchive :: IO a
    notAnArchive = throwIO (storeError "bad archive: input doesn't look like a normalized archive")
    -- The padding is looked at where the archive is decoded.
    readWireStringRaw = do
      lenBytes <- readExactly client 8
      len <- either (\message -> throwIO (StoreError message 1)) (pure . fromIntegral) (decodeInt lenBytes)
      bytes <- readExactly client (len + paddingLength len)
      pure (lenBytes <> bytes)
    wireValue bytes = B.take (either (const 0) fromIntegral (decodeInt (B.take 8 bytes))) (B.drop 8 bytes)

readArchiveChunk :: Socket -> IO ByteString
readArchiveChunk client = beforeWork $ do
  writeSocket client (encodeInt stderrRead <> encodeInt 32768)
  lenBytes <- readExactly client 8
  len <- case decodeInt lenBytes of
    Left message -> throwIO (StoreError message 1)
    Right value -> pure (fromIntegral value)
  readPadded client len

-- | C++ readStorePaths and parseDrvPathWithOutputs (derivations.cc): an item of
-- a build request is a store path, or a derivation, '!' and the outputs wanted
-- of it.
checkBuildThing :: Store -> ByteString -> IO ()
checkBuildThing store thing = do
  _ <- assertStorePath store thing
  let (path, selected) = B.break (== 33) thing
  mapM_ (either (throwIO . storeError) pure . validateStoreName)
    (filter (not . B.null) (C.split ',' (B.drop 1 selected)))
  _ <- assertStorePathStrict store path
  unless (B.null selected || ".drv" `B.isSuffixOf` path) $
    throwIO (storeError ("outputs requested for non-derivation `" ++ C.unpack path ++ "'"))

-- | C++ readStorePaths: every path of the list is in the store.  A goonix
-- reserved name passes, as there.
readStorePathsSocket :: Store -> Socket -> IO [ByteString]
readStorePathsSocket store client = beforeWork $ do
  paths <- readStringsSocket client
  mapM_ (assertStorePath store) paths
  pure paths

-- | C++ readStorePathsStrict: every path of the list names a store item.
readStorePathsStrict :: Store -> Socket -> IO [ByteString]
readStorePathsStrict store client = beforeWork $ do
  paths <- readStringsSocket client
  mapM_ (assertStorePathStrict store) paths
  pure paths

-- | The list of a substitutability query: 'readStorePathsStrict', but a goonix
-- reserved name is left out rather than refused.  A client's build plan asks
-- about every output of its inputs, and the output of an addressed derivation
-- has such a name until it is built.  Nothing substitutes it, so no
-- substituter is asked.
readSubstitutablePaths :: Store -> Socket -> IO [ByteString]
readSubstitutablePaths store client = beforeWork $ do
  paths <- filter (not . reservedItem) <$> readStringsSocket client
  mapM_ (assertStorePathStrict store) paths
  pure paths
  where
    directory = storeDirectory store
    reservedItem path = isRight (storePath store path)
      && isReservedStorePath directory path
      && isRight (validateStoreName (B.drop (B.length directory + 34) path))

-- | C++ readStorePath (store-api.cc:337): read one store path, asserting the
-- store prefix AND that it is not a goonix reserved name (placeholder/self
-- token).  The path-set reads (readStorePathsSocket) deliberately do NOT refuse
-- reserved names, matching C++ readStorePaths.
readStorePath :: Store -> Socket -> IO ByteString
readStorePath store client = beforeWork $ do
  path <- readStringSocket client
  _ <- assertStorePath store path
  either (throwIO . storeError) pure (assertNotReserved (storeDirectory store) path)
  pure path

-- | C++ readStorePathStrict (store-api.cc:357): the strict single-path read.
readStorePathStrict :: Store -> Socket -> IO ByteString
readStorePathStrict store client = do
  path <- readStringSocket client
  checkStorePathStrict store path
  pure path

-- | The checks of C++ readStorePathStrict, for a request with further fields:
-- they are read first, so that a refusal does not leave them to be taken for
-- the next request.
checkStorePathStrict :: Store -> ByteString -> IO ()
checkStorePathStrict store path = beforeWork $ do
  _ <- assertStorePathStrict store path
  either (throwIO . storeError) pure (assertNotReserved (storeDirectory store) path)

readStringsSocket :: Socket -> IO [ByteString]
readStringsSocket client = do
  count :: Int <- fromIntegral <$> readIntSocket client
  paths <- mapM (const (readStringSocket client)) [1 .. count]
  -- One of each, at the place of the last.
  pure (reverse (nubOrd (reverse paths)))

readExactly :: Socket -> Int -> IO ByteString
readExactly client size
  | size < 0 = throwIO (StoreError "negative read size" 1)
  | otherwise = go size []
  where
    go 0 chunks = pure (B.concat (reverse chunks))
    go remaining chunks = do
      chunk <- readSocket client (min remaining 65536)
      if B.null chunk then throwIO (userError "unexpected end-of-file")
        else go (remaining - B.length chunk) (chunk:chunks)

writeFrame :: Socket -> Word32 -> IO ()
writeFrame client frame = writeSocket client (encodeInt frame)

void :: IO a -> IO ()
void action = action >> pure ()
