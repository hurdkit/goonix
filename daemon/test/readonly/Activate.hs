{-# LANGUAGE GHC2024 #-}
{-# LANGUAGE StrictData #-}
module Main where
import Control.Monad (void, when)
import Foreign.C.String (CString, withCString)
import Foreign.C.Types (CInt (..))
import System.Environment (getArgs, setEnv)
import System.Posix.Process (executeFile, getProcessID)
import System.Posix.IO (setFdOption, FdOption (..), dupTo)
import System.Posix.Types (Fd (..))

-- The daemon's own: the directory made, what was at the path removed, a socket
-- bound and listening.
foreign import ccall safe "goonix_listen_unix" c_listen_unix :: CString -> IO CInt

main :: IO ()
main = getArgs >>= \case
  [socketPath, daemon, store, db] -> activate socketPath daemon store db
  _ -> error "usage: Activate SOCKET DAEMON STORE DATABASE"

activate :: FilePath -> FilePath -> FilePath -> FilePath -> IO ()
activate socketPath daemon store db = do
  fd <- withCString socketPath c_listen_unix
  when (fd < 0) $ error ("cannot listen on " ++ socketPath)
  when (fd /= 3) $ void (dupTo (Fd fd) (Fd 3))
  setFdOption (Fd 3) CloseOnExec False
  pid <- getProcessID
  setEnv "LISTEN_PID" (show pid)
  setEnv "LISTEN_FDS" "1"
  setEnv "NIX_STORE_DIR" store
  setEnv "GUIX_DATABASE_PATH" db
  setEnv "GUIX_DAEMON_SOCKET" socketPath
  executeFile daemon False ["--disable-chroot", "--substitute-urls=file:///tmp/goonix-substitute"] Nothing
