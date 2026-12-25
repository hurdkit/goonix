-- The search for references passes over what cannot be in a hash part.  The
-- search which looked at every offset is kept here, and both find the same:
-- with a hash part put at every offset around the borders of chunks, and over
-- data of few bytes, where parts overlap and lie anywhere.
--
--   reference-scan SCRATCH           the checks
--   reference-scan --store STORE     both searches over every item of STORE,
--                                    all of its items looked for in each
--   reference-scan --store STORE K N the same for every Nth item from the Kth,
--                                    for N processes beside each other
module Main (main) where

import Control.Exception (SomeException, try)
import Control.Monad (forM, forM_, unless, when)
import Data.Bits (shiftR)
import Data.ByteString (ByteString)
import qualified Data.ByteString as B
import qualified Data.ByteString.Char8 as C
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.List (sort)
import qualified Data.Map.Strict as Map
import qualified Data.Set as Set
import Data.Word (Word64)
import Goonix.Store.Base32 (base32Alphabet)
import Goonix.Store.Nar (hashNarWith)
import Goonix.Store.References
import System.Environment (getArgs)
import System.Exit (exitFailure)
import System.Posix.ByteString (RawFilePath)
import System.Posix.Directory.ByteString (closeDirStream, openDirStream, readDirStream)

type Table = Map.Map ByteString [RawFilePath]
type State = (ByteString, Set.Set RawFilePath)

slowSearch :: ByteString -> Table -> Set.Set RawFilePath -> Set.Set RawFilePath
slowSearch bytes table initial = go 0 initial
  where
    limit = B.length bytes - 32
    go i found
      | i > limit = found
      | otherwise =
          let candidate = B.take 32 (B.drop i bytes)
          in if B.all (`B.elem` base32Alphabet) candidate
            then case Map.lookup candidate table of
              Just paths -> go (i + 1) (foldr Set.insert found paths)
              Nothing -> go (i + 1) found
            else go (i + 1) found

slowChunks :: [ByteString] -> Table -> State -> State
slowChunks chunks table start = foldl step start chunks
  where
    step (carry, found) chunk =
      let combined = carry <> chunk
          found' = slowSearch combined table found
          carry' = B.copy (B.drop (max 0 (B.length combined - 31)) combined)
      in carry' `seq` found' `seq` (carry', found')

tableOf :: [RawFilePath] -> Table
tableOf paths = Map.fromListWith (++)
  [(part, [path]) | path <- paths, let part = referenceHash path, not (B.null part)]

found :: Table -> [ByteString] -> Set.Set RawFilePath
found table chunks = snd (scanChunks chunks table (B.empty, Set.empty))

chunksOf :: Int -> ByteString -> [ByteString]
chunksOf size bytes
  | B.null bytes = []
  | otherwise = let (chunk, rest) = B.splitAt size bytes in chunk : chunksOf size rest

-- | The chunks of BYTES with the lengths of SIZES, which may be zero.
cut :: [Int] -> ByteString -> [ByteString]
cut (size : sizes) bytes
  | B.null bytes = []
  | otherwise = let (chunk, rest) = B.splitAt size bytes in chunk : cut sizes rest
cut [] bytes = [bytes]

numbers :: Word64 -> [Int]
numbers = map (\x -> fromIntegral (x `shiftR` 33)) . tail
  . iterate (\x -> x * 6364136223846793005 + 1442695040888963407)

check :: String -> Set.Set RawFilePath -> Set.Set RawFilePath -> IO ()
check what expected actual = unless (actual == expected) $ do
  putStrLn (what ++ ": expected " ++ show (Set.toList expected)
    ++ ", found " ++ show (Set.toList actual))
  exitFailure

-- A hash part at every offset around the borders of chunks.
borders :: IO ()
borders = do
  let part = base32Alphabet
      paths = ["/gnu/store/" <> part <> "-a", "/gnu/store/" <> part <> "-same-part"]
      other = "/gnu/store/" <> B.reverse part <> "-absent"
      table = tableOf (other : paths)
      expected = Set.fromList paths
      -- Bytes of no hash part; bytes which all could be; both.
      fillers = [ \n -> B.replicate n 0x20
                , \n -> B.replicate n 0x30
                , \n -> B.take n (B.concat (replicate (n `div` 8 + 1) "/store/a")) ]
      at filler total position = filler position <> part <> filler (total - position)
  forM_ (zip [1 :: Int ..] fillers) $ \(which, filler) -> do
    let name what = what ++ ", filler " ++ show which
    forM_ [1 .. 80] $ \size ->
      forM_ [0 .. 170] $ \position ->
        check (name ("chunks of " ++ show size ++ " at " ++ show position)) expected
          (found table (chunksOf size (at filler 200 position)))
    let large = 1048576
    forM_ [large - 40 .. large + 8] $ \position ->
      check (name ("chunks of 1 MiB at " ++ show position)) expected
        (found table (chunksOf large (at filler (large + 64) position)))
    -- Lengths which change from chunk to chunk, some of them zero.
    forM_ [0 .. 2000] $ \seed -> do
      let sizes = map (`mod` 71) (numbers seed)
          position = head (numbers (seed + 1000000)) `mod` 400
      check (name ("uneven chunks, seed " ++ show seed)) expected
        (found table (cut sizes (at filler 440 position)))
    check (name "none") Set.empty (found table (chunksOf 7 (filler 500)))

