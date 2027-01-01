{-# LANGUAGE GHC2024 #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE StrictData #-}

module Goonix.Store.Archive
  ( exportPathTo
  , importPaths
  , importPathsFrom
  , rewriteNarPaths
  , signHash
  , verifySignature
  ) where

import Control.Exception (IOException, SomeException, bracket, bracket_, catch, mask, mask_, onException, throwIO, try)
import GHC.IO.Exception (IOException (ioe_description))
import Control.Monad (unless, void, when, (>=>))
import Data.ByteString (ByteString)
import qualified Data.ByteString as B
import qualified Data.ByteString.Char8 as C
import Data.Word (Word32, Word64)
import Data.IORef (IORef, modifyIORef', newIORef, readIORef, writeIORef)
import Goonix.Failure (logLine)
import Goonix.Store.Base32 (encodeBase16, encodeBase32)
import Goonix.Store.Hash
import Goonix.Store.Nar
import Goonix.Store.Ca (assertNotReserved)
import Goonix.Store.Path (makeFixedOutputPath, makeTextPathFromHash, storePathToName)
import Goonix.Store.ReadOnly
import Goonix.Store.Settings (Settings, deduplicateOnRegistration)
import Goonix.Store.Wire
import Goonix.Store.Writing
import Goonix.Store.Files (createPipeCloseOnExec, deleteTree, restoreNar, deduplicateTree, withPathLock,
  withWritableStore, openDirectory, newDirectoryAt, openParentDirectory, newFileAt, newSymlinkAt,
  writeDescriptor, makeExecutable)
import Goonix.Store.GuixProgram (guixProgram, canonPath)
import qualified Goonix.Config as Config
import System.Posix.ByteString (RawFilePath)
import System.Posix.IO.ByteString (closeFd, fdToHandle)
import System.Posix.Types (Fd)
import qualified System.Posix.Directory.ByteString as Directory
import qualified System.Posix.Files.ByteString as Files
import System.IO (Handle, IOMode (ReadMode), hClose, hPutStrLn, hFlush, withBinaryFile)
import System.Process (CreateProcess (..), StdStream (..), createProcess, proc, terminateProcess, waitForProcess)
import System.Posix.Env (getEnv)
import System.Posix.Files (getFileStatus, fileMode)
import Data.Bits ((.&.))

exportMagic :: Word32
exportMagic = 0x4558494e

-- | Stream an export archive to an emit callback, as C++ exportPath does with
-- HashAndWriteSink over a TunnelSink: the NAR is dumped once through a hash
-- sink (which also feeds the signed-hash sink), in bounded chunks, never
-- materialised whole.  Each chunk is wrapped in a STDERR_WRITE frame by the
-- caller's emit (the TunnelSink write), so the working set is a few chunks
-- regardless of output size.  The metadata (magic, path, references, deriver)
-- and the signature follow, hashed into the same signed-hash sink.  A daemon
-- that dumpNar's the whole output here pins ~output-size bytes (plus copies for
-- the prefix concatenation and the frame), and the committed high-water mark
-- can OOM-kill the daemon mid-export on a large output (the CI stage1 graft).
exportPathTo :: Store -> ByteString -> Bool -> (ByteString -> IO ()) -> IO ()
exportPathTo store path sign emit = do
  _ <- assertStorePath store path
  valid <- isValidPath store path
  unless valid (throwIO (storeError ("path `" ++ C.unpack path ++ "' is not valid")))
  narSink <- newHashSink SHA256
  signedSink <- newHashSink SHA256
  -- C++ TunnelSink buffers 64 KiB before each STDERR_WRITE frame; match that
  -- bound so a single large file does not become one output-size frame.
  buffer <- newIORef B.empty
  let flushBuffer = do
        bytes <- readIORef buffer
        unless (B.null bytes) $ do
          writeIORef buffer B.empty
          emit (encodeInt stderrWrite <> encodeString bytes)
      tunnel chunk = do
        updateHashSink narSink chunk
        updateHashSink signedSink chunk
        bytes <- readIORef buffer
        let combined = bytes <> chunk
            loop rest
              | B.length rest >= 65536 = do
                  let (frame, more) = B.splitAt 65536 rest
                  emit (encodeInt stderrWrite <> encodeString frame)
                  loop more
              | otherwise = writeIORef buffer rest
        loop combined
  dumpNarToHandle path tunnel
  flushBuffer
  narHash <- hashDigest <$> finishHashSink narSink
  storedHash <- queryPathHash store path
  unless (unknownNarHash storedHash || storedHash == narHash) $
    throwIO (StoreError ("hash of path `" <> path <> "' has changed from `"
      <> encodeBase16 storedHash <> "' to `" <> encodeBase16 narHash <> "'!") 1)
  info <- queryPathInfo store path
  let metadata = encodeInt exportMagic <> encodeString path <> encodeStrings (infoReferences info) <> encodeString (infoDeriver info)
  updateHashSink signedSink metadata
  emit (encodeInt stderrWrite <> encodeString metadata)
  signedHash <- hashDigest <$> finishHashSink signedSink
  signature <- if sign then signHash signedHash else pure B.empty
  let trailer = encodeInt (if sign then 1 else 0) <> if sign then encodeString signature else B.empty
  emit (encodeInt stderrWrite <> encodeString trailer)

importPaths :: Settings -> Store -> (ByteString -> IO ()) -> ByteString -> IO [ByteString]
importPaths settings store addRoot input = do
  (paths, rest) <- importPathsFrom settings store addRoot (byteStringSource input)
  unless (B.null rest) (throwIO (storeError "trailing archive bytes"))
  pure paths

truncatedArchive :: StoreError
truncatedArchive = storeError "truncated archive"

-- | Import the items that READMORE gives.  ADDROOT makes a path a temporary
-- root of the caller's before the store is looked at for it.
importPathsFrom :: Settings -> Store -> (ByteString -> IO ()) -> IO ByteString -> IO ([ByteString], ByteString)
importPathsFrom settings store addRoot readMore = do
  state <- newIORef B.empty
  let ensure count = do
        bytes <- readIORef state
        if B.length bytes >= count then pure bytes else
          let collect extra buffered = do
                if buffered >= count
                  then pure (B.concat (bytes : reverse extra))
                  else do
                    more <- readMore
                    when (B.null more) (throwIO truncatedArchive)
                    collect (more : extra) (buffered + B.length more)
          in collect [] (B.length bytes)
      consume count = do
        bytes <- ensure count
        let (wanted, rest) = B.splitAt count bytes
        writeIORef state rest
        pure wanted
      piece limit = do
        buffered <- readIORef state
        bytes <- if not (B.null buffered) then pure buffered else do
          more <- readMore
          when (B.null more) (throwIO truncatedArchive)
          pure more
        let (wanted, rest) = B.splitAt limit bytes
        writeIORef state rest
        pure wanted
      loop acc = do
        markerBytes <- consume 8
        n <- case decodeWord64 markerBytes of
          Left message -> throwIO (StoreError message 1)
          Right value -> pure value
        if n == 0 then pure (reverse acc) else if n /= 1
          then throwIO (storeError "input doesn't look like something created by `nix-store --export'")
          else do
            path <- importFromSource settings store addRoot (Stream consume piece)
            loop (path:acc)
  paths <- loop []
  rest <- readIORef state
  pure (paths, rest)

byteStringSource :: ByteString -> IO ByteString
byteStringSource input = do
  state <- newIORef input
  bytes <- readIORef state
  writeIORef state B.empty
  pure bytes

-- | Rewrite store paths inside a built output, in place, matching the C++
-- daemon's check-mode hash rewriting (build.cc rewritesFromTmp): serialise the
-- output to a NAR, replace each @from@ path with the same-length @to@ path in
-- the NAR bytes, and restore the result.  Used in check mode to turn the
-- redirected (temporary) output paths back into the original paths before the
-- determinism hash is computed, so a builder that embeds $out in its output
-- (e.g. the bootstrap Guile wrapper) compares equal to the original build.
-- Every replacement must preserve length, or the NAR framing would break.
rewriteNarPaths :: RawFilePath -> [(ByteString, ByteString)] -> IO ()
rewriteNarPaths path replacements = do
  mapM_ (\(from, to) -> when (B.length from /= B.length to)
    (throwIO (storeError "check-mode path rewrite must preserve length"))) replacements
  nar <- dumpNar path
  let rewritten = foldl (\bytes (from, to) -> rewriteBytes from to bytes) nar replacements
  if rewritten == nar then pure () else do
    tree <- either (throwIO . storeError) pure (decodeNar rewritten)
    deleteTree path
    restoreNar path tree
  where
    rewriteBytes from to bytes = B.intercalate to (splitOnBytes from bytes)
    splitOnBytes separator input = case B.breakSubstring separator input of
      (before, after) | B.null after -> [before]
                      | otherwise -> before : splitOnBytes separator (B.drop (B.length separator) after)

type Consume = Int -> IO ByteString
type ReadString = IO ByteString

-- | What reads an archive: exactly so many bytes, or some of at most so many,
-- as they come.
data Stream = Stream
  { exactly :: Consume
  , upTo :: Consume
  }

-- | An item of an export as it lies in its directory, with the hashes of the
-- bytes in which it came.
data Unpacked = Unpacked
  { unpackedAt :: RawFilePath
  , archiveDigest :: ByteString       -- of the archive
  , archiveLength :: Word64
  , plainDigest :: Maybe ByteString   -- of the contents, for a plain file
  , signedDigest :: ByteString        -- of the archive and what follows it
  }

-- | One item of an export, after the number which announces it (C++
-- importPath).  What it holds is written below a directory of its own while it
-- is read, and moved to its path when the signature, or the path itself, has
-- vouched for it.  Both hashes are of the bytes as they came.
importFromSource :: Settings -> Store -> (ByteString -> IO ()) -> Stream -> IO ByteString
importFromSource settings store addRoot input = do
  received <- newHashSink SHA256
  size <- newIORef (0 :: Word64)
  let seen bytes = updateHashSink received bytes >> pure bytes
      counted bytes = do
        modifyIORef' size (+ fromIntegral (B.length bytes))
        seen bytes
      archive = Stream (exactly input >=> counted) (upTo input >=> counted)
  withImportDirectory store addRoot $ \directory -> do
    plain <- restoreArchive archive directory "unpacked"
    digest <- hashDigest <$> (cloneHashSink received >>= finishHashSink)
    itemSize <- readIORef size
    let consume = exactly input >=> seen
        integer = readInteger consume
        string = readString consume integer
    magic <- integer
    path <- string
    references <- readStrings consume string
    deriver <- string
    signed <- hashDigest <$> finishHashSink received
    let plainInteger = readInteger (exactly input)
    hasSignature <- plainInteger
    signature <- if hasSignature == 1 then readString (exactly input) plainInteger else pure B.empty
    let item = Unpacked (directory <> "/unpacked") digest itemSize plain signed
    registerImported settings store addRoot item magic path references deriver signature
    pure path

-- | Run ACTION with a new directory in the store, which only the daemon can
-- enter and whose name nobody can know before, and remove it then with what it
-- still holds.  It is a temporary root of the caller's from before it is
-- there, so that a collection leaves it, and takes it once no daemon holds it.
withImportDirectory :: Store -> (ByteString -> IO ()) -> (RawFilePath -> IO a) -> IO a
withImportDirectory store addRoot action = do
  random <- withBinaryFile "/dev/urandom" ReadMode (`B.hGet` 20)
  let directory = storeDirectory store <> "/" <> encodeBase32 random <> "-import"
      -- What cannot be removed now a collection removes; it is not what
      -- became of the import.
      remove = deleteTree directory `catch` \(failure :: IOException) ->
        logLine (C.pack ("guix-daemon: " ++ show failure))
  addRoot directory
  withWritableStore (storeDirectory store) $
    -- Only what was made here is removed: a name which is taken is an error.
    bracket_ (Directory.createDirectory directory 0o700) remove (action directory)

-- | Make at NAME in DIRECTORY what the archive which STREAM gives holds, while
-- it is read: of a file no more than a piece is held.  It refuses what C++
-- parseDump refuses.  Every node is made in an open directory, where nothing
-- has its name, so that no link of the archive is followed; one directory is
-- open at a time, however deep the archive goes.  The digest of the contents
-- is given for a plain file.
restoreArchive :: Stream -> RawFilePath -> ByteString -> IO (Maybe ByteString)
restoreArchive stream directory top = do
  -- C++ parseDump: whatever is wrong with the first string, this is what it
  -- says.  The end of the input is not the string's fault.
  header <- string `catch` \(failure :: StoreError) ->
    if failure == truncatedArchive then throwIO failure else notAnArchive
  when (header /= "nix-archive-1") notAnArchive
  bracket (openDirectory directory >>= newIORef) (readIORef >=> closeFd) $ \here ->
    node here (256 :: Int) top True
  where
    notAnArchive :: IO a
    notAnArchive = throwIO (storeError "bad archive: input doesn't look like a normalized archive")
    string = readString (exactly stream) (readInteger (exactly stream))
    tagged tag = do
      value <- string
      when (value /= tag) (throwIO (storeError ("invalid NAR tag: " ++ C.unpack value)))
    node here depth name atTop = do
      when (depth <= 0) (throwIO (storeError "nar directory nesting limit reached"))
      tagged "("
      tagged "type"
      kind <- string
      case kind of
        "regular" -> regular here name atTop
        "symlink" -> do
          tagged "target"
          target <- string
          tagged ")"
          at <- readIORef here
          newSymlinkAt at name target
          pure Nothing
        "directory" -> do
          inDirectory here name (entries here depth Nothing)
          pure Nothing
        _ -> throwIO (storeError "unknown NAR node type")
    regular here name atTop = do
      executableTag <- string
      (executable, tag) <- if executableTag == "executable"
        then do
          marker <- string
          unless (B.null marker) (throwIO (storeError "non-empty executable marker"))
          (,) True <$> string
        else pure (False, executableTag)
      when (tag /= "contents") (throwIO (storeError "invalid NAR contents"))
      lengthBytes <- exactly stream 8
      size <- case decodeWord64 lengthBytes of
        Left message -> throwIO (StoreError message 1)
        Right value -> pure value
      -- The length and what fills it up to 8 bytes must be countable.
      when (size > fromIntegral (maxBound - 8 :: Int)) (throwIO (storeError "NAR contents are too large"))
      -- A plain file may be a text or a flat item, which is known by the hash
      -- of its contents.
      digest <- if atTop && not executable then Just <$> newHashSink SHA256 else pure Nothing
      at <- readIORef here
      bracket (newFileAt at name) closeFd $ \file -> do
        let contents left = unless (left == 0) $ do
              bytes <- upTo stream (fromIntegral (min left 65536))
              writeDescriptor file bytes
              mapM_ (`updateHashSink` bytes) digest
              contents (left - fromIntegral (B.length bytes))
        contents size
        when executable (makeExecutable file)
      -- C++ parseContents ends with readPadding.
      padding <- exactly stream (paddingLength (fromIntegral size))
      when (B.any (/= 0) padding) (throwIO (storeError "non-zero padding"))
      tagged ")"
      mapM (fmap hashDigest . finishHashSink) digest
    entries here depth previous = do
      tag <- string
      unless (tag == ")") $ do
        tagged "("
        tagged "name"
        name <- string
        tagged "node"
        when (tag /= "entry" || B.null name || name == "." || name == ".." || B.any (\b -> b == 0 || b == 47) name)
          (throwIO (storeError "NAR contains invalid file name"))
        when (maybe False (name <=) previous) (throwIO (storeError "NAR directory is not sorted"))
        _ <- node here (depth - 1) name False
        tagged ")"
        entries here depth (Just name)

-- | Run ACTION in the new directory NAME of the open directory HERE, and come
-- back: HERE holds the one directory which is open.
inDirectory :: IORef Fd -> ByteString -> IO () -> IO ()
inDirectory here name action = do
  above <- readIORef here >>= Files.getFdStatus
  mask_ (readIORef here >>= (`newDirectoryAt` name) >>= change)
  action
  mask_ (readIORef here >>= openParentDirectory >>= change)
  back <- readIORef here >>= Files.getFdStatus
  unless (Files.deviceID back == Files.deviceID above && Files.fileID back == Files.fileID above) $
    throwIO (storeError "a directory which is being imported was moved")
  where
    change new = do
      old <- readIORef here
      writeIORef here new
      closeFd old

readInteger :: Consume -> IO Word32
readInteger consume = do
  bytes <- consume 8
  either (\message -> throwIO (StoreError message 1)) pure (decodeInt bytes)

readWord64 :: ByteString -> IO Word64
readWord64 = either (\message -> throwIO (StoreError message 1)) pure . decodeWord64

readString :: Consume -> IO Word32 -> IO ByteString
readString consume integer = do
  size <- fromIntegral <$> integer
  when (size > 64 * 1024 * 1024) (throwIO (storeError "archive string is too large"))
  raw <- consume (size + paddingLength size)
  when (B.any (/= 0) (B.drop size raw)) (throwIO (storeError "non-zero archive string padding"))
  pure (B.take size raw)

readStrings :: Consume -> ReadString -> IO [ByteString]
readStrings consume string = do
  countBytes <- consume 8
  count <- readWord64 countBytes
  when (count > 64 * 1024 * 1024) (throwIO (storeError "archive string list is too large"))
  mapM (const string) [1 .. count :: Word64]


registerImported :: Settings -> Store -> (ByteString -> IO ()) -> Unpacked -> Word32 -> ByteString -> [ByteString] -> ByteString -> ByteString -> IO ()
registerImported settings store addRoot item magic path references deriver signature = do
  -- C++ importPath: readStorePathStrict, readStorePathsStrict, and the same
  -- for a deriver.
  _ <- assertStorePathStrict store path
  either (throwIO . storeError) pure (assertNotReserved (storeDirectory store) path)
  mapM_ (assertStorePathStrict store) references
  unless (B.null deriver) $ void (assertStorePathStrict store deriver)
  when (magic /= exportMagic) (throwIO (storeError "normalized archive cannot be imported; wrong format"))
  authentication <- try $ do
    when (B.null signature) (throwIO (storeError ("imported archive of `" ++ C.unpack path ++ "' lacks a signature")))
    verified <- verifySignature signature
    when (verified /= encodeBase16 (signedDigest item)) (throwIO (storeError "signed hash doesn't match actual contents of imported archive; archive could be corrupt, or someone is trying to import a Trojan horse"))
  case authentication of
    Right () -> pure ()
    Left exception -> do
      unless (B.null deriver && contentAddressed store path item references) $
        throwIO (exception :: SomeException)
  -- As C++ importPath: the path is a temporary root from before it is looked
  -- at, so that a collection leaves it while it is made and registered; then
  -- under the path lock, which whoever is building or substituting the path
  -- holds, and only if it is still not valid then.
  addRoot path
  valid <- isValidPath store path
  unless valid $ withPathLock path $ do
    validNow <- isValidPath store path
    unless validNow $ do
      deleteTree path
      Files.rename (unpackedAt item) path
      _ <- canonicaliseAndHash store path
      narHash <- hashNar path
      when (deduplicateOnRegistration settings) $
        deduplicateTree (storeDirectory store) path
      -- Check the signed deriver as given, but only record it when the
      -- receiving store has it too.
      haveDeriver <- if B.null deriver then pure False else isValidPath store deriver
      registerPath store path narHash (archiveLength item) references
        (if haveDeriver then deriver else B.empty)

-- | C++ importPath, for an archive without a signature: the path follows from
-- what the item holds.  A text or flat item is a file without execute
-- permission there (isPlainFile).
contentAddressed :: Store -> ByteString -> Unpacked -> [ByteString] -> Bool
contentAddressed store path item references =
  let directory = storeDirectory store
      name = storePathToName directory path
      recursive = null references && Right path == makeFixedOutputPath directory True SHA256 (archiveDigest item) name
      flat = case plainDigest item of
        Just digest ->
          Right path == makeTextPathFromHash directory name digest references
            || (null references && Right path == makeFixedOutputPath directory False SHA256 digest name)
        Nothing -> False
  in recursive || flat

signHash :: ByteString -> IO ByteString
signHash hash = do
  configured <- getEnv "GUIX_CONFIGURATION_DIRECTORY"
  let directory = canonPath (maybe (C.pack Config.configurationDirectory) C.pack configured)
      key = C.unpack directory ++ "/signing-key.sec"
      hexHash = encodeBase16 hash
  -- C++ checkSecrecy, in its words.
  status <- getFileStatus key `catch` \(exception :: IOException) ->
    throwIO (storeError ("getting status of `" ++ key ++ "': " ++ ioe_description exception))
  when (fileMode status .&. 0o077 /= 0) $
    throwIO (storeError ("file `" ++ key ++ "' should be secret (inaccessible to everybody else)!"))
  authenticate ("sign " ++ show (length key) ++ ":" ++ key ++ " " ++ show (B.length hexHash) ++ ":" ++ C.unpack hexHash)
verifySignature :: ByteString -> IO ByteString
verifySignature signature = authenticate ("verify " ++ show (B.length signature) ++ ":" ++ C.unpack signature)

-- | One request to `guix authenticate'.  The helper serves requests until its
-- input ends and exits only then, so it is dismissed here, as soon as its reply
-- has been read: both pipes are closed and it is terminated before it is waited
-- for.  Waiting with its input still open left the end of input to the
-- handle's finalizer, that is to the next garbage collection: soon in a daemon
-- that has gone idle, and not for a long time while a build keeps another
-- thread polling, so that a record could be neither verified nor signed during
-- a build.  The signal makes the wait independent of the helper's noticing the
-- end of its input.  The pipes are made here, close-on-exec from their birth,
-- and the helper gets no descriptor but them and the standard error.
authenticate :: String -> IO ByteString
authenticate command = do
  program <- C.unpack <$> guixProgram
  mask $ \restore -> do
    (helperInput, input) <- handlePipe
    (output, helperOutput) <- handlePipe
    let close = mapM_ (\handle -> hClose handle `catch` \(_ :: SomeException) -> pure ())
    (_, _, _, process) <- createProcess (proc program ["authenticate"])
      { std_in = UseHandle helperInput, std_out = UseHandle helperOutput, close_fds = True }
      `onException` close [helperInput, input, output, helperOutput]
    close [helperInput, helperOutput]
    let dismiss = do
          close [input, output]
          terminateProcess process
          void (waitForProcess process)
    payload <- restore (exchange input output) `onException` dismiss
    dismiss
    pure payload
  where
    handlePipe = do
      (readEnd, writeEnd) <- createPipeCloseOnExec
      (,) <$> fdToHandle readEnd <*> fdToHandle writeEnd
    exchange inHandle outHandle = do
      hPutStrLn inHandle command
      hFlush inHandle
      reply <- readReplyHeader outHandle
      let (code, rest) = B.break (== 32) reply
          lenText = B.takeWhile (/= 58) (B.drop 1 rest)
          len = read (C.unpack lenText) :: Int
      payload <- B.hGet outHandle len
      when (code /= "0") (throwIO (storeError (C.unpack payload)))
      pure payload

readReplyHeader :: Handle -> IO ByteString
readReplyHeader handle = go B.empty
  where
    go acc = do
      byte <- B.hGet handle 1
      when (B.null byte) (throwIO (storeError "empty authentication reply"))
      let bytes = acc <> byte
      if byte == ":" then pure bytes else go bytes
