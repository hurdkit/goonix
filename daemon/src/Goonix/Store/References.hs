{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE GHC2024 #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE StrictData #-}

module Goonix.Store.References
  ( scanReferences
  , scanReferencesBytes
  , scanChunks
  , naiveReferences
  , referenceHash
  ) where

import Data.ByteString (ByteString)
import qualified Data.ByteString as B
import qualified Data.ByteString.Char8 as C
import qualified Data.ByteString.Unsafe as BU
import qualified Data.Map.Strict as Map
import qualified Data.Set as Set
import Goonix.Store.Base32 (base32Alphabet)
import Goonix.Store.Hash (Hash)
import Goonix.Store.Nar (hashNarWith)
import System.Posix.ByteString (RawFilePath)

-- Only the 32-byte hash part is looked for, as in references.cc.  A path
-- whose hash is already present is not searched for again.  Keeping every
-- path for a hash is necessary: two store names can have the same hash.
scanReferences :: RawFilePath -> [RawFilePath] -> IO (Set.Set RawFilePath, Hash)
scanReferences path candidates =
  scanReferencesBytes path (candidateTable candidates)

scanReferencesBytes :: RawFilePath -> Map.Map ByteString [RawFilePath] -> IO (Set.Set RawFilePath, Hash)
scanReferencesBytes path table = hashNarWith path $ \chunk state ->
  scanChunks [chunk] table state

-- The last 31 bytes are kept: a hash part which crosses into a chunk is looked
-- for in them and the first 31 bytes of it, any other in the chunk itself,
-- which is not copied for that.  The same function is used by the streaming NAR
-- scanner and the tests.
scanChunks :: [ByteString] -> Map.Map ByteString [RawFilePath]
  -> (ByteString, Set.Set RawFilePath) -> (ByteString, Set.Set RawFilePath)
scanChunks chunks table (initialTail, initialFound) =
  foldl step (initialTail, initialFound) chunks
  where
    step (carry, found) chunk =
      let across = search (carry <> B.take 31 chunk) table found
          found' = search chunk table across
          -- B.copy detaches the tail from the chunk's buffer: a view alone
          -- keeps the whole of it.  seq both components so the IORef holds
          -- evaluated values, not a chain of thunks which keeps every chunk
          -- (modifyIORef' forces only the pair).
          carry' = B.copy $ if B.length chunk >= 31
            then B.drop (B.length chunk - 31) chunk
            else let both = carry <> chunk
                 in B.drop (max 0 (B.length both - 31)) both
      in carry' `seq` found' `seq` (carry', found')

candidateTable :: [RawFilePath] -> Map.Map ByteString [RawFilePath]
candidateTable = Map.fromListWith (++) . concatMap candidate
  where
    candidate path = case referenceHash path of
      "" -> []
      hash -> [(hash, [path])]

referenceHash :: RawFilePath -> ByteString
referenceHash path =
  let name = snd (C.breakEnd (== '/') path)
      hash = B.takeWhile (/= 45) name
  in if B.length hash /= 32 || not (B.all (`B.elem` base32Alphabet) hash)
    then B.empty
    else hash

-- As search of the C++ daemon (references.cc): 32 bytes are looked at from
-- their end, and where one of them is in no hash part, the next to be looked at
-- begin behind it.  Most of what is scanned is passed over that way.
search :: ByteString -> Map.Map ByteString [RawFilePath] -> Set.Set RawFilePath -> Set.Set RawFilePath
search bytes table = go 0
  where
    limit = B.length bytes - 32
    go !i !found
      | i > limit = found
      | outside >= 0 = go (i + outside + 1) found
      | otherwise = go (i + 1) $ case Map.lookup (B.take 32 (B.drop i bytes)) table of
          Just paths -> foldr Set.insert found paths
          Nothing -> found
      where outside = lastOutside i 31
    -- The last position of the 32 at i whose byte no hash part has, or -1.
    lastOutside :: Int -> Int -> Int
    lastOutside !i !j
      | j < 0 = -1
      | BU.unsafeIndex inHashPart (fromIntegral (BU.unsafeIndex bytes (i + j))) == 0 = j
      | otherwise = lastOutside i (j - 1)

-- For every byte, whether it can be in a hash part.
inHashPart :: ByteString
inHashPart = B.pack [if B.elem byte base32Alphabet then 1 else 0 | byte <- [0 .. 255]]

naiveReferences :: ByteString -> [RawFilePath] -> Set.Set RawFilePath
naiveReferences bytes candidates = Set.fromList
  [ path | path <- candidates, B.isInfixOf (referenceHash path) bytes ]
