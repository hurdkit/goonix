{-# LANGUAGE GHC2024 #-}
{-# LANGUAGE StrictData #-}
-- | What lstat says of a node, asked so that no translator is started on the
-- Hurd.  There even lstat starts a passive translator which lies on a node,
-- and the node behind it answers for it: a node a build or a user could have
-- made would then choose what the daemon sees, or not answer and keep it
-- waiting.  The node is therefore opened with O_NOLINK and O_NOTRANS and
-- fstat'ed; Linux asks lstat.
--
-- A node with a translator on it is not a regular file, a directory or a
-- link: 'isDirectory', 'isRegularFile', 'isSymbolicLink' and the three
-- functions of a 'PlainStatus' are False for it.
module Goonix.Store.Plain
  ( PlainStatus (..)
  , NodeLook (..)
  , lookAt
  , lookThroughOwn
  , plainDirectory
  , plainRegularFile
  , plainSymbolicLink
  , isDirectory
  , isRegularFile
  , isSymbolicLink
  ) where

import Data.Bits ((.&.))
import Data.Word (Word64)
import Foreign.C.Error (Errno (..), getErrno)
import Foreign.C.String (CString)
import Foreign.C.Types (CInt (..), CUInt (..))
import Foreign.Marshal.Alloc (alloca)
import Foreign.Ptr (Ptr)
import Foreign.Storable (peek)
import Goonix.Failure (ownFailure)
import System.Posix.ByteString (RawFilePath)
import qualified System.Posix.Files.ByteString as Files
import System.Posix.Types (FileMode, FileOffset, LinkCount, UserID)
import System.Posix.User (getEffectiveUserID)
import qualified Data.ByteString as B
import qualified Data.ByteString.Char8 as C

-- | The fields of a node that the daemon looks at.
data PlainStatus = PlainStatus
  { plainMode :: !FileMode
  , plainSize :: !FileOffset
  , plainLinks :: !LinkCount
  , plainOwner :: !UserID
  }

-- | What is at a name: nothing, a plain node, or a node with a translator on
-- it and the node's owner.
data NodeLook
  = NoNode
  | TranslatorNode !UserID
  | PlainNode !PlainStatus

-- | lstat of PATH, asked so that no translator is started.
lookAt :: RawFilePath -> IO NodeLook
lookAt path = B.useAsCString path $ \path' ->
  alloca $ \mode' -> alloca $ \size' -> alloca $ \links' -> alloca $ \owner' -> do
    answer <- c_plain_stat path' mode' size' links' owner'
    case answer of
      0 -> do
        mode <- peek mode'
        size <- peek size'
        links <- peek links'
        owner <- peek owner'
        pure (PlainNode (PlainStatus (fromIntegral mode) (fromIntegral size)
                                    (fromIntegral links) (fromIntegral owner)))
      1 -> pure NoNode
      2 -> TranslatorNode . fromIntegral <$> peek owner'
      _ -> do
        Errno number <- getErrno
        ioError (ownFailure number ("cannot look at `" ++ C.unpack path
                                    ++ "': errno=" ++ show number))

-- | 'lookAt', but a translator on a node of the daemon's own user is asked:
-- only the administrator can have set it, as for a file system mounted there.
lookThroughOwn :: RawFilePath -> IO NodeLook
lookThroughOwn path = do
  look <- lookAt path
  self <- getEffectiveUserID
  case look of
    TranslatorNode owner | owner == self -> do
      status <- Files.getSymbolicLinkStatus path
      pure (PlainNode (PlainStatus (Files.fileMode status) (Files.fileSize status)
                                   (Files.linkCount status) (Files.fileOwner status)))
    _ -> pure look

plainDirectory :: PlainStatus -> Bool
plainDirectory status = fileType status == 0o040000

plainRegularFile :: PlainStatus -> Bool
plainRegularFile status = fileType status == 0o100000

plainSymbolicLink :: PlainStatus -> Bool
plainSymbolicLink status = fileType status == 0o120000

isDirectory :: NodeLook -> Bool
isDirectory (PlainNode status) = plainDirectory status
isDirectory _ = False

isRegularFile :: NodeLook -> Bool
isRegularFile (PlainNode status) = plainRegularFile status
isRegularFile _ = False

isSymbolicLink :: NodeLook -> Bool
isSymbolicLink (PlainNode status) = plainSymbolicLink status
isSymbolicLink _ = False

fileType :: PlainStatus -> FileMode
fileType status = plainMode status .&. 0o170000

-- Safe: a node may answer late, and the other threads have to go on then.
foreign import ccall safe "goonix_plain_stat"
  c_plain_stat :: CString -> Ptr CUInt -> Ptr Word64 -> Ptr Word64 -> Ptr CUInt -> IO CInt
