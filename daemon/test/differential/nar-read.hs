-- The archive of a tree has the bytes of its files, for sizes on both sides of
-- what one read takes; and reading many small files costs by their size, not by
-- the largest read.
--
--   nar-read SCRATCH
module Main (main) where

import Control.Monad (forM_, unless)
import qualified Data.ByteString as B
import qualified Data.ByteString.Char8 as C
import Data.List (sortOn)
import GHC.Conc (getAllocationCounter)
import Goonix.Store.Nar (Nar (..), dumpNar, dumpNarToHandle, encodeNar)
import System.Environment (getArgs)
import System.Posix.ByteString (RawFilePath)
import System.Posix.Directory.ByteString (createDirectory)

mebibyte :: Int
mebibyte = 1048576

-- A tree of one directory: the files with their names and contents.
tree :: RawFilePath -> [(B.ByteString, B.ByteString)] -> IO Nar
tree path files = do
  createDirectory path 0o700
  forM_ files $ \(name, contents) -> B.writeFile (C.unpack (path <> "/" <> name)) contents
  pure (Directory (sortOn fst [(name, Regular False contents) | (name, contents) <- files]))

pattern' :: Int -> B.ByteString
pattern' size = B.take size (B.concat (replicate (size `div` 251 + 1) (B.pack [0 .. 250])))

name' :: Int -> B.ByteString
name' = C.pack . ('f' :) . show

main :: IO ()
main = getArgs >>= \arguments -> case arguments of
  [scratch] -> do
    let sizes = [0, 1, 4095, 4096, 65535, 65536, 65537, mebibyte - 1, mebibyte,
                 mebibyte + 1, 3 * mebibyte + 5]
    let large = C.pack scratch <> "/sizes"
    expected <- tree large [(name' size, pattern' size) | size <- sizes]
    archive <- dumpNar large
    unless (archive == encodeNar expected) $
      ioError (userError "the archive is not that of the files")
    let small = C.pack scratch <> "/small"
        count = 200
    _ <- tree small [(name' number, pattern' 100) | number <- [1 .. count]]
    before <- getAllocationCounter
    dumpNarToHandle small (\_ -> pure ())
    after <- getAllocationCounter
    let allocated = before - after
        bound = fromIntegral (count * 256 * 1024)
    putStrLn (show count ++ " files of 100 bytes: " ++ show allocated
      ++ " bytes allocated, at most " ++ show bound)
    unless (allocated <= bound) $
      ioError (userError "small files are read into large buffers")
  _ -> ioError (userError "usage: nar-read SCRATCH")
