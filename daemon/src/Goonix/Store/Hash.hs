{-# LANGUAGE GHC2024 #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE StrictData #-}

module Goonix.Store.Hash
  ( HashAlgorithm (..)
  , Hash (..)
  , algorithmName
  , algorithmFromName
  , algorithmId
  , digestLength
  , hashBytes
  , hashBytesIO
  , hashFile
  , sha256
  , sha1
  , compressHash
  , HashSink
  , newHashSink
  , cloneHashSink
  , updateHashSink
  , finishHashSink
  ) where

import Control.Concurrent (yield)
import Control.Exception (throwIO)
import Control.Monad (when)
import Data.Bits (xor)
import Data.ByteString (ByteString)
import qualified Data.ByteString as B
import qualified Data.ByteString.Internal as BI
import qualified Data.ByteString.Unsafe as BU
import System.Posix.ByteString (RawFilePath)
import Data.Word (Word8)
import Foreign.C.String (CString, withCString)
import Foreign.C.Types (CInt (..), CSize (..), CUInt (..))
import Foreign.ForeignPtr (ForeignPtr, newForeignPtr, withForeignPtr)
import Foreign.Marshal.Alloc (alloca)
import Foreign.Ptr (FunPtr, Ptr, castPtr, nullPtr)
import Goonix.Store.Open (withFileForReading)
import Foreign.Storable (peek)
import System.IO.Unsafe (unsafePerformIO)

-- The numeric identifiers and names are libgcrypt's, as in libutil/hash.hh.
data HashAlgorithm = MD5 | SHA1 | SHA256 | SHA512 | SHA3_256 | SHA3_512 | BLAKE2S_256
  deriving (Eq, Ord, Show, Enum, Bounded)

data Hash = Hash { hashAlgorithm :: !HashAlgorithm, hashDigest :: !ByteString }
  deriving (Eq, Ord, Show)

algorithmName :: HashAlgorithm -> ByteString
algorithmName = \case
  MD5 -> "md5"; SHA1 -> "sha1"; SHA256 -> "sha256"; SHA512 -> "sha512"
  SHA3_256 -> "sha3-256"; SHA3_512 -> "sha3-512"; BLAKE2S_256 -> "blake2s-256"

algorithmFromName :: ByteString -> Either String HashAlgorithm
algorithmFromName name = case filter ((== name) . algorithmName) [minBound .. maxBound] of
  [algorithm] -> Right algorithm
  _ -> Left ("unknown hash algorithm: " ++ show name)

algorithmId :: HashAlgorithm -> CInt
algorithmId = \case
  MD5 -> 1; SHA1 -> 2; SHA256 -> 8; SHA512 -> 10
  SHA3_256 -> 313; SHA3_512 -> 315; BLAKE2S_256 -> 322

digestLength :: HashAlgorithm -> Int
digestLength = \case
  MD5 -> 16; SHA1 -> 20; SHA256 -> 32; SHA512 -> 64
  SHA3_256 -> 32; SHA3_512 -> 64; BLAKE2S_256 -> 32

foreign import ccall unsafe "gcry_check_version" c_check_version :: CString -> IO CString
foreign import ccall unsafe "gcry_md_get_algo_dlen" c_digest_length :: CInt -> IO CUInt
foreign import ccall unsafe "gcry_md_hash_buffer" c_hash_buffer :: CInt -> Ptr Word8 -> Ptr Word8 -> CSize -> IO ()
foreign import ccall unsafe "gcry_md_open" c_md_open :: Ptr (Ptr ()) -> CInt -> CUInt -> IO CInt
foreign import ccall unsafe "gcry_md_copy" c_md_copy :: Ptr (Ptr ()) -> Ptr () -> IO CInt
foreign import ccall unsafe "gcry_md_write" c_md_write :: Ptr () -> Ptr Word8 -> CSize -> IO ()
foreign import ccall unsafe "gcry_md_read" c_md_read :: Ptr () -> CInt -> IO (Ptr Word8)
foreign import ccall unsafe "&gcry_md_close" c_md_close :: FunPtr (Ptr () -> IO ())

sha256, sha1 :: ByteString -> ByteString
sha256 = hashBytes SHA256
sha1 = hashBytes SHA1

hashBytes :: HashAlgorithm -> ByteString -> ByteString
hashBytes algorithm input = unsafePerformIO (hashBytesIO algorithm input)
{-# NOINLINE hashBytes #-}

hashBytesIO :: HashAlgorithm -> ByteString -> IO ByteString
hashBytesIO algorithm input
  | B.length input > hashSlice = do
      sink <- newHashSink algorithm
      updateHashSink sink input
      hashDigest <$> finishHashSink sink
  | otherwise = do
      initialize
      len <- checkedDigestLength algorithm
      BI.create len $ \out -> withBytes input $ \(ptr, size) ->
        c_hash_buffer (algorithmId algorithm) out (castPtr ptr) (fromIntegral size)

-- | The most which libgcrypt is handed in one call.  It is called unsafe:
-- until a call returns, it keeps its capability and holds up every collection,
-- and with a collection every other thread.
hashSlice :: Int
hashSlice = 128 * 1024

hashFile :: HashAlgorithm -> RawFilePath -> IO Hash
hashFile algorithm path = withFileForReading path $ \handle -> do
  sink <- newHashSink algorithm
  let loop = do
        bytes <- B.hGetSome handle 1048576
        if B.null bytes then finishHashSink sink else updateHashSink sink bytes >> loop
  loop

compressHash :: Int -> ByteString -> ByteString
compressHash size input = B.pack [foldl xor 0 [B.index input i | i <- [j, j + size .. B.length input - 1]] | j <- [0 .. size - 1]]

initialize :: IO ()
initialize = gcryInit `seq` pure ()
{-# NOINLINE initialize #-}

-- libgcrypt initialisation runs ONCE, before any hashing thread starts, not on
-- every hash from many threads (gcry_check_version is not meant to be called
-- repeatedly concurrently).  A pure CAF memoises the single initialisation;
-- initialize forces it (seq) on first use, and GHC evaluates it at most once.
gcryInit :: ()
gcryInit = unsafePerformIO $ do
  version <- withCString "1.6.0" c_check_version
  when (version == nullPtr) (throwIO (userError "libgcrypt initialization failed"))
{-# NOINLINE gcryInit #-}

checkedDigestLength :: HashAlgorithm -> IO Int
checkedDigestLength algorithm = do
  actual <- fromIntegral <$> c_digest_length (algorithmId algorithm)
  if actual == digestLength algorithm then pure actual else throwIO (userError "unexpected libgcrypt digest length")

data HashSink = HashSink !HashAlgorithm !(ForeignPtr ())

newHashSink :: HashAlgorithm -> IO HashSink
newHashSink algorithm = do
  initialize
  -- alloca frees the 8-byte handle pointer on every exit (the old
  -- mallocBytes/bracketOnError freed it only on error, leaking it on success).
  alloca $ \handle -> do
    result <- c_md_open handle (algorithmId algorithm) 0
    if result /= 0 then throwIO (userError ("gcry_md_open failed: " ++ show result)) else do
      pointer <- peek handle
      if pointer == nullPtr then throwIO (userError "gcry_md_open returned null") else
        HashSink algorithm <$> newForeignPtr c_md_close pointer

-- | Another sink which has been given what this one has.
cloneHashSink :: HashSink -> IO HashSink
cloneHashSink (HashSink algorithm handle) = withForeignPtr handle $ \source ->
  alloca $ \copy -> do
    result <- c_md_copy copy source
    if result /= 0 then throwIO (userError ("gcry_md_copy failed: " ++ show result)) else do
      pointer <- peek copy
      HashSink algorithm <$> newForeignPtr c_md_close pointer

updateHashSink :: HashSink -> ByteString -> IO ()
updateHashSink sink@(HashSink _ handle) bytes
  | B.length bytes <= hashSlice = write bytes
  | otherwise = do
      let (now, later) = B.splitAt hashSlice bytes
      write now
      -- Neither the call nor the split need allocate, so that without this
      -- nothing else would get the capability before the end.
      yield
      updateHashSink sink later
  where
    write slice = withForeignPtr handle $ \ptr ->
      withBytes slice $ \(input, len) -> c_md_write ptr (castPtr input) (fromIntegral len)

-- | BYTES where they are, for a C function which reads as many as it is told
-- and keeps no pointer to them.  An empty string may have no address, so it
-- gets one.
withBytes :: ByteString -> ((CString, Int) -> IO a) -> IO a
withBytes bytes
  | B.null bytes = B.useAsCStringLen bytes
  | otherwise = BU.unsafeUseAsCStringLen bytes

finishHashSink :: HashSink -> IO Hash
finishHashSink (HashSink algorithm handle) = withForeignPtr handle $ \ptr -> do
  digest <- c_md_read ptr 0
  len <- checkedDigestLength algorithm
  bytes <- B.packCStringLen (castPtr digest, len)
  pure (Hash algorithm bytes)
