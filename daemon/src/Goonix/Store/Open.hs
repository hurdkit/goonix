-- | goonix: files at names which a builder or a client may have shaped.  A
-- symbolic link at the name itself is not followed, and what is read or
-- written is a regular file.
module Goonix.Store.Open
  ( pathExists
  , withFileForReading
  , withNewFile
  , readPlainFile
  ) where

import Control.Exception (IOException, bracket, onException, throwIO, try)
import Control.Monad (unless)
import Data.ByteString (ByteString)
import qualified Data.ByteString as B
import qualified Data.ByteString.Char8 as C
import System.IO (Handle, hClose, hFileSize)
import System.IO.Error (isDoesNotExistError)
import System.Posix.ByteString (RawFilePath)
import qualified System.Posix.Files.ByteString as Files
import System.Posix.IO.ByteString (OpenFileFlags (..), OpenMode (ReadOnly, WriteOnly), closeFd, defaultFileFlags, fdToHandle, openFd)
import System.Posix.Types (Fd, FileMode)

-- | C++ pathExists: whether anything has the name PATH.
pathExists :: RawFilePath -> IO Bool
pathExists path = do
  result <- try (Files.getSymbolicLinkStatus path)
  case result of
    Right _ -> pure True
    Left exception | isDoesNotExistError exception -> pure False
                   | otherwise -> throwIO (exception :: IOException)

-- | Read the regular file PATH.  Anything else is refused, and is not waited
-- for.
withFileForReading :: RawFilePath -> (Handle -> IO a) -> IO a
withFileForReading path = bracket open hClose
  where
    open = do
      fd <- openFd path ReadOnly defaultFileFlags { nofollow = True, nonBlock = True, cloexec = True }
      (do status <- Files.getFdStatus fd
          unless (Files.isRegularFile status)
            (throwIO (userError (C.unpack path ++ " is not a regular file")))
          fdToHandle fd) `onException` closeFd fd

-- | Create the file PATH, which must not exist, with MODE less what the umask
-- takes.  The action gets the handle and the descriptor under it, so that it
-- can change the file without naming it again.
withNewFile :: RawFilePath -> FileMode -> (Handle -> Fd -> IO a) -> IO a
withNewFile path mode action = bracket create (hClose . fst) (uncurry action)
  where
    create = do
      fd <- openFd path WriteOnly defaultFileFlags
        { creat = Just mode, exclusive = True, nofollow = True, cloexec = True }
      handle <- fdToHandle fd `onException` closeFd fd
      pure (handle, fd)

-- | The bytes of the plain file PATH, as many as it has when it is opened
-- (C++ readFile, util.cc).
readPlainFile :: RawFilePath -> IO ByteString
readPlainFile path = withFileForReading path $ \handle ->
  hFileSize handle >>= B.hGet handle . fromIntegral
