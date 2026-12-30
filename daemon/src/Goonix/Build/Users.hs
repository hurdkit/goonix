{-# LANGUAGE GHC2024 #-}
{-# LANGUAGE CPP #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE StrictData #-}
module Goonix.Build.Users
  ( BuildUser (..)
  , UserPool
  , UserLease
  , parsePasswd
  , parseGroup
  , allocateUsers
  , createUserPool
  , userCapacity
  , acquireUser
  , releaseLease
  , withBuildUser
  , withBuildUserUsing
  , killUser
  , killUserSaying
  , beginUser
  , endProcessGroupSaying
  , waitedFor
  , loadUserPool
  , userLease
  ) where

import Control.Concurrent.STM (STM, TVar, atomically, modifyTVar', newTVarIO, readTVar, writeTVar)
import Control.Exception (SomeAsyncException, SomeException, catch, finally, fromException, mask, onException, throwIO, try, uninterruptibleMask_)
import Control.Monad (forM_)
import qualified Data.ByteString as B
import qualified Data.ByteString.Char8 as C
import qualified Data.Map.Strict as Map
import Data.Maybe (isJust)
import qualified Data.Set as Set
import Data.Word (Word32)
#if defined(gnu_HOST_OS)
import Control.Monad (unless)
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef)
import Foreign.C.Error (throwErrno)
import System.IO.Unsafe (unsafePerformIO)
#endif
import Foreign.C.Types (CChar, CInt (..), CSize (..))
import Foreign.C.String (CString, peekCString)
import Foreign.Marshal.Alloc (allocaBytes)
import Foreign.Storable (poke)
import Goonix.Store.Files (mkdirParents, tryFileLock)
import Goonix.Failure (failureText, logLine)
import Goonix.Store.ReadOnly (storeError)
import System.Posix.Env.ByteString (getEnv)
import System.Posix.Types (CPid (..), CUid (..))
import System.Posix.User (getEffectiveUserID, getRealUserID)

data BuildUser = BuildUser
  { buildUserName :: !B.ByteString
  , buildUserUid :: !Word32
  , buildUserGid :: !Word32
  , buildUserGroups :: ![Word32]
  } deriving (Eq, Show)

-- The lock belongs to the lease, not to a client connection.  It remains held
-- through the builder, output registration, and the final UID cleanup.
data UserLease = UserLease !BuildUser !(IO ())
-- The users in the order of the group, and those of them that are free here.
data UserPool = UserPool !B.ByteString ![BuildUser] !(TVar [BuildUser]) !(TVar Int)

-- Unrelated system entries are deliberately ignored.  Only the selected build
-- group and its members are part of the daemon's contract.
parsePasswd :: B.ByteString -> Map.Map B.ByteString (Word32, Word32)
parsePasswd = Map.fromList . foldr entry [] . C.lines
  where
    entry line rest = case C.split ':' line of
      (name:_:uid:gid:_) | not (B.null name), Just u <- number uid, Just g <- number gid ->
        (name, (u, g)) : rest
      _ -> rest
    number bytes = case reads (C.unpack bytes) of
      [(n, "")] | n >= 0 && n <= 4294967295 -> Just (fromIntegral n)
      _ -> Nothing

parseGroup :: B.ByteString -> B.ByteString -> Either String (Word32, [B.ByteString])
parseGroup group contents = case filter matches (C.lines contents) of
  [line] -> case C.split ':' line of
    [_, _, gid, members] -> case reads (C.unpack gid) of
      [(n, "")] | n > 0 && n <= 4294967295 ->
        Right (fromIntegral n, filter (not . B.null) (C.split ',' members))
      _ -> Left "invalid build group id"
    _ -> Left "malformed build group entry"
  [] -> Left ("build group not found: " ++ C.unpack group)
  _ -> Left ("duplicate build group entry: " ++ C.unpack group)
  where
    matches line = case C.split ':' line of
      name:_ -> name == group
      _ -> False

allocateUsers :: Word32 -> [B.ByteString] -> Map.Map B.ByteString (Word32, Word32) -> Either String [BuildUser]
allocateUsers groupGid names users = mapM allocate (unique names)
  where
    unique = foldr (\name rest -> name : filter (/= name) rest) []
    allocate name = case Map.lookup name users of
      Just (uid, _) | uid /= 0 -> Right (BuildUser name uid groupGid [])
      _ -> Left ("unknown or unusable build user: " ++ C.unpack name)

supplementaryGroups :: B.ByteString -> B.ByteString -> [Word32]
supplementaryGroups name = foldr group [] . C.lines
  where
    group line result = case C.split ':' line of
      [_group, _, gid, members] | name `elem` C.split ',' members, Just n <- number gid -> n : result
      _ -> result
    number bytes = case reads (C.unpack bytes) of
      [(n, "")] | n >= 0 && n <= 4294967295 -> Just (fromIntegral n)
      _ -> Nothing

loadUserPool :: B.ByteString -> B.ByteString -> IO (Maybe UserPool)
loadUserPool state group
  | B.null group = pure Nothing
  | otherwise = do
      groupFile <- maybe "/etc/group" id <$> getEnv "GUIX_BUILD_GROUP_FILE"
      passwdFile <- maybe "/etc/passwd" id <$> getEnv "GUIX_BUILD_PASSWD_FILE"
      groupBytes <- B.readFile (C.unpack groupFile)
      (groupGid, names) <- either (throwIO . storeError) pure (parseGroup group groupBytes)
      users <- parsePasswd <$> B.readFile (C.unpack passwdFile)
      selected <- either (throwIO . storeError) pure (allocateUsers groupGid names users)
      if null selected
        then throwIO (storeError ("the build users group " <> C.unpack group <> " has no members"))
        else do
          let withGroups = map (addGroups users groupBytes) selected
          Just <$> createUserPool (state <> "/userpool") withGroups
  where
    addGroups users groupBytes user =
      let primary = maybe [] (pure . snd) (Map.lookup (buildUserName user) users)
          groups = primary ++ supplementaryGroups (buildUserName user) groupBytes
      in user { buildUserGroups = foldr (\gid rest -> gid : filter (/= gid) rest) [] groups }

createUserPool :: B.ByteString -> [BuildUser] -> IO UserPool
createUserPool directory users = UserPool directory users <$> newTVarIO users
  <*> newTVarIO (Set.size (Set.fromList (map buildUserUid users)))

-- | Count distinct identities, including those leased here: the scheduler
-- already counts each such builder against its limit.  A retired identity
-- is lost for good.  Other daemons still compete for the actual file locks.
userCapacity :: UserPool -> STM Int
userCapacity (UserPool _ _ _ capacity) = readTVar capacity

-- As C++, the first user of the group that is free is taken.  A derivation
-- that is built again after the daemon was killed then gets the user it ran
-- under, with one build at a time, so that what is left of its builder is
-- ended before the new one starts.
acquireUser :: UserPool -> IO UserLease
acquireUser pool = mask $ \_ -> acquireSkipping Set.empty
  where
    acquireSkipping skipped = do
      uid <- fromIntegral <$> getRealUserID
      euid <- fromIntegral <$> getEffectiveUserID
      candidate <- atomically $ do
        users <- readTVar available
        case break (\user -> Set.notMember (buildUserUid user) skipped) users of
          (locked, user:rest) -> writeTVar available (locked ++ rest) >> pure (Just user)
          (_, []) -> pure Nothing
      case candidate of
        Nothing -> throwIO (storeError "all build users are currently in use; add more users to the build group")
        Just user
          | buildUserUid user == uid || buildUserUid user == euid || buildUserUid user == 0 ->
              releaseUser user >> throwIO (storeError "the build user must differ from the daemon user")
          | otherwise -> do
              mkdirParents directory
              let lockPath = directory <> "/" <> C.pack (show (buildUserUid user))
              locked <- tryFileLock lockPath `onException` releaseUser user
              case locked of
                Just release -> pure (UserLease user release)
                Nothing -> do
                  releaseUser user
                  acquireSkipping (Set.insert (buildUserUid user) skipped)
    UserPool directory _ available _ = pool
    releaseUser = putBack pool

putBack :: UserPool -> BuildUser -> IO ()
putBack (UserPool _ order available _) user = atomically $ do
  users <- readTVar available
  writeTVar available [other | other <- order, other == user || other `elem` users]

releaseLease :: UserPool -> UserLease -> IO ()
releaseLease pool (UserLease user release) = release `finally` putBack pool user

userLease :: UserLease -> BuildUser
userLease (UserLease user _) = user

#if defined(gnu_HOST_OS)
-- In cbits/hurd.c, which guix-sandbox does not link, so that they are called
-- from here and not from helpers.c.
foreign import ccall safe "goonix_hurd_begin_user" c_begin_user :: CUid -> IO CInt
foreign import ccall safe "goonix_hurd_end_user" c_hurd_end_user :: CUid -> CString -> CSize -> IO CInt
foreign import ccall safe "goonix_hurd_forget_user" c_forget_user :: CUid -> IO CInt
foreign import ccall safe "goonix_hurd_end_group" c_hurd_end_group :: CPid -> CString -> CSize -> IO CInt
#else
foreign import ccall safe "goonix_kill_user" c_kill_user :: CUid -> CInt -> CString -> CSize -> IO CInt
foreign import ccall safe "goonix_end_group" c_end_group :: CPid -> CInt -> CString -> CSize -> IO CInt
#endif

-- | How long the processes of a build are waited for, in seconds, and after
-- how long it is said which: a killed process with much memory, or with input
-- or output that is stuck, takes its time, which is no failure of the build.
endedWithin, saidAfter :: CInt
endedWithin = 120
saidAfter = 10

-- | Have END end processes and wait for them: END takes the seconds it may
-- wait and a buffer, and gives 0 when they are gone, 1 with their ids in the
-- buffer when some are left, and otherwise -1 with the reason there.  SAY is
-- told once which are waited for, WHOM naming them.  Gives why some may be
-- left.
waitedFor :: (CInt -> CString -> CSize -> IO CInt) -> String -> (String -> IO ()) -> IO (Maybe String)
waitedFor end whom say = allocaBytes 1024 $ \diag -> do
  let attempt seconds = poke diag (0 :: CChar) >> end seconds diag 1024
  first <- attempt saidAfter
  result <- if first /= 1 then pure first else do
    ids <- peekCString diag
    say ("waiting for processes" ++ whom ++ " to end: " ++ ids)
    attempt (endedWithin - saidAfter)
  case result of
    0 -> pure Nothing
    1 -> Just . ("processes do not end: " ++) <$> peekCString diag
    _ -> Just <$> peekCString diag

endUser :: CUid -> CInt -> CString -> CSize -> IO CInt
endGroup :: CPid -> CInt -> CString -> CSize -> IO CInt
#if defined(gnu_HOST_OS)
-- The Hurd's two functions wait for two minutes themselves before they give
-- up, and say on stderr what they still wait for: one call is all.
endUser uid _ = hurdEnding (c_hurd_end_user uid)
endGroup group _ = hurdEnding (c_hurd_end_group group)

hurdEnding :: (CString -> CSize -> IO CInt) -> CString -> CSize -> IO CInt
hurdEnding call diag size = do
  result <- call diag size
  pure (if result == 0 then 0 else -1)
#else
endUser = c_kill_user
endGroup = c_end_group
#endif

-- | On the Hurd the first failed ending of a user stands for as long as the
-- daemon runs.  A later look can miss what the first one counted: a process
-- that does not answer is known to be the user's by its process group, which
-- is learned from the processes ended in the same call.  So the user is not
-- looked at again and is not given out again.  A daemon started anew knows
-- nothing of it, which the report says.  On other systems the processes are
-- found by the user's id, and a later success is a real one.
stickingFailure :: BuildUser -> IO (Maybe String) -> IO (Maybe String)
#if defined(gnu_HOST_OS)
stickingFailure user ending = readIORef failedEndings >>= \earlier ->
  case Map.lookup (buildUserUid user) earlier of
    Just report -> pure (Just report)
    Nothing -> do
      failed <- fmap leftOver <$> ending
      forM_ failed $ \report -> atomicModifyIORef' failedEndings
        (\reports -> (Map.insert (buildUserUid user) report reports, ()))
      pure failed
  where
    leftOver detail = detail ++ "; build user " ++ C.unpack (buildUserName user)
      ++ " may have processes left, restart the system before restarting the daemon"

{-# NOINLINE failedEndings #-}
failedEndings :: IORef (Map.Map Word32 String)
failedEndings = unsafePerformIO (newIORef Map.empty)
#else
stickingFailure _ ending = ending
#endif

-- | End what is left of the process group that the builder PID led, where the
-- builder ran as the daemon's own user, so that it cannot be found by user.
endProcessGroupSaying :: (String -> IO ()) -> Int -> IO ()
endProcessGroupSaying say pid = do
  failed <- waitedFor (endGroup (fromIntegral pid)) " of the builder" say
  forM_ failed $ \detail ->
    throwIO (storeError ("cannot end the builder's processes: " ++ detail))

-- | Before the builder of USER is started; 'killUser' ends the note this
-- takes.  Only the Hurd takes one: of the tasks there are, so that a task
-- without an owner that appears later is known to be new.  Such a task is
-- taken for the build's while no other build is noted: that one build runs at
-- a time in a Hurd guest is assumed for these tasks alone, and with more they
-- are not touched.
beginUser :: BuildUser -> IO ()
#if defined(gnu_HOST_OS)
beginUser user = do
  noted <- c_begin_user (fromIntegral (buildUserUid user))
  unless (noted == 0) $ throwErrno ("cannot note the tasks there are before a build as `"
    ++ C.unpack (buildUserName user) ++ "'")
#else
beginUser _ = pure ()
#endif

-- | Drop what 'beginUser' noted, for a user that is not ended again.
forgetUser :: BuildUser -> IO ()
#if defined(gnu_HOST_OS)
forgetUser user = () <$ c_forget_user (fromIntegral (buildUserUid user))
#else
forgetUser _ = pure ()
#endif

killUser :: BuildUser -> IO ()
killUser = killUserSaying (logLine . C.pack . ("guix-daemon: " ++))

killUserSaying :: (String -> IO ()) -> BuildUser -> IO ()
killUserSaying say user = do
  failed <- stickingFailure user $ waitedFor (endUser (fromIntegral (buildUserUid user)))
    (" of build user " ++ C.unpack (buildUserName user)) say
  forM_ failed $ \detail -> do
    let suffix = if null detail then "" else ": " ++ detail
    throwIO (storeError ("cannot kill processes for uid `" ++ show (buildUserUid user)
      ++ "' (build user " ++ C.unpack (buildUserName user) ++ ")" ++ suffix))

withBuildUser :: forall a. UserPool -> (BuildUser -> IO a) -> IO a
withBuildUser = withBuildUserUsing killUser

-- Injectable only for the bounded unit tests of the exception boundary. The
-- daemon uses the real UID sweep above; the root VM checks its OS effects.
withBuildUserUsing :: forall a. (BuildUser -> IO ()) -> UserPool -> (BuildUser -> IO a) -> IO a
withBuildUserUsing sweep pool action = mask $ \restore -> do
  lease <- acquireUser pool
  let user = userLease lease
      -- A user whose processes cannot be ended is given to no other build of
      -- this daemon, and its lock stays held.
      retire :: SomeException -> IO ()
      retire exception = do
        let UserPool _ _ _ capacity = pool
        atomically (modifyTVar' capacity (subtract 1))
        forgetUser user
        logLine ("guix-daemon: build user `"
          <> buildUserName user <> "' is not used again: " <> failureText exception)
  sweep user `catch` \(exception :: SomeException) -> do
    -- A build that is cancelled here says nothing about its user.
    if isJust (fromException exception :: Maybe SomeAsyncException)
      then releaseLease pool lease
      else retire exception
    throwIO exception
  result <- try (restore (action user)) :: IO (Either SomeException a)
  cleanup <- try (uninterruptibleMask_ (sweep user)) :: IO (Either SomeException ())
  either retire (const (releaseLease pool lease)) cleanup
  case (result, cleanup) of
    (Left exception, _) -> throwIO exception
    (Right _, Left exception) -> throwIO exception
    (Right value, Right ()) -> pure value
