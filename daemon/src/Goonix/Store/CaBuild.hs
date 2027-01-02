{-# LANGUAGE GHC2024 #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE StrictData #-}
-- | goonix CA resolution and finalisation (HS-11, CA-1/CA-2).  Ported from the
-- verified C++ nix/libstore/ca.cc and build-ca.cc: resolveDerivation (input
-- choices replace placeholders), checkResolvedDerivation, the reserved-tree
-- checks, the bounded-chunk token rewrite with opaque-fragment refusal, the
-- inverse-tree verification, and finaliseContentOutput.
module Goonix.Store.CaBuild
  ( resolveDerivation
  , checkResolvedDerivation
  , checkGoonixDerivationOutputs
  , checkInputAddressedPolicy
  , contentOutputOrder
  , finaliseContentOutput
  , Finalised (..)
  , replaceWhole
  , rewriteTree
  , checkReservedTree
  , inverseTree
  , sameContent
  , removeGoonixEnvironment
  , materialiseGoonixFiles
  , isStorePathStrict
  ) where

import Control.Exception (catch, throwIO, onException, SomeException)
import Control.Monad (forM, forM_, unless, when, foldM)
import Data.Bits ((.&.), (.|.))
import Data.ByteString (ByteString)
import qualified Data.ByteString as B
import qualified Data.ByteString.Char8 as C
import qualified Data.ByteString.Unsafe as BU
import qualified Data.ByteString as B (hGetSome, hPut)
import Data.List (sortBy)
import qualified Data.Map.Strict as Map
import qualified Data.Set as Set
import Data.Word (Word64, Word8)
import Goonix.Store.Base32 (base32Alphabet)
import Goonix.Failure (reject)
import Goonix.Store.Ca
import Goonix.Store.Derivation
import Goonix.Store.Files (directoryEntries, deleteTree, mkdirParents, besidePath, putInPlace)
import Goonix.Store.Hash
import Goonix.Store.Nar (hashNar, narSize)
import Goonix.Store.Path (makeFixedOutputPath, storePathToName, validateStoreName)
import Goonix.Store.ReadOnly (Store, isValidPath)
import qualified Goonix.Store.Plain as Plain
import Goonix.Store.References (scanReferences)
import System.Posix.ByteString (RawFilePath)
import System.Posix.Types (FileMode)
import qualified System.Posix.Files.ByteString as Files
import Foreign.C.String (CString)
import Foreign.C.Types (CInt (..), CSize (..))
import Foreign.Ptr (Ptr, castPtr, nullPtr, minusPtr)
import System.IO.Unsafe (unsafePerformIO)
import System.IO (hFlush)
import Goonix.Store.Open (pathExists, withFileForReading, withNewFile)

-- | A failure which judges no output: C++ raises a plain Error there.  Where
-- it raises BuildError, this module uses 'reject'.
caError :: String -> IO a
caError message = throwIO (userError message)

-- | The prefix before the first occurrence and the rest starting at it; the
-- whole input and "" when the needle is absent.  glibc memmem through an unsafe
-- FFI call: it takes explicit lengths, so the buffers are passed as they are
-- with unsafeUseAsCStringLen (no copy, the ByteString stays alive across the
-- call).  The returned pointer minus the haystack pointer is the split offset.
-- replaceWhole runs one search per 8-byte fragment and per encoding, for every
-- regular file of every CA output, so the per-search cost dominates.
breakOn :: ByteString -> ByteString -> (ByteString, ByteString)
breakOn needle haystack
  | B.null needle = (B.empty, haystack)
  | B.length needle > B.length haystack = (haystack, B.empty)
  | otherwise = unsafePerformIO $
      BU.unsafeUseAsCStringLen haystack $ \(hp, hl) ->
        BU.unsafeUseAsCStringLen needle $ \(np, nl) -> do
          p <- c_memmem (castPtr hp) (fromIntegral hl) (castPtr np) (fromIntegral nl)
          pure $ if p == nullPtr
            then (haystack, B.empty)
            else let at = p `minusPtr` hp in (B.take at haystack, B.drop at haystack)
{-# NOINLINE breakOn #-}

foreign import ccall unsafe "memmem"
  c_memmem :: Ptr Word8 -> CSize -> Ptr Word8 -> CSize -> IO (Ptr Word8)

foreign import ccall unsafe "goonix_restore_mtime" c_restore_mtime :: CString -> CInt -> IO CInt

restoreMtime :: RawFilePath -> Bool -> IO ()
restoreMtime path nofollow =
  B.useAsCString path $ \pointer -> do
    result <- c_restore_mtime pointer (if nofollow then 1 else 0)
    when (result /= 0) (caError ("restoring timestamp of `" ++ C.unpack path ++ "'"))

baseName :: ByteString -> ByteString
baseName = snd . C.breakEnd (== '/')

hashPart :: ByteString -> ByteString
hashPart = B.take 32 . baseName

-- | Replace every occurrence of `from' with `to' (equal lengths).  Unless
-- opaque fragments are allowed, refuse any 8-byte fragment of `from' that
-- survives, and any UTF-16LE/UTF-32LE encoding of it (C++ replaceWhole).
replaceWhole :: ByteString -> ByteString -> ByteString -> ByteString -> Bool -> Either String ByteString
replaceWhole input from to file rejectOpaque =
  replaceWholeAt input from to file rejectOpaque (B.length input) 0

-- | As replaceWhole, but the opaque checks cover every occurrence that STARTS
-- before @limit@, matched against the WHOLE input (which for the streaming
-- rewrite carries the lookahead).  An occurrence straddling the emit point is
-- therefore seen whole instead of being split across two rounds; one that
-- starts at or after the point belongs to the next round.  A limit of the input
-- length checks everything, which is the whole-file behaviour.
--
-- @offset@ is the FILE position of input[0], so a rejection names the file's
-- byte rather than the buffer's (C++ checkOpaque's `offset' + `consumed').
replaceWholeAt :: ByteString -> ByteString -> ByteString -> ByteString -> Bool -> Int -> Int -> Either String ByteString
replaceWholeAt input from to file rejectOpaque limit offset
  | B.length from /= B.length to = Left "internal CA token length mismatch"
  | otherwise =
      let replaced = substitute input
      in if not rejectOpaque then Right replaced else case opaqueCheck replaced of
        Just err -> Left err
        Nothing -> Right replaced
  where
    substitute value = go value 0
      where
        go current at = case breakOn from (B.drop at current) of
          (before, rest) | B.null rest -> B.take at current <> before
                         | otherwise ->
            let at' = at + B.length before
            in go (B.take at' current <> to <> B.drop (at' + B.length from) current)
                  (at' + B.length to)
    opaqueCheck value = firstJust (fragmentChecks ++ utfChecks)
      where
        firstJust [] = Nothing
        firstJust (x:xs) = case x of
          Just err -> Just err
          Nothing -> firstJust xs
        -- The first occurrence STARTING before limit.  Searching only the first
        -- limit + needle length - 1 bytes keeps that property: an occurrence
        -- starting at limit or later cannot fit, while one straddling limit is
        -- still seen whole.  Scanning the whole buffer instead would reject a
        -- plain prefix of FROM in the lookahead that becomes a whole match in
        -- the next read.  The window is unchanged; only the search is faster.
        occurrence needle =
          let window = B.take (limit + B.length needle - 1) value
              (before, rest) = breakOn needle window
          in if B.null rest then Nothing else Just (B.length before)
        fragmentChecks =
          [ case occurrence fragment of
              Just at ->
                Just ("opaque self-reference fragment `" ++ C.unpack fragment ++ "' in `"
                  ++ C.unpack file ++ "' at byte " ++ show (offset + at))
              _ -> Nothing
          | i <- [0 .. B.length from - 8], let fragment = B.take 8 (B.drop i from) ]
        utfChecks =
          [ case occurrence encoded of
              Just at ->
                Just ("UTF-" ++ show (width * 8) ++ " self-reference in `" ++ C.unpack file
                  ++ "' at byte " ++ show (offset + at))
              _ -> Nothing
          | width <- [2, 4 :: Int]
          , let encoded = B.concatMap (\c -> c `B.cons` B.replicate (width - 1) 0) from ]

-- | Scan a byte string for an unresolved placeholder: 32 reserved-alphabet
-- characters starting with 'e' followed by '-' (C++ checkReserved).  The shared
-- reservedHashPart predicate exempts upstream's nuke-refs marker.
checkReserved :: ByteString -> ByteString -> Either String ()
checkReserved path bytes = go 0
  where
    go offset
      | offset + 33 > B.length bytes = Right ()
      | B.index bytes offset /= 101 = go (offset + 1)
      | not (reservedHashPart (B.take 32 (B.drop offset bytes))) = go (offset + 1)
      | B.index bytes (offset + 32) /= 45 = go (offset + 1)
      | otherwise = Left ("unresolved goonix placeholder in `" ++ C.unpack path
          ++ "' at byte " ++ show offset)

-- | Stream a regular file through checkReserved, retaining 32 bytes across
-- read boundaries (C++ checkReservedFile).
checkReservedFile :: RawFilePath -> IO ()
checkReservedFile path = withFileForReading path $ \handle ->
  let loop pending = do
        chunk <- B.hGetSome handle (128 * 1024)
        if B.null chunk
          then either reject pure (checkReserved path pending)
          else do
            let combined = pending <> chunk
            when (B.length combined > 32) (either reject pure (checkReserved path combined))
            loop (B.drop (max 0 (B.length combined - 32)) combined)
  in loop B.empty

-- | Refuse unresolved placeholders anywhere in an output tree: names, file
-- contents, symlink targets (C++ checkReservedTree).
checkReservedTree :: RawFilePath -> Int -> ByteString -> IO ()
checkReservedTree path depth logicalName = do
  when (depth > 1024) (reject "CA tree nesting exceeds limit")
  status <- plainAt path
  let name = if depth == 0 && not (B.null logicalName) then logicalName else baseName path
  either reject pure (checkReserved path name)
  if Plain.plainDirectory status
    then do
      entries <- directoryEntries path
      forM_ entries $ \entry -> checkReservedTree (path <> "/" <> entry) (depth + 1) ""
    else if Plain.plainRegularFile status
      then checkReservedFile path
      else if Plain.plainSymbolicLink status
        then do
          target <- Files.readSymbolicLink path
          either reject pure (checkReserved path target)
        else reject ("unsupported CA output file `" ++ C.unpack path ++ "'")

-- | The plain node at PATH.  A node with a translator on it is refused: a CA
-- output has no such file, and the daemon must not start what lies on it.
plainAt :: RawFilePath -> IO Plain.PlainStatus
plainAt path = do
  look <- Plain.lookAt path
  case look of
    Plain.PlainNode status -> pure status
    Plain.TranslatorNode _ ->
      reject ("there is a translator on `" ++ C.unpack path ++ "'")
    Plain.NoNode -> reject ("unsupported CA output file `" ++ C.unpack path ++ "'")

-- | Rewrite a regular file in bounded chunks, retaining enough tail to catch
-- matches (including UTF-32LE encodings) across read boundaries; restore the
-- mode and mtime=1 (C++ rewriteRegularFile).
rewriteRegularFile :: RawFilePath -> ByteString -> ByteString -> FileMode -> IO ()
rewriteRegularFile path from to mode = do
  -- C++ rewriteRegularFile: make the original READABLE if it is not, and NEVER
  -- CLEAR A BIT.  chmod 0600 here would strip the mode of the ORIGINAL inode,
  -- which a hard-linked twin outside this tree still shares (the store's .links
  -- dedup pool, or another store item): the rewrite installs a NEW inode at
  -- `path`, so the twin keeps whatever this left behind.  Measured against the
  -- C++ daemon: an 0555 executable's twin stays 0555, and a file whose rewrite
  -- is refused stays 0555; chmod 0600 made both 0600.
  original <- Plain.plainMode <$> plainAt path
  when (original .&. 0o400 == 0) (Files.setFileMode path ((original .&. 0o7777) .|. 0o400))
  let temporary = path <> ".goonix-rewrite"
  exists <- pathExists temporary
  when exists (reject ("CA temporary file `" ++ C.unpack temporary ++ "' already exists"))
  let keep = B.length from * 4 - 1
      -- The emit point: hold back only a WHOLE match of FROM that straddles it.
      -- A prefix test is wrong (the same trap as inverseTree, 057b2a097b9): a
      -- COMPLETE match ending exactly at the point whose last character equals
      -- FROM's first looks like a partial one, loses its last byte, and the
      -- 8-byte fragment check then REJECTS a valid file.  `pending' carries
      -- `keep' >= FROM length - 1 bytes of lookahead, so any match starting in
      -- [count-keep, count) is fully visible: test the whole pattern.
      process pending =
        let count = if B.length pending > keep then B.length pending - keep else 0
            n = B.length from
            straddling = [s | s <- [max 0 (count - keep) .. count - 1]
                         , s + n > count
                         , B.take n (B.drop s pending) == from]
        in case straddling of
             [] -> count
             _ -> minimum straddling
      -- Replace the whole matches in the emitted part, but run the opaque checks
      -- over the WHOLE buffer for occurrences STARTING before the emit point.
      -- Otherwise an opaque occurrence (a UTF-16LE/UTF-32LE encoding of FROM, or
      -- an 8-byte fragment) that straddles the point is split across two rounds,
      -- neither sees all of it, and the file is ACCEPTED with a hidden reference.
      -- `consumed' is the FILE offset of buffer[0], so a rejection names the
      -- file's byte rather than the buffer's (C++ checkOpaque offset+consumed).
      rewriteChunk buffer count consumed =
        either reject pure (replaceWholeAt buffer from to path True count consumed)
          >>= pure . B.take count
      -- The final flush is the last `pending', which starts at file offset
      -- `consumed'; replaceWhole alone would name the offset WITHIN that tail.
      rewriteTail part consumed =
        either reject pure (replaceWholeAt part from to path True (B.length part) consumed)
      -- C++ AutoDelete cleanup(temporary, false): remove the temporary on any
      -- failure (cancelled only after the rename succeeds), so a rejected
      -- output does not leave a .goonix-rewrite that poisons the next build.
      removeTemporary = do
        present <- pathExists temporary
        when present (Files.removeLink temporary)
  -- As C++: the temporary is a file which this call creates, and neither it
  -- nor the original is reached through a link.
  (withFileForReading path $ \input ->
    withNewFile temporary 0o600 $ \output descriptor -> do
      let loop pending consumed = do
            chunk <- B.hGetSome input (128 * 1024)
            if B.null chunk
              then rewriteTail pending consumed >>= B.hPut output
              else do
                let combined = pending <> chunk
                    count = process combined
                rewriteChunk combined count consumed >>= B.hPut output
                loop (B.drop count combined) (consumed + count)
      loop B.empty 0
      hFlush output
      Files.setFdMode descriptor (mode .&. 0o7777))
    `onException` removeTemporary
  restoreMtime temporary False
  Files.rename temporary path

-- | Rewrite every occurrence of a token hash in a tree: file contents, entry
-- names, symlink targets; modes and timestamps restored (C++ rewriteTree).
rewriteTree :: RawFilePath -> ByteString -> ByteString -> IO ()
rewriteTree path from to = go path 0 True
  where
    go current depth outputRoot = do
      when (depth > 1024) (reject "CA tree nesting exceeds limit")
      status <- plainAt current
      if Plain.plainDirectory status
        then do
          let originalMode = Plain.plainMode status .&. 0o7777
          Files.setFileMode current 0o700
          (do
            entries <- directoryEntries current
            forM_ entries $ \entry -> go (current <> "/" <> entry) (depth + 1) False
            forM_ entries $ \entry -> do
              name <- either reject pure (replaceWhole entry from to (current <> "/" <> entry) True)
              when (name /= entry) $ do
                when (B.null name || name == "." || name == ".." || B.elem 47 name)
                  (reject ("invalid CA file name in `" ++ C.unpack current ++ "'"))
                Files.rename (current <> "/" <> entry) (current <> "/" <> name)
            restoreMtime current False
            Files.setFileMode current originalMode)
            `catch` (\(exception :: SomeException) -> Files.setFileMode current originalMode >> throwIO exception)
        else if Plain.plainRegularFile status
          then do
            let mode = (Plain.plainMode status .&. 0o170000) .|. (if Plain.plainMode status .&. 0o100 /= 0 then 0o555 else 0o444)
            rewriteRegularFile current from to mode
          else if Plain.plainSymbolicLink status
            then do
              target <- Files.readSymbolicLink current
              target' <- either reject pure (replaceWhole target from to current True)
              when (target' /= target) $ do
                let parentPath0 = C.dropWhileEnd (/= '/') current
                    parentPath = if B.null parentPath0 then "." else B.init parentPath0
                    insideOutput = not outputRoot
                parentStatus <- plainAt parentPath
                when insideOutput (Files.setFileMode parentPath 0o700)
                (do
                  let replacement = current <> ".goonix-new-link"
                  replacementExists <- pathExists replacement
                  when replacementExists (reject ("CA temporary symlink `" ++ C.unpack replacement ++ "' already exists"))
                  Files.createSymbolicLink target' replacement
                  Files.rename replacement current
                  restoreMtime current True
                  Files.setFileMode parentPath (Plain.plainMode parentStatus .&. 0o7777))
                  `catch` (\(exception :: SomeException) ->
                    Files.setFileMode parentPath (Plain.plainMode parentStatus .&. 0o7777) >> throwIO exception)
            else reject ("unsupported CA output file `" ++ C.unpack current ++ "'")

-- | The inverse mapping: rewrite the final hash back to the token (and the
-- siblings' final hashes back to their tokens, in reverse order) and hash the
-- result as a tree, WITHOUT writing anything (C++ inverseTree).
inverseTree :: RawFilePath -> ByteString -> ByteString -> Map.Map ByteString ByteString -> IO ByteString
inverseTree path final token siblings = go path 0
  where
    inverse value =
      let step current (siblingToken, siblingFinal) =
            either error id (replaceWhole current (hashPart siblingFinal) (hashPart siblingToken) path False)
      in foldl step (either error id (replaceWhole value final token path False)) (Map.toDescList siblings)
    -- Every pattern inverse() replaces, not just `final`.  The streaming
    -- boundary must retain a partial match of ANY of them: a sibling hash that
    -- ends within 31 bytes of the end of a file, or that straddles a 128 KiB
    -- read, was otherwise split across chunks and never inverted.  sameContent
    -- then reported false for identical content - a spurious CA collision for
    -- multi-output derivations (e.g. a wrapper whose last line execs a sibling
    -- output's binary).  Shared with C++ inverseTree, which is being fixed the
    -- same way.
    patterns = final : [hashPart siblingFinal | (_, siblingFinal) <- Map.toList siblings]
    go current depth = do
      when (depth > 1024) (caError "CA tree nesting exceeds 1024 directories")
      status <- plainAt current
      if Plain.plainRegularFile status
        then do
          sink <- newHashSink SHA256
          let executable = if Plain.plainMode status .&. 0o100 /= 0 then 1 else 0
          updateHashSink sink (treeDomain <> B.pack [1, executable] <> put64 (fromIntegral (Plain.plainSize status)))
          withFileForReading current $ \handle ->
            let keep = maximum (0 : [B.length p - 1 | p <- patterns])
                -- Emit up to count0, holding back only a match that STRADDLES
                -- that point.  `combined` already carries `keep` bytes of
                -- lookahead, and keep >= every pattern length - 1, so a match
                -- starting at or after count0-keep is fully visible: test the
                -- whole pattern, not just its prefix.  A prefix test is wrong
                -- for a self-overlapping pattern (32 equal characters): its
                -- 31-byte suffix is also its 31-byte prefix, so a COMPLETE
                -- match ending at count0 looked like a partial one and was cut
                -- after its first byte, leaving neither half matchable.
                retained count0 combined =
                  let straddling = [s
                                   | p <- patterns
                                   , let n = B.length p
                                   , s <- [max 0 (count0 - keep) .. count0 - 1]
                                   , s + n > count0
                                   , B.take n (B.drop s combined) == p]
                  in case straddling of
                       [] -> count0
                       _ -> minimum straddling
                loop pending = do
                  chunk <- B.hGetSome handle (128 * 1024)
                  if B.null chunk
                    then updateHashSink sink (inverse pending)
                    else do
                      let combined = pending <> chunk
                          count0 = if B.length combined > keep then B.length combined - keep else 0
                          count = retained count0 combined
                      updateHashSink sink (inverse (B.take count combined))
                      loop (B.drop count combined)
            in loop B.empty
          printHash <$> finishHashSink sink
        else if Plain.plainSymbolicLink status
          then do
            target <- Files.readSymbolicLink current
            pure (printHash (Hash SHA256 (sha256 (treeDomain <> B.pack [2] <> putBytes (inverse target)))))
          else if Plain.plainDirectory status
            then do
              entries <- directoryEntries current
              let ordered = sortBy (\a b -> compare (inverse a) (inverse b)) entries
              parts <- forM ordered $ \entry -> do
                child <- go (current <> "/" <> entry) (depth + 1)
                pure (putBytes (inverse entry) <> putBytes child)
              pure (printHash (Hash SHA256 (sha256 (treeDomain <> B.pack [3]
                <> put64 (fromIntegral (length ordered)) <> B.concat parts))))
            else caError ("unsupported file type in CA tree `" ++ C.unpack current ++ "'")

printHash :: Hash -> ByteString
printHash = encodeBase16 . hashDigest
  where
    encodeBase16 = B.concatMap (\w -> B.pack [hexChar (w `div` 16), hexChar (w `mod` 16)])
    hexChar n = if n < 10 then 48 + n else 87 + n

-- | C++ sameContent: the inverse tree hashes to the expected tree hash.
sameContent :: RawFilePath -> ByteString -> ByteString -> Hash -> Map.Map ByteString ByteString -> IO Bool
sameContent path final token expected siblings = do
  inverse <- inverseTree path (hashPart final) (hashPart token) siblings
  pure (inverse == printHash expected)

-- | A strict store path: the store prefix, a 32-character base32 hash part
-- (NOT the reserved alphabet), '-', a nonempty name (C++ isStorePathStrict).
isStorePathStrict :: ByteString -> ByteString -> Bool
isStorePathStrict store path =
  B.length path > B.length store + 1
  && B.take (B.length store + 1) path == store <> "/"
  && let basename = B.drop (B.length store + 1) path
         hash = B.take 32 basename
     in B.length basename >= 34 && B.index basename 32 == 45
        && B.all (`B.elem` base32Alphabet) hash
        && either (const False) (const True) (validateStoreName (B.drop 33 basename))

-- | C++ checkResolvedDerivation: marked resolved, no floating inputs, outputs
-- are tokens (content) or strict paths (resolved/fixed), environment agrees,
-- and no placeholder survives anywhere.
checkResolvedDerivation :: ByteString -> Derivation -> Either String ()
checkResolvedDerivation store drv = do
  unless (resolvedDerivation (Map.lookup "goonixResolved" (environment drv)))
    (Left "goonix: derivation is not marked resolved")
  unless (Map.null (inputDrvs drv)) (Left "goonix: resolved derivation still has floating inputs")
  addressing <- addressingOf (Map.lookup "goonixAddressing" (environment drv))
  forM_ (Map.toList (outputs drv)) $ \(output, out) -> do
    let path = outputPath out
        fixed = not (B.null (outputHash out))
    if fixed
      then unless (isStorePathStrict store path) (Left ("goonix: invalid fixed output `" ++ C.unpack path ++ "'"))
      else case addressing of
        Content -> unless (isTokenStorePath store path)
          (Left ("goonix: content output `" ++ C.unpack path ++ "' is not a self token"))
        Resolved -> unless (isStorePathStrict store path)
          (Left ("goonix: resolved output `" ++ C.unpack path ++ "' is not a final store path"))
        Input -> Left "goonix: resolved derivation has input addressing"
    case Map.lookup output (environment drv) of
      Just value | value /= path ->
        Left ("goonix: resolved output `" ++ C.unpack output ++ "' disagrees with its environment")
      _ -> Right ()
  let scan value = go value 0
        where
          prefix = store <> "/"
          go current at = case breakOn prefix (B.drop at current) of
            (_, rest) | B.null rest -> Right ()
            (before, _) ->
              let start = at + B.length before
                  end = start + B.length prefix + B.length (B.takeWhile (\c -> c `notElem` [47, 34, 39, 32, 10, 9, 41, 40, 44]) (B.drop (start + B.length prefix) current))
                  candidate = B.take (end - start) (B.drop start current)
              in if isPlaceholderPath store candidate
                then Left ("goonix: unresolved placeholder `" ++ C.unpack candidate ++ "' in resolved derivation")
                else go current end
  scan (builder drv)
  forM_ (args drv) scan
  forM_ (Map.elems (environment drv)) scan

-- | C++ checkGoonixDerivationOutputs (ca.cc:260), run by checkGoonixBatchRegistration
-- when a CA derivation is registered (local-store.cc:996, after addValidPath with
-- checkOutputs=false).  Validates each output's path identity AND its environment
-- path.  For an unresolved content/resolved-addressed derivation the output path
-- is the placeholder (hash of the blank derivation bytes) while the environment
-- carries the logical self token -- the two deliberately differ.  A malformed CA
-- derivation (e.g. an output outside the store) fails the placeholder identity and
-- is refused, rolling the registration back.
checkGoonixDerivationOutputs :: ByteString -> ByteString -> Derivation -> Either String ()
checkGoonixDerivationOutputs store drvPath drv = do
  addressing <- addressingOf (Map.lookup "goonixAddressing" (environment drv))
  let name = derivationName drvPath
      blank = blankOutputPaths drv
      bytes = writeDerivation blank
      resolved = resolvedDerivation (Map.lookup "goonixResolved" (environment drv))
      tokenForm = drv
        { outputs = Map.mapWithKey (\output out -> if not (B.null (outputHash out)) then out
            else out { outputPath = tokenPath store output (storePathToName store (outputPath out)) }) (outputs drv)
        , environment = foldl (\env (output, out) ->
            if not (B.null (outputHash out)) then env
            else Map.insert output (tokenPath store output (storePathToName store (outputPath out))) env)
            (Map.delete "goonixResolved" (environment drv)) (Map.toList (outputs drv))
        }
      provisionalBytes = writeDerivation tokenForm
      suffix output = if output == "out" then "" else "-" <> output
  -- A token or placeholder path is not made by makeStorePath, which checks a
  -- name; check all of them before one goes into any path.
  mapM_ (validateStoreName . (name <>) . suffix) (Map.keys (outputs drv))
  forM_ (Map.toList (outputs drv)) $ \(output, out) -> do
    let path = outputPath out
        outName = name <> suffix output
    expected <- if not (B.null (outputHash out))
      then do
        (recursive, algorithm, digest) <- parseHashInfo out
        makeFixedOutputPath store recursive algorithm digest outName
      else case addressing of
        Content -> pure (if resolved
          then tokenPath store output outName
          else makePlaceholder store bytes output outName)
        Resolved -> if resolved
          then resolvedAddressedPath store output outName provisionalBytes
          else pure (makePlaceholder store bytes output outName)
        Input -> Left ("goonix: input-addressed output `" ++ C.unpack output ++ "' reached CA validation")
    when (path /= expected) $
      Left ("goonix: output `" ++ C.unpack output ++ "' has incorrect path `" ++ C.unpack path
        ++ "', expected `" ++ C.unpack expected ++ "'")
    let expectedEnvironment =
          if goonixAddressed (Map.lookup "goonixAddressing" (environment drv))
             && not resolved && B.null (outputHash out)
            then tokenPath store output outName
            else expected
    case Map.lookup output (environment drv) of
      Just value | value == expectedEnvironment -> Right ()
      _ -> Left ("goonix: output `" ++ C.unpack output ++ "' has an incorrect environment path")
  where
    derivationName path =
      let n = storePathToName store path
      in if ".drv" `B.isSuffixOf` n then B.take (B.length n - 4) n else n

-- | C++ checkInputAddressedPolicy: an input-addressed derivation may not depend
-- on a content/resolved-addressed one.  `load' reads an input derivation; an
-- absent input is left to the normal validity machinery (Nothing).
checkInputAddressedPolicy :: Derivation -> (ByteString -> IO (Maybe Derivation)) -> IO ()
checkInputAddressedPolicy drv load = do
  when (goonixAddressed (Map.lookup "goonixAddressing" (environment drv))) (pure ())
  unless (goonixAddressed (Map.lookup "goonixAddressing" (environment drv))) $
    forM_ (Map.keys (inputDrvs drv)) $ \input -> do
      loaded <- load input
      forM_ loaded $ \inDrv ->
        when (goonixAddressed (Map.lookup "goonixAddressing" (environment inDrv))) $
          caError ("input-addressed derivation depends on content/resolved-addressed `"
            ++ C.unpack input ++ "'; mark the dependent as content-addressed too (goonix mixed policy)")

-- | C++ resolveDerivation: LOAD reads an input derivation (C++
-- derivationFromPath), the realised callback chooses each input output's
-- path; placeholders are substituted in builder/args/env; content outputs stay
-- at token paths, resolved outputs get resolvedAddressedPath over the canonical
-- bytes without goonixResolved, then the marker is set and the env synced.
resolveDerivation :: ByteString -> (ByteString -> IO Derivation) -> ByteString -> Derivation
  -> (ByteString -> Derivation -> ByteString -> IO ByteString)
  -> IO Derivation
resolveDerivation store load unresolvedPath unresolved realised = do
  replacementLists <- forM (Map.toList (inputDrvs unresolved)) $ \(input, outs) ->
    forM (Set.toList outs) $ \output -> do
      inDrv <- load input
      case Map.lookup output (outputs inDrv) of
        Nothing -> caError ("derivation has no output `" ++ C.unpack output ++ "'")
        Just out -> do
          chosen <- realised input inDrv output
          pure (outputPath out, chosen)
  let replacements = Map.fromList (concat replacementLists)
      chosenPaths = Map.elems replacements
      substitute value = Map.foldlWithKey' (\current from to -> replaceAll from to current) value replacements
      replaceAll from to = go
        where
          go current = case breakOn from current of
            (before, rest) | B.null rest -> current
                           | otherwise -> before <> to <> go (B.drop (B.length from) rest)
      substituted = unresolved
        { builder = substitute (builder unresolved)
        , args = map substitute (args unresolved)
        , environment = Map.map substitute (environment unresolved)
        , inputSrcs = Set.union (inputSrcs unresolved) (Set.fromList chosenPaths)
        , inputDrvs = Map.empty
        }
      -- Content outputs stay at their token paths; placeholders removed.
      tokenised = substituted
        { outputs = Map.mapWithKey (\output out ->
            if not (B.null (outputHash out)) then out
            else out { outputPath = tokenPath store output (storePathToName store (outputPath out)) })
            (outputs substituted)
        }
      syncEnv drv' = drv' { environment = foldl (\env (output, out) -> Map.insert output (outputPath out) env)
                              (environment drv') (Map.toList (outputs drv')) }
      withoutMarker = syncEnv (tokenised { environment = Map.delete "goonixResolved" (environment tokenised) })
      pathBytes = writeDerivation withoutMarker
      marked = withoutMarker { environment = Map.insert "goonixResolved" "1" (environment withoutMarker) }
      addressing = addressingOf (Map.lookup "goonixAddressing" (environment unresolved))
  resolvedOutputs <- case addressing of
    Right Resolved -> forM (Map.toList (outputs marked)) $ \(output, out) ->
      if not (B.null (outputHash out))
        then pure (output, out)
        else do
          let name = storePathToName store (outputPath (outputs unresolved Map.! output))
          path <- either caError pure (resolvedAddressedPath store output name pathBytes)
          pure (output, out { outputPath = path })
    _ -> pure (Map.toList (outputs marked))
  let resolved = syncEnv (marked { outputs = Map.fromList resolvedOutputs })
  either caError pure (checkResolvedDerivation store resolved)
  pure resolved

-- | C++ contentOutputOrder: an output referring to a sibling's token is
-- finalised after that sibling; cycles are refused.
contentOutputOrder :: Derivation -> [RawFilePath] -> RawFilePath -> IO [(ByteString, ByteString)]
contentOutputOrder drv allPaths chrootRoot = do
  let outputPaths = Map.fromList [(outputPath out, output) | (output, out) <- Map.toList (outputs drv)]
  (_, _, order) <- foldM (visit outputPaths) (Set.empty, Set.empty, []) (map outputPath (Map.elems (outputs drv)))
  pure (reverse order)
  where
    visit outputPaths (visiting, done, order) path
      | Set.member path done = pure (visiting, done, order)
      | Set.member path visiting = reject "cycle between content-addressed sibling outputs"
      | otherwise = do
          let physical = chrootRoot <> path
          (references, _) <- scanReferences physical allPaths
          (visiting', done', order') <- foldM (visit outputPaths)
            (Set.insert path visiting, done, order)
            [sibling | (sibling, _) <- Map.toList outputPaths, sibling /= path, Set.member sibling references]
          pure (Set.delete path visiting', Set.insert path done', (outputPaths Map.! path, path) : order')

-- | The result of finalising one content output.
data Finalised = Finalised
  { finalPath :: !ByteString
  , finalReferences :: ![ByteString]
  , finalNarHash :: !Hash
  , finalNarSize :: !Word64
  , finalCreated :: !Bool
  }

-- | C++ finaliseContentOutput: check the reserved tree, rewrite sibling tokens,
-- scan references, tree-hash, compute the content address, root it, reuse an
-- identical existing item or refuse a collision, rewrite the self token, rename,
-- verify the inverse mapping, and return the final path with its NAR facts.
finaliseContentOutput :: Store -> ByteString -> ByteString -> ByteString -> ByteString
  -> [RawFilePath] -> Map.Map ByteString ByteString -> RawFilePath
  -> (ByteString -> IO ()) -> (ByteString -> IO Bool) -> IO Finalised
finaliseContentOutput store storeDir token output name allPaths finalOutputs actualTokenPath addTempRoot damaged = do
  let physical = if B.null actualTokenPath then token else actualTokenPath
      referencePaths0 = allPaths ++ Map.elems finalOutputs
  checkReservedTree physical 0 (baseName token)
  forM_ (Map.toList finalOutputs) $ \(siblingToken, siblingFinal) ->
    when (siblingToken /= token) $
      rewriteTree physical (hashPart siblingToken) (hashPart siblingFinal)
  (initialReferences, _) <- scanReferences physical referencePaths0
  built <- treeHash physical
  let namingReferences = Set.delete token initialReferences
  final <- either caError pure (contentAddressedPath storeDir output name built (Set.toList namingReferences))
  addTempRoot final
  let referencePaths = final : referencePaths0
      oldHash = hashPart token
      newHash = hashPart final
      siblings = Map.delete token finalOutputs
      scanAndHash path = do
        (references, _) <- scanReferences path referencePaths
        nar <- hashNar path
        size <- narSize path
        pure (Set.toList references, nar, size)
      reuseExisting = do
        -- C++ ca.cc:961/974 call sameContent(final, final, token, built) with
        -- the siblings parameter DEFAULTED to {}.  Passing the sibling map here
        -- makes inverseTree reverse sibling hashes the C++ side leaves alone,
        -- so the digest differs and a legitimate reuse reads as a collision.
        same <- sameContent final final token built Map.empty
        unless same (reject ("CA content address collision at `" ++ C.unpack final ++ "': existing item differs"))
        physicalValid <- isValidPath store physical
        unless physicalValid (deleteTree physical)
        (references, nar, size) <- scanAndHash final
        pure (Finalised final references nar size False)
      -- C++ finaliseContentOutput: a final path produced by an earlier output of
      -- this same build is not registered until the whole output set is checked.
      stagedSibling = any (\(siblingToken, siblingFinal) ->
        siblingFinal == final || (physical == siblingToken && final == siblingFinal))
        (Map.toList finalOutputs)
      -- A repair: what was just built has the address of an item that is
      -- valid and no longer has these contents, and takes its place.
      replaceDamaged = do
        rewriteTree physical oldHash newHash
        good <- sameContent physical final token built Map.empty
        unless good (reject ("CA inverse mapping failed for `" ++ C.unpack final ++ "'"))
        (references, nar, size) <- scanAndHash physical
        old <- putInPlace physical final (besidePath storeDir "replaced" final)
        forM_ old deleteTree
        pure (Finalised final references nar size True)
      finaliseFresh = do
        rewriteTree physical oldHash newHash
        Files.rename physical final
        good <- sameContent final final token built Map.empty
        unless good (deleteTree final >> reject ("CA inverse mapping failed for `" ++ C.unpack final ++ "'"))
        (references, nar, size) <- scanAndHash final
        pure (Finalised final references nar size True)
  exists <- pathExists final
  if not exists
    then finaliseFresh
    else do
      valid <- isValidPath store final
      if not valid && not stagedSibling
        then do
          -- A daemon that died between the rename and registration leaves an
          -- unregistered tree here.  The token lock prevents another build of
          -- this output from concurrently creating it.  The new token tree has
          -- independently selected this content address; replace the leftover
          -- and prove the inverse mapping below (C++ ca.cc).
          deleteTree final
          finaliseFresh
        else do
          broken <- if valid then damaged final else pure False
          if broken then replaceDamaged else reuseExisting

-- | C++ removeGoonixEnvironment: goonix* and __files/__file:* are daemon
-- metadata, never builder environment.
removeGoonixEnvironment :: Map.Map ByteString ByteString -> Map.Map ByteString ByteString
removeGoonixEnvironment = Map.filterWithKey $ \key _ ->
  not ("goonix" `B.isPrefixOf` key || key == "__files" || "__file:" `B.isPrefixOf` key)

-- | C++ materialiseGoonixFiles: write the embedded builder files into the build
-- directory and point $NIX_BUILD_TOP/<name> arguments at them.
materialiseGoonixFiles :: Derivation -> [ByteString] -> RawFilePath -> RawFilePath -> IO [ByteString]
materialiseGoonixFiles drv arguments hostDirectory sandboxDirectory =
  case Map.lookup "__files" (environment drv) of
    Nothing -> pure arguments
    Just embedded -> foldM materialise arguments (C.words embedded)
  where
    materialise current name = do
      when (B.null name || B.index name 0 == 47 || B.elem 92 name)
        (caError ("invalid embedded builder file `" ++ C.unpack name ++ "'"))
      forM_ (C.split '/' name) $ \component ->
        when (B.null component || component == "." || component == "..")
          (caError ("invalid embedded builder file `" ++ C.unpack name ++ "'"))
      value <- case Map.lookup ("__file:" <> name) (environment drv) of
        Just v -> pure v
        Nothing -> caError ("missing embedded builder file `" ++ C.unpack name ++ "'")
      let file = hostDirectory <> "/" <> name
          sandboxFile = sandboxDirectory <> "/" <> name
          current' = map (\arg -> if arg == "$NIX_BUILD_TOP/" <> name then sandboxFile else arg) current
          directory = C.dropWhileEnd (/= '/') file
      unless (B.null directory) (mkdirParents (B.init directory))
      B.writeFile (C.unpack file) value
      pure current'