-- The search for references passes over what cannot be in a hash part.  The
-- search which looked at every offset is kept here, and both find the same:
-- with a hash part put at every offset around the borders of chunks, and over
-- data of few bytes, where parts overlap and lie anywhere.
--
--   reference-scan SCRATCH       the checks
--   reference-scan --store STORE LIST K N SECONDS
--                                both searches over the paths of LIST, with
--                                every item of STORE looked for in each, and
--                                beside what is registered for it.  Every Nth
--                                line from the Kth, for N processes beside each
--                                other; none is begun after SECONDS (0: all).
--                                LIST is - for every item of STORE, or has
--                                lines LABEL <tab> PATH <tab> REFERENCES, the
--                                references separated by spaces, or ? if
--                                they are not known.
--   reference-scan --rate STORE LIST RUNS
--                                the archive, hash and search of the paths of
--                                LIST, timed with either search in turn
module Main (main) where

import Control.Exception (SomeException, try)
import Control.Monad (foldM, forM_, unless, when)
import Data.Bits (shiftR)
import Data.ByteString (ByteString)
import qualified Data.ByteString as B
import qualified Data.ByteString.Char8 as C
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.List (sort)
import qualified Data.Map.Strict as Map
import qualified Data.Set as Set
import Data.Word (Word64)
import GHC.Clock (getMonotonicTime)
import Goonix.Store.Base32 (base32Alphabet)
import Goonix.Store.Nar (dumpNarToHandle, hashNar, hashNarWith)
import Goonix.Store.References
import System.Environment (getArgs)
import System.Exit (exitFailure)
import System.IO (BufferMode (LineBuffering), hSetBuffering, stdout)
import Text.Printf (printf)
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

data Listed = Listed
  { label :: ByteString
  , listed :: RawFilePath
  , registered :: Maybe (Set.Set RawFilePath)
  }

-- What one label's paths came to.
data Sum' = Sum'
  { paths' :: Int, bytes' :: Int, hits' :: Int, differ' :: Int, unread' :: Int
  , unfound' :: Int, unregistered' :: Int }

instance Semigroup Sum' where
  Sum' a b c d e f g <> Sum' h i j k l m n =
    Sum' (a + h) (b + i) (c + j) (d + k) (e + l) (f + m) (g + n)

listing :: RawFilePath -> [RawFilePath] -> RawFilePath -> IO [Listed]
listing _ all' "-" = pure [Listed "all" path Nothing | path <- all']
listing _ _ file = do
  text <- B.readFile (C.unpack file)
  pure
    [ Listed name path (if references == "?" then Nothing else Just (Set.fromList (C.words references)))
    | line <- C.lines text, [name, path, references] <- [C.split '\t' line] ]

storeTable :: RawFilePath -> IO ([RawFilePath], Table)
storeTable store = do
  names <- entries store
  let paths = [store <> "/" <> name | name <- names]
  pure (paths, tableOf paths)

-- One reading of the path, its archive given to both searches.
compareOne :: Table -> Listed -> IO Sum'
compareOne table item = do
  new <- newIORef (B.empty, Set.empty)
  old <- newIORef (B.empty, Set.empty)
  size <- newIORef (0 :: Int)
  outcome <- try $ dumpNarToHandle (listed item) $ \chunk -> do
    modifyIORef' new (scanChunks [chunk] table)
    modifyIORef' old (slowChunks [chunk] table)
    modifyIORef' size (+ B.length chunk)
  case outcome of
    Left failure -> do
      C.putStrLn ("NOT COMPARED " <> listed item <> ": "
        <> C.pack (show (failure :: SomeException)))
      pure (Sum' 1 0 0 0 1 0 0)
    Right () -> do
      found' <- snd <$> readIORef new
      expected <- snd <$> readIORef old
      read' <- readIORef size
      when (found' /= expected) $ do
        C.putStrLn ("DIFFERS " <> listed item)
        forM_ (Set.toList (Set.difference expected found')) $ C.putStrLn . ("  not found " <>)
        forM_ (Set.toList (Set.difference found' expected)) $ C.putStrLn . ("  only found now " <>)
      (unfound, unregistered) <- case registered item of
        Just known | known /= expected && known /= found' -> do
          let unfound = Set.size (Set.difference known found')
              unregistered = Set.size (Set.difference found' known)
          C.putStrLn ("REGISTERED " <> label item <> " " <> listed item <> C.pack
            (": " ++ show (Set.size known) ++ " registered, " ++ show (Set.size found')
              ++ " found, " ++ show unfound ++ " registered and not found, "
              ++ show unregistered ++ " found and not registered"))
          pure (fromEnum (unfound > 0), fromEnum (unregistered > 0))
        _ -> pure (0, 0)
      pure (Sum' 1 read' (Set.size found') (fromEnum (found' /= expected)) 0 unfound unregistered)

overStore :: RawFilePath -> RawFilePath -> Int -> Int -> Double -> IO ()
overStore store file first every seconds = do
  (all', table) <- storeTable store
  items <- listing store all' file
  begun <- getMonotonicTime
  let mine = [item | (i, item) <- zip [0 :: Int ..] items, i `mod` every == first]
      step (sums, left) item = do
        now <- getMonotonicTime
        if seconds > 0 && now - begun > seconds
          then pure (sums, left + 1)
          else do
            sum' <- compareOne table item
            let sums' = Map.insertWith (<>) (label item) sum' sums
            pure (sums', left)
  (sums, left) <- foldM step (Map.empty, 0 :: Int) mine
  forM_ (Map.toList sums) $ \(name, Sum' paths bytes hits differ unread unfound unregistered) ->
    printf "SUM %s paths=%d bytes=%d hits=%d differ=%d not_compared=%d registered_not_found=%d found_not_registered=%d\n"
      (C.unpack name) paths bytes hits differ unread unfound unregistered
  printf "END %d of %d paths not begun, %d hash parts looked for\n" left (length mine) (Map.size table)
  unless (all (\t -> differ' t == 0 && unread' t == 0) (Map.elems sums) && left == 0) exitFailure

overRate :: RawFilePath -> RawFilePath -> Int -> IO ()
overRate store file runs = do
  (all', table) <- storeTable store
  items <- listing store all' file
  sizes <- newIORef (0 :: Int)
  forM_ items $ \item -> dumpNarToHandle (listed item) $ \chunk -> modifyIORef' sizes (+ B.length chunk)
  total <- readIORef sizes
  let timed :: String -> (RawFilePath -> IO Int) -> IO ()
      timed name act = do
        begun <- getMonotonicTime
        hits <- foldM (\n item -> (+ n) <$> act (listed item)) (0 :: Int) items
        ended <- getMonotonicTime
        printf "%s: %.1f MB/s, %.2f s, %d hits\n" name
          (fromIntegral total / 1e6 / (ended - begun) :: Double) (ended - begun) hits
      search :: ([ByteString] -> Table -> State -> State) -> RawFilePath -> IO Int
      search scan path = Set.size . fst <$> hashNarWith path (\chunk -> scan [chunk] table)
  printf "%d paths, %d bytes of archives\n" (length items) total
  forM_ [1 .. runs] $ \_ -> do
    timed "old search" (search slowChunks)
    timed "new search" (search scanChunks)
    timed "hash alone" (\path -> hashNar path >>= \hash -> hash `seq` pure 0)

main :: IO ()
main = hSetBuffering stdout LineBuffering >> getArgs >>= \arguments -> case arguments of
  ["--store", store, file, first, every, seconds] ->
    overStore (C.pack store) (C.pack file) (read first) (read every) (read seconds)
  ["--rate", store, file, runs] -> overRate (C.pack store) (C.pack file) (read runs)
  [scratch] -> do
    borders
    overlapping
    overFile (C.pack scratch)
    putStrLn "the search finds what the search at every offset finds"
  _ -> ioError (userError "usage: reference-scan SCRATCH | --store STORE LIST K N SECONDS | --rate STORE LIST RUNS")
