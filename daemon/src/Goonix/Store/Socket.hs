{-# LANGUAGE GHC2024 #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE StrictData #-}

-- Accepted sockets serialize protocol frames with one mutex. A writer that
-- is blocked on a dead peer must not leave a queue preventing disconnect.
-- Several threads use the connection of a client, and once it is closed the
-- number of its descriptor can name something else: the number stays in this
-- module, and is used only while the connection cannot be closed.
module Goonix.Store.Socket
  ( Socket
  , listenUnix
  , listenTcp
  , acceptSocket
  , acceptSocketUnless
  , awaitClient
  , fromFd
  , clientFromFd
  , closeSocket
  , shutdownSocket
  , readSocket
  , writeSocket
  , peerUid
  , peerGid
  , peerPid
  , isTcp
  , isListening
  , waitForDisconnect
  , setCloseOnExec
  ) where

import Control.Concurrent (ThreadId, forkIO, killThread, threadDelay, threadWaitReadSTM, threadWaitWriteSTM)
import Control.Concurrent.MVar (MVar, newMVar, putMVar, takeMVar, withMVar)
import Control.Concurrent.STM (STM, atomically, check, orElse, readTVar, registerDelay)
import Control.Exception (IOException, catch, finally, throwIO, try, uninterruptibleMask_)
import Control.Monad (forever, unless, void, when)
import Data.ByteString (ByteString)
import qualified Data.ByteString as B
import qualified Data.ByteString.Char8 as C
import Foreign.C.String (CString, withCString)
import Data.IORef (IORef, readIORef, writeIORef)
import Foreign.C.Error (Errno (..), errnoToIOError, getErrno, eAGAIN, eBADF, eINTR, eINVAL, eNOTSOCK, eOPNOTSUPP, ePIPE, eWOULDBLOCK)
import Foreign.C.Types (CInt (..), CUInt (..))
import Foreign.Marshal.Alloc (alloca)
import Foreign.Ptr (Ptr)
import Foreign.Storable (peek)
import System.IO.Error (eofErrorType, mkIOError, userError)
import GHC.Conc (closeFdWith)
import GHC.IO.Exception (ioe_errno)
import System.Posix.ByteString (RawFilePath)
import System.Posix.IO (closeFd, setFdOption, FdOption (CloseOnExec, NonBlockingRead))
import System.Posix.IO.ByteString (fdRead, fdWrite)
import System.Posix.Types (Fd (..))

-- | A descriptor and, for the connection of a client, what its users share.
data Socket = Socket !Fd !(Maybe Connection)

data Connection = Connection
  { connectionWriter :: !(MVar ())
    -- ^ One frame at a time.  Held while the writer waits.
  , connectionOpen :: !(MVar Bool)
    -- ^ Held for each system call on the descriptor, never while waiting.
  }

-- | The connection of a client, on the descriptor of its socket.
clientFromFd :: Fd -> IO Socket
clientFromFd fd = do
  writer <- newMVar ()
  open <- newMVar True
  -- Non-blocking so that no use waits while it holds the descriptor, and so
  -- that waits go through the IO manager instead of holding a capability.
  setFdOption fd NonBlockingRead True
  pure (Socket fd (Just (Connection writer open)))

-- | Use the descriptor while it cannot be closed; 'Nothing' if it has been.
-- ACTION must not wait.
whileOpen :: Socket -> IO a -> IO (Maybe a)
whileOpen (Socket _ Nothing) action = Just <$> action
whileOpen (Socket _ (Just connection)) action =
  withMVar (connectionOpen connection) $ \open ->
    if open then Just <$> action else pure Nothing

-- | Wait until the descriptor is ready or the connection is closed.  The
-- interest is registered while it cannot be closed, so never for a number
-- which names something else.
await :: Socket -> (Fd -> IO (STM (), IO ())) -> IO ()
await socket@(Socket fd _) interest =
  whileOpen socket (interest fd) >>= mapM_ (\(ready, forget) ->
    (atomically ready `finally` forget) `catch` \(failure :: IOException) ->
      -- Closing the descriptor ends a wait in this way.
      whileOpen socket (pure ()) >>= mapM_ (const (throwIO failure)))

foreign import ccall unsafe "goonix_listen_unix" c_listen_unix :: CString -> IO CInt
foreign import ccall unsafe "goonix_socket_errno" c_socket_errno :: IO CInt
foreign import ccall safe "goonix_listen_tcp" c_listen_tcp :: CString -> CString -> IO CInt
foreign import ccall safe "goonix_accept" c_accept :: CInt -> IO CInt
foreign import ccall unsafe "goonix_accept_ready" c_accept_ready :: CInt -> IO CInt
foreign import ccall unsafe "goonix_peer_uid" c_peer_uid :: CInt -> Ptr CUInt -> IO CInt
foreign import ccall unsafe "goonix_peer_gid" c_peer_gid :: CInt -> Ptr CUInt -> IO CInt
foreign import ccall unsafe "goonix_peer_pid" c_peer_pid :: CInt -> Ptr CInt -> IO CInt
foreign import ccall unsafe "goonix_is_tcp" c_is_tcp :: CInt -> IO CInt
foreign import ccall unsafe "goonix_is_listening" c_is_listening :: CInt -> IO CInt
foreign import ccall unsafe "goonix_peek_socket" c_peek_socket :: CInt -> IO CInt
foreign import ccall unsafe "shutdown" c_shutdown :: CInt -> CInt -> IO CInt

listenUnix :: RawFilePath -> IO Socket
listenUnix path = (\fd -> Socket (Fd fd) Nothing) <$> do
  result <- B.useAsCString path c_listen_unix
  if result >= 0
    then pure result
    else do
      errno <- c_socket_errno
      let file = C.unpack path
          errnoText = ": errno=" ++ show (case errno of CInt number -> number)
          message = case result of
            -1 -> "cannot create Unix domain socket" ++ errnoText
            -2 -> "creating directory for socket '" ++ file ++ "'" ++ errnoText
            -3 -> "cannot change current directory to socket directory of '" ++ file ++ "'" ++ errnoText
            -4 -> "socket file name '" ++ file ++ "' is too long"
            -5 -> "cannot bind to socket '" ++ file ++ "'" ++ errnoText
            -6 -> "cannot change current directory back from socket '" ++ file ++ "'" ++ errnoText
            -7 -> "cannot listen on socket '" ++ file ++ "'" ++ errnoText
            _ -> "cannot bind/listen on Unix socket '" ++ file ++ "'" ++ errnoText
      socketError message

listenTcp :: String -> String -> IO Socket
listenTcp host service = (\fd -> Socket (Fd fd) Nothing) <$> withCString host (\host' -> withCString service $ \service' -> do
  fd <- c_listen_tcp host' service'
  if fd < 0 then socketError "cannot bind/listen on TCP socket" else pure fd)

acceptSocket :: Socket -> IO Socket
acceptSocket (Socket (Fd fd) _) = do
  client <- c_accept fd
  if client < 0 then do
    errno <- getErrno
    socketError ("cannot accept client: errno=" ++ show (case errno of Errno number -> number))
    else clientFromFd (Fd client)

-- | Accept the next client, or return 'Nothing' as soon as @stop@ succeeds.
-- 'acceptSocket' sits in a foreign call that nothing can interrupt, so a
-- daemon that has been asked to stop could not leave it before one more
-- client arrived.  Here the listening socket is non-blocking and the wait is
-- the runtime's, taken together with @stop@.
--
-- Only an error which says that the listening socket itself is of no use is
-- thrown.  Any other one concerns one client, or what this process or the
-- system is short of for now: it goes to SAY, once until nobody waits any more
-- (FAILING remembers that), and the next try waits a moment, as the socket
-- stays readable while there is a client who cannot be taken.
acceptSocketUnless :: IORef Bool -> (String -> IO ()) -> STM () -> Socket -> IO (Maybe Socket)
acceptSocketUnless failing say stop (Socket fd@(Fd raw) _) = do
  setFdOption fd NonBlockingRead True
  next
  where
    next = do
      client <- c_accept_ready raw
      if client >= 0
        then try (clientFromFd (Fd client)) >>= \case
          Right connection -> pure (Just connection)
          Left (failure :: IOException) -> closeFd (Fd client) >> again (show failure)
        else if client == noClientWaiting
          then do
            writeIORef failing False
            (ready, forget) <- threadWaitReadSTM fd
            stopped <- atomically ((True <$ stop) `orElse` (False <$ ready)) `finally` forget
            if stopped then pure Nothing else next
          else do
            errno <- getErrno
            let failure = show (errnoToIOError "cannot accept a client" errno Nothing Nothing)
            if errno `elem` [eBADF, eINVAL, eNOTSOCK, eOPNOTSUPP]
              then socketError failure
              else again failure
    again failure = do
      said <- readIORef failing
      unless said $ say failure >> writeIORef failing True
      waited <- registerDelay 100000
      stopped <- atomically ((True <$ stop) `orElse` (False <$ (readTVar waited >>= check)))
      if stopped then pure Nothing else next
    noClientWaiting = -2

-- | When a client waits on a listening socket, and how to give the wait up.
awaitClient :: Socket -> IO (STM (), IO ())
awaitClient (Socket fd _) = threadWaitReadSTM fd

fromFd :: Fd -> Socket
fromFd fd = Socket fd Nothing

-- | Close, once.  Later uses find the connection gone: they do not reach
-- whatever has the number then.  It counts as closed whatever closeFd says, for
-- the number can be free, and another's, also when that fails.
closeSocket :: Socket -> IO ()
closeSocket socket@(Socket fd shared) = case shared of
  Nothing -> closeFd fd
  -- The lock is never held while waiting, so this is short, and an interrupted
  -- close cannot leave the descriptor behind.
  Just connection -> uninterruptibleMask_ $ do
    -- First, so that a write which waits for a client that does not read ends.
    shutdownSocket socket
    open <- takeMVar (connectionOpen connection)
    when open (closeFdWith closeFd fd)
      `finally` putMVar (connectionOpen connection) False

-- | Shut down both directions of a socket without closing its descriptor.
-- A peer thread blocked in a read wakes with end-of-file (so its owner can
-- run its cleanups and be the one to close the descriptor); closing the
-- descriptor from another thread would not reliably wake it.  Errors
-- (already shut down, not connected) are ignored: the caller's intent --
-- the peer is going away -- is already satisfied.
shutdownSocket :: Socket -> IO ()
shutdownSocket socket@(Socket (Fd raw) _) = void (whileOpen socket (c_shutdown raw 2))

-- Read up to @size@ bytes, waiting through the GHC IO manager when the socket is
-- non-blocking and empty.  A raw blocking fdRead would hold this thread's GHC
-- capability until the client sends something; the next GC needs every capability
-- to stop, so one idle client would freeze every other client and build in the
-- process.  The wait releases the capability while parked (and is
-- interruptible).  A blocking descriptor (e.g. an activation socket) still reads
-- directly; the connections of clients are non-blocking (clientFromFd).  A
-- closed connection is at its end: the error is that of a client which has gone.
readSocket :: Socket -> Int -> IO ByteString
readSocket socket@(Socket fd _) size = go
  where
    go = whileOpen socket ((Just <$> fdRead fd (fromIntegral size)) `catch` wouldBlock) >>= \case
      Nothing -> ioError (mkIOError eofErrorType "readSocket" Nothing Nothing)
      Just (Just bytes) -> pure bytes
      Just Nothing -> await socket threadWaitReadSTM >> go
    wouldBlock :: IOException -> IO (Maybe ByteString)
    wouldBlock e
      | isWouldBlock e = pure Nothing
      | otherwise = throwIO e
    isWouldBlock e =
      let errno = ioe_errno e
      in errno == Just (case eAGAIN of Errno n -> n)
         || errno == Just (case eWOULDBLOCK of Errno n -> n)

writeSocket :: Socket -> ByteString -> IO ()
writeSocket socket@(Socket _ shared) bytes = case shared of
  Nothing -> writeFrame socket bytes
  Just connection -> withMVar (connectionWriter connection) (const (writeFrame socket bytes))

-- Wait for a hang-up without consuming a protocol byte.  The wait is the GHC
-- runtime's, so killThread also stops it promptly.  If a client sends input
-- while an operation is running, leave it queued and sleep until the
-- operation's owner stops this watcher.
waitForDisconnect :: Socket -> IO ()
waitForDisconnect socket@(Socket (Fd raw) _) = wait
  where
    wait = do
      await socket threadWaitReadSTM
      whileOpen socket (c_peek_socket raw) >>= \case
        Nothing -> pure ()
        Just 0 -> pure ()
        Just 3 -> pure ()
        Just 1 -> forever (threadDelay maxBound)
        Just _ -> wait

-- Write all bytes, waiting through the IO manager when a non-blocking socket's
-- send buffer is full (a client that is not reading).  A raw blocking fdWrite
-- would hold the capability for as long as the client stalls; the wait
-- releases it.  A blocking descriptor writes directly.  On a closed
-- connection the error is that of a client which has gone.
writeFrame :: Socket -> ByteString -> IO ()
writeFrame _ bytes | B.null bytes = pure ()
writeFrame socket@(Socket fd _) bytes =
  whileOpen socket ((Just <$> fdWrite fd bytes) `catch` wouldBlock) >>= \case
    Nothing -> ioError (errnoToIOError "writeSocket" ePIPE Nothing Nothing)
    Just Nothing -> await socket threadWaitWriteSTM >> writeFrame socket bytes
    Just (Just n)
      | n == 0 -> socketError "cannot write to socket"
      | otherwise -> writeFrame socket (B.drop (fromIntegral n) bytes)
  where
    wouldBlock :: IOException -> IO (Maybe a)
    wouldBlock e
      | isWouldBlock e = pure Nothing
      | otherwise = throwIO e
    isWouldBlock e =
      let errno = ioe_errno e
      in errno == Just (case eAGAIN of Errno n -> n)
         || errno == Just (case eWOULDBLOCK of Errno n -> n)

peerUid :: Socket -> IO (Maybe CUInt)
peerUid (Socket (Fd fd) _) = alloca $ \uid -> do
  result <- c_peer_uid fd uid
  if result == 0 then Just <$> peek uid else pure Nothing

peerGid :: Socket -> IO (Maybe CUInt)
peerGid (Socket (Fd fd) _) = alloca $ \gid -> do
  result <- c_peer_gid fd gid
  if result == 0 then Just <$> peek gid else pure Nothing

-- | The PID of the process at the other end of a Unix-domain socket, as it
-- was when it connected (C++ acceptConnection, cred.pid).
peerPid :: Socket -> IO (Maybe CInt)
peerPid (Socket (Fd fd) _) = alloca $ \pid -> do
  result <- c_peer_pid fd pid
  if result == 0 then Just <$> peek pid else pure Nothing

isTcp :: Socket -> IO Bool
isTcp (Socket (Fd fd) _) = (== 1) <$> c_is_tcp fd

isListening :: Socket -> IO Bool
isListening (Socket (Fd fd) _) = (== 1) <$> c_is_listening fd

setCloseOnExec :: Socket -> Bool -> IO ()
setCloseOnExec (Socket fd _) enabled = setFdOption fd CloseOnExec enabled

socketError :: String -> IO a
socketError message = throwIO (userError message)
