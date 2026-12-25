{-# LANGUAGE GHC2024 #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE StrictData #-}

module Goonix.Store.Path
  ( validateStoreName
  , makeStorePath
  , makeOutputPath
  , makeFixedOutputPath
  , makeTextPath
  , makeTextPathFromHash
  , storePathToName
  ) where

import Data.ByteString (ByteString)
import qualified Data.ByteString as B
import qualified Data.ByteString.Char8 as C
import Data.List (sort)
import Goonix.Store.Base32
import Goonix.Store.Hash

validateStoreName :: ByteString -> Either String ()
validateStoreName name
  | B.null name = Left "empty string is not a valid name"
  | B.index name 0 == 46 = Left ("invalid name: `" ++ C.unpack name ++ "' (can't begin with dot)")
  | Just c <- B.find (\c -> not ((c >= 65 && c <= 90) || (c >= 97 && c <= 122) || (c >= 48 && c <= 57) || c `B.elem` "+-._?=")) name =
      Left ("invalid character `" ++ [C.index (B.singleton c) 0] ++ "' in name `" ++ C.unpack name ++ "'")
  | otherwise = Right ()

-- | Every path made from a name is made here, and no name that is not a store
-- name makes one: C++ makeStorePath runs checkStoreName (store-api.cc).
makeStorePath :: ByteString -> ByteString -> ByteString -> ByteString -> Either String ByteString
makeStorePath store type' hash name = do
  validateStoreName name
  let input = type' <> ":sha256:" <> encodeBase16 hash <> ":" <> store <> ":" <> name
      compressed = compressHash 20 (sha256 input)
  pure (store <> "/" <> encodeBase32 compressed <> "-" <> name)

makeOutputPath :: ByteString -> ByteString -> ByteString -> ByteString -> Either String ByteString
makeOutputPath store id' hash name = makeStorePath store ("output:" <> id') hash (name <> if id' == "out" then "" else "-" <> id')

makeFixedOutputPath :: ByteString -> Bool -> HashAlgorithm -> ByteString -> ByteString -> Either String ByteString
makeFixedOutputPath store recursive algorithm hash name
  | algorithm == SHA256 && recursive = makeStorePath store "source" hash name
  | otherwise = makeStorePath store "output:out"
      (sha256 ("fixed:out:" <> (if recursive then "r:" else "") <> algorithmName algorithm <> ":" <> encodeBase16 hash <> ":")) name

makeTextPath :: ByteString -> ByteString -> ByteString -> [ByteString] -> Either String ByteString
makeTextPath store name contents = makeTextPathFromHash store name (sha256 contents)

-- | The path of the text whose SHA-256 is DIGEST.
makeTextPathFromHash :: ByteString -> ByteString -> ByteString -> [ByteString] -> Either String ByteString
makeTextPathFromHash store name digest references =
  makeStorePath store (B.intercalate ":" ("text" : sort references)) digest name

storePathToName :: ByteString -> ByteString -> ByteString
storePathToName store path = B.drop (B.length store + 34) path