-- Data of two bytes of hash parts and one of none, and parts taken from it:
-- they overlap, begin anywhere and are found in no particular order.
overlapping :: IO ()
overlapping = forM_ [0 .. 400 :: Word64] $ \seed -> do
  let rarity = 2 + fromIntegral (seed `mod` 90)
      bytes = B.pack
        [ if n `mod` rarity == 0 then 0x20 else 0x30 + fromIntegral ((n `div` rarity) `mod` 2)
        | n <- take 4000 (numbers seed) ]
      here = [ B.take 32 (B.drop (n `mod` (B.length bytes - 31)) bytes)
             | n <- take 200 (numbers (seed + 500000)) ]
      elsewhere = [ B.pack [0x30 + fromIntegral (n `mod` 2) | n <- take 32 (numbers (seed * 7 + k))]
                  | k <- [1 .. 5] ]
      paths = [ "/gnu/store/" <> part <> "-" <> C.pack (show k)
              | (k, part) <- zip [0 :: Int ..] (here ++ elsewhere) ]
      table = tableOf paths
      expected = naiveReferences bytes (concat (Map.elems table))
      sizes = map (`mod` (if seed `mod` 3 == 0 then 6 else 200)) (numbers (seed + 900000))
      chunks = cut sizes bytes
  check ("overlapping, seed " ++ show seed) expected (found table chunks)
  check ("overlapping, every offset, seed " ++ show seed) expected
    (snd (slowChunks chunks table (B.empty, Set.empty)))
  check ("overlapping, one chunk, seed " ++ show seed) expected (found table [bytes])

-- Both over a file, as the daemon reads it.
overFile :: RawFilePath -> IO ()
overFile scratch = do
  let file = scratch <> "/scanned"
      part = base32Alphabet
      path = "/gnu/store/" <> part <> "-a"
  B.writeFile (C.unpack file) (B.replicate (1048576 - 5) 0x30 <> part <> B.replicate 100 0x20)
  (new, _) <- scanReferences file [path]
  check "over a file" (Set.singleton path) new

entries :: RawFilePath -> IO [RawFilePath]
entries directory = do
  stream <- openDirStream directory
  let loop names = do
        name <- readDirStream stream
        if B.null name then pure (sort names)
        else loop (if name `elem` [".", "..", ".links"] then names else name : names)
  names <- loop []
  closeDirStream stream
  pure names

overStore :: RawFilePath -> Int -> Int -> IO ()
overStore store first every = do
  names <- entries store
  let paths = [store <> "/" <> name | name <- names]
      table = tableOf paths
  hits <- newIORef (0 :: Int)
  results <- forM [path | (i, path) <- zip [0 ..] paths, i `mod` every == first] $ \path -> do
    outcome <- try $ do
      (new, hash) <- hashNarWith path (\chunk -> scanChunks [chunk] table)
      (old, again) <- hashNarWith path (\chunk -> slowChunks [chunk] table)
      unless (hash == again) $ ioError (userError "changed between the two readings")
      modifyIORef' hits (+ Set.size old)
      when (new /= old) $ do
        C.putStrLn ("DIFFERS " <> path)
        forM_ (Set.toList (Set.difference old new)) $ C.putStrLn . ("  not found " <>)
        forM_ (Set.toList (Set.difference new old)) $ C.putStrLn . ("  only found now " <>)
      pure (new == old)
    case outcome of
      Right same -> pure (Just same)
      Left failure -> do
        C.putStrLn ("NOT COMPARED " <> path <> ": " <> C.pack (show (failure :: SomeException)))
        pure Nothing
  total <- readIORef hits
  let differ = length [() | Just False <- results]
      skipped = length [() | Nothing <- results]
  putStrLn (show (length results) ++ " items, " ++ show (Map.size table) ++ " hash parts looked for, "
    ++ show total ++ " hits, " ++ show differ ++ " items differ, " ++ show skipped ++ " not compared")
  unless (differ == 0 && skipped == 0) exitFailure

main :: IO ()
main = getArgs >>= \arguments -> case arguments of
  ["--store", store] -> overStore (C.pack store) 0 1
  ["--store", store, first, every] -> overStore (C.pack store) (read first) (read every)
  [scratch] -> do
    borders
    overlapping
    overFile (C.pack scratch)
    putStrLn "the search finds what the search at every offset finds"
  _ -> ioError (userError "usage: reference-scan SCRATCH | --store STORE [K N]")
