{-# LANGUAGE GHC2024 #-}
-- | What the daemon says on its standard error.  A module of its own: it needs
-- nothing of the store, so that any module can use it.
module Goonix.Failure
  ( failureText
  , logLine
  , ownFailure
  , Rejection (..)
  , reject
  ) where

import Control.Exception (Exception (displayException), SomeException (..), throwIO)
import Data.ByteString (ByteString)
import qualified Data.ByteString.Char8 as C
import Foreign.C.Types (CInt)
import GHC.IO.Exception (IOException (..))
import System.IO (stderr)

-- | The text of what was thrown, as C++ prints it (@what()@): the message
-- alone.  The daemon's own exceptions give it by 'displayException', so it is
-- never to be had by 'show'.  An IOError keeps its usual text.
failureText :: SomeException -> ByteString
failureText (SomeException exception) = C.pack (displayException exception)

-- | A failure of a system call or of a helper, worded as 'userError' words
-- it, with the number of errno: by that a caller tells that the daemon is out
-- of something.
ownFailure :: CInt -> String -> IOException
ownFailure number text = (userError text) { ioe_errno = Just number }

-- | A judgement of what was looked at, C++'s BuildError: what a check of a
-- build's outputs raises when it refuses them, and the only failure after the
-- builder which is remembered against the derivation.  Whatever else goes
-- wrong there says nothing of what was built.
newtype Rejection = Rejection ByteString

instance Show Rejection where
  show (Rejection message) = C.unpack message

instance Exception Rejection

reject :: String -> IO a
reject = throwIO . Rejection . C.pack

-- | Say a line on standard error, in one write: neither another writer's line
-- nor the end of the process can then fall inside it.  The handle is not
-- buffered, so a 'String' written to it goes out a character at a time; every
-- line the daemon says goes through here.
logLine :: ByteString -> IO ()
logLine line = C.hPutStr stderr (C.snoc line '\n')
