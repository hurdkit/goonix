{-# LANGUAGE GHC2024 #-}
-- | What the daemon says of something thrown.  A module of its own: it needs
-- nothing of the store, so that any module can use it.
module Goonix.Failure
  ( failureText
  ) where

import Control.Exception (Exception (displayException), SomeException (..))
import Data.ByteString (ByteString)
import qualified Data.ByteString.Char8 as C

-- | The text of what was thrown, as C++ prints it (@what()@): the message
-- alone.  The daemon's own exceptions give it by 'displayException', so it is
-- never to be had by 'show'.  An IOError keeps its usual text.
failureText :: SomeException -> ByteString
failureText (SomeException exception) = C.pack (displayException exception)
