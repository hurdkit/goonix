{-# LANGUAGE GHC2024 #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE StrictData #-}

module Goonix.Store.ReadOnly
  ( Store (..)
  , ValidPathInfo (..)
  , StoreError (..)
  , openStore
  , closeStore
  , findRoots
  , toStorePath
  , isValidPath
  , queryValidPaths
  , queryAllValidPaths
  , queryPathInfo
  , queryPathHash
  , unknownNarHash
  , queryReferences
  , queryReferrers
  , queryDeriver
  , queryValidDerivers
  , queryDerivationOutputs
  , queryDerivationOutputNames
  , queryPathFromHashPart
  , queryFailedPaths
  , hasPathFailed
  , storePath
  , assertStorePath
  , storePathStrict
  , storePathStrictIn
  , assertStorePathStrict
  , storeError
  ) where

import Control.Exception (Exception (displayException), bracketOnError, catch, throwIO, try)
import Control.Monad (foldM, when)
import Data.ByteString (ByteString)
import qualified Data.ByteString as B
import qualified Data.ByteString.Char8 as C
import Data.Int (Int64)
import qualified Data.Map.Strict as Map
import Data.List (sort)
import System.IO.Error (tryIOError)
import System.FilePath (takeDirectory, (</>))
import Foreign.C.Error (Errno (..), eACCES, eNOENT, eNOTDIR)
import GHC.IO.Exception (ioe_errno)
import System.Posix.ByteString (RawFilePath)
import qualified System.Posix.Files.ByteString as Files
import Data.Word (Word32, Word64)
import qualified Goonix.Config as Config
import Goonix.Store.Files (directoryEntries, mkdirParents, replaceFile)
import Goonix.Store.GuixProgram (canonPath)
import Goonix.Store.Base32 (decodeBase16, base32Alphabet)
import Goonix.Store.Database
import Goonix.Store.Hash
import Goonix.Store.Path (validateStoreName)
import qualified Goonix.Store.Plain as Plain

data Store = Store
  { storeDirectory :: !ByteString
  , storeDatabasePath :: !FilePath
  , storeStateDirectory :: !ByteString
  , database :: !Database
  , syncBeforeRegistering :: !Bool
  , statementValidPath :: !Statement
  , statementAllPaths :: !Statement
  , statementReferences :: !Statement
  , statementReferrers :: !Statement
  , statementValidDerivers :: !Statement
  , statementDerivationOutputs :: !Statement
  , statementHashPart :: !Statement
  , statementFailedPaths :: !Statement
  }

data ValidPathInfo = ValidPathInfo
  { infoId :: !Int64
  , infoPath :: !ByteString
  , infoHash :: !ByteString
  , infoDeriver :: !ByteString
  , infoReferences :: ![ByteString]
  , infoRegistrationTime :: !Word64
  , infoNarSize :: !Word64
  } deriving (Eq, Show)

data StoreError = StoreError
  { storeErrorMessage :: !ByteString
  , storeErrorStatus :: !Word32
  } deriving (Eq, Show)
instance Exception StoreError where
  displayException = C.unpack . storeErrorMessage

storeError :: String -> StoreError
storeError message = StoreError (C.pack message) 1

assertStorePath :: Store -> ByteString -> IO ByteString
assertStorePath store path = either (throwIO . storeError) pure (storePath store path)

-- | C++ assertStorePathStrict (store-api.cc): a store path whose 32-character
-- hash part uses the base32 alphabet and whose name is valid.  Stricter than
-- storePath (which only checks the prefix); used by the strict single-path reads.
storePathStrict :: Store -> ByteString -> Either String ByteString
storePathStrict store = storePathStrictIn (storeDirectory store)

-- | 'storePathStrict' for the store in a directory, where none is open.
storePathStrictIn :: ByteString -> ByteString -> Either String ByteString
storePathStrictIn dir path
  | B.length path > B.length dir + 1
    && B.take (B.length dir + 1) path == dir <> "/"
    && let basename = B.drop (B.length dir + 1) path
           hash = B.take 32 basename
       in B.length basename >= 34 && B.index basename 32 == 45
          && B.all (`B.elem` base32Alphabet) hash
          && either (const False) (const True) (validateStoreName (B.drop 33 basename)) = Right path
  | otherwise = Left ("path `" ++ C.unpack path ++ "' is not a valid store path")

assertStorePathStrict :: Store -> ByteString -> IO ByteString
assertStorePathStrict store path = either (throwIO . storeError) pure (storePathStrict store path)

openStore :: ByteString -> FilePath -> ByteString -> IO Store
openStore directory databasePath state = withSchemaLock $ do
  mkdirParents (C.pack (takeDirectory databasePath))
  -- Before anything is written to the database.
  let schemaFile = C.pack (takeDirectory databasePath </> "schema")
  new <- isNewStore schemaFile
  bracketOnError (openReadWrite databasePath) closeDatabase $ \db -> do
    initializeSchemaSql db new (C.pack Config.schemaSql)
    -- C++ writes the file in place; an empty one is refused for good.
    when new $ replaceFile schemaFile (C.pack (show schemaVersion))
    let prepare' = prepare db
    Store directory databasePath state db False
      <$> prepare' "select id, hash, registrationTime, deriver, narSize from ValidPaths where path = ?;"
      <*> prepare' "select path from ValidPaths"
      <*> prepare' "select path from Refs join ValidPaths on reference = id where referrer = ?;"
      <*> prepare' "select path from Refs join ValidPaths on referrer = id where reference = (select id from ValidPaths where path = ?);"
      <*> prepare' "select v.path from DerivationOutputs d join ValidPaths v on d.drv = v.id where d.path = ?;"
      <*> prepare' "select id, path from DerivationOutputs where drv = ?;"
      <*> prepare' "select path from ValidPaths where path >= ? limit 1;"
      <*> prepare' "select path from FailedPaths;"

-- | The version of the database's layout (C++ nixSchemaVersion).
schemaVersion :: Int
schemaVersion = 7

-- | C++ LocalStore's constructor with getSchema: refuse the database of
-- another version than 'schemaVersion', which FILE gives; True when there is
-- no database yet.
isNewStore :: ByteString -> IO Bool
isNewStore file = do
  present <- (True <$ Files.getFileStatus file) `catch` \failure ->
    if absent failure then pure False else throwIO failure
  version <- if present then parse <$> B.readFile (C.unpack file) else pure (Just 0)
  case version of
    Nothing -> refuse ("`" ++ C.unpack file ++ "' is corrupt")
    Just number
      | number > schemaVersion -> refuse ("current store schema is version "
          ++ show number ++ ", but I only support " ++ show schemaVersion)
      | number /= 0 && number < schemaVersion -> refuse
          ("Your store database uses an implausibly old schema, version "
           ++ show number ++ ".")
      | otherwise -> pure (number == 0)
  where
    refuse = throwIO . storeError
    absent failure = fmap Errno (ioe_errno failure) `elem` [Just eNOENT, Just eNOTDIR]
    -- C++ string2Int: white space, then an int and nothing after it.
    parse text = case C.readInt (C.dropWhile isSpace text) of
      Just (number, rest)
        | B.null rest, abs number <= 2147483647 -> Just number
      _ -> Nothing
    isSpace character = character == ' ' || (character >= '\t' && character <= '\r')

closeStore :: Store -> IO ()
closeStore store = do
  mapM_ closeStatement
    [ statementValidPath store, statementAllPaths store, statementReferences store
    , statementReferrers store, statementValidDerivers store, statementDerivationOutputs store
    , statementHashPart store, statementFailedPaths store ]
  closeDatabase (database store)

-- | The root links under the state directory, each with the store item it
-- keeps, as C++ findRoots.
findRoots :: Store -> (ByteString -> IO ()) -> IO [(ByteString, ByteString)]
findRoots store report = do
  let state = storeStateDirectory store
  roots <- foldM (scanRoot store report) Map.empty
    [state <> "/gcroots", state <> "/manifests", state <> "/profiles"]
  pure (Map.toAscList roots)

-- | Add the roots at PATH, and below it when it is a directory.  An entry that
-- cannot be read for good (no permission, gone, or a file where a directory is
-- named) is left out, that entry alone.  Any other error fails the walk: no
-- collection runs on a part of the roots.
scanRoot :: Store -> (ByteString -> IO ()) -> Map.Map ByteString ByteString -> RawFilePath
  -> IO (Map.Map ByteString ByteString)
scanRoot store report roots path = visit `catch` \failure ->
    if permanent failure then pure roots else throwIO failure
  where
    visit = do
      -- A directory with roots may be mounted: its roots must not be missed.
      look <- Plain.lookThroughOwn path
      if Plain.isDirectory look
        then directoryEntries path >>=
          foldM (\found name -> scanRoot store report found (path <> "/" <> name)) roots
        else if Plain.isSymbolicLink look
          then do
            target <- Files.readSymbolicLink path
            if inStore target then root path target else indirectRoot target
          else if Plain.isRegularFile look
            then root path (storeDirectory store <> "/" <> snd (C.breakEnd (== '/') path))
            else pure roots
    indirectRoot target = do
      -- An indirect root: the target is a link into the store.
      let absolute
            | B.isPrefixOf "/" target = target
            | otherwise = fst (C.breakEnd (== '/') path) <> target
          indirect = canonPath absolute
          automatic = (storeStateDirectory store <> "/gcroots/auto/") `B.isPrefixOf` path
          stale = do
            -- Only a missing intermediate makes an automatic root stale.
            -- Leave a dangling intermediate symlink alone.
            current <- Files.readSymbolicLink path
            when (current == target) $ do
              report ("removing stale link from `" <> path <> "' to `" <> indirect <> "'")
              _ <- tryIOError (Files.removeLink path)
              pure ()
            pure roots
      result <- try (Plain.lookAt indirect)
      case result of
        Right (Plain.PlainNode status) | Plain.plainSymbolicLink status -> do
          second <- Files.readSymbolicLink indirect
          if inStore second then root indirect second else pure roots
        Right Plain.NoNode | automatic -> stale
        Right _ -> pure roots
        Left failure
          | automatic
          , fmap Errno (ioe_errno failure) `elem` [Just eNOENT, Just eNOTDIR] -> stale
          | otherwise -> throwIO failure
    inStore = B.isPrefixOf (storeDirectory store <> "/")
    -- A link to a file inside an item keeps the item.
    root link target = do
      let item = toStorePath store target
      valid <- isValidPath store item
      pure (if valid then Map.insert link item roots else roots)
    permanent failure =
      maybe False ((`elem` [eACCES, eNOENT, eNOTDIR]) . Errno) (ioe_errno failure)

-- | The store item that PATH, a path under the store directory, is or is
-- inside of.
toStorePath :: Store -> ByteString -> ByteString
toStorePath store path = B.take (prefix + B.length item) path
  where
    prefix = B.length (storeDirectory store) + 1
    item = C.takeWhile (/= '/') (B.drop prefix path)

storePath :: Store -> ByteString -> Either String ByteString
storePath store path
  | B.isPrefixOf (storeDirectory store <> "/") path
      && not (B.isInfixOf "/" (B.drop (B.length (storeDirectory store) + 1) path))
      && B.length path > B.length (storeDirectory store) + 1 = Right path
  | otherwise = Left ("path `" ++ C.unpack path ++ "' is not in the store")

queryRowsStatement :: Store -> Statement -> [Value] -> IO [[ByteString]]
queryRowsStatement store statement values = map (map bytes) <$> query (database store) statement values
  where
    bytes (Bytes value) = value
    bytes Null = B.empty
    bytes (Integer value) = error ("integer SQLite value where bytes expected: " ++ show value)

queryOne :: Store -> Statement -> [Value] -> IO (Maybe [Value])
queryOne store statement values = query (database store) statement values >>= \case
  [] -> pure Nothing
  [row] -> pure (Just row)
  _ -> throwIO (storeError "SQLite query returned multiple rows")

pathId :: Store -> ByteString -> IO Int64
pathId store path = queryOne store (statementValidPath store)
  [Bytes path] >>= \case
    Just (Integer identifier:_) -> pure identifier
    _ -> throwIO (storeError ("path `" ++ C.unpack path ++ "' is not valid"))

isValidPath :: Store -> ByteString -> IO Bool
isValidPath store path = case storePath store path of
  Left _ -> pure False
  Right _ -> maybe False (const True) <$> queryOne store (statementValidPath store)
    [Bytes path]

queryValidPaths :: Store -> [ByteString] -> IO [ByteString]
queryValidPaths store paths = do
  valid <- mapM (isValidPath store) paths
  pure (sort [path | (path, True) <- zip paths valid])

queryAllValidPaths :: Store -> IO [ByteString]
queryAllValidPaths store = sort . concat <$> queryRowsStatement store (statementAllPaths store) []

queryPathInfo :: Store -> ByteString -> IO ValidPathInfo
queryPathInfo store path = do
  _ <- either (throwIO . storeError) pure (storePath store path)
  row <- queryOne store (statementValidPath store)
    [Bytes path]
  case row of
    Just [Integer identifier, Bytes hashField, Integer registered, deriver, narSize] -> do
      hash <- either (throwIO . storeError) pure (parseHashField path hashField)
      references <- queryReferencesById store identifier
      pure ValidPathInfo
        { infoId = identifier
        , infoPath = path
        , infoHash = hash
        , infoDeriver = case deriver of Bytes value -> value; _ -> B.empty
        , infoReferences = references
        , infoRegistrationTime = fromIntegral registered
        , infoNarSize = case narSize of Integer value -> fromIntegral value; _ -> 0
        }
    _ -> throwIO (storeError ("path `" ++ C.unpack path ++ "' is not valid"))

queryReferencesById :: Store -> Int64 -> IO [ByteString]
queryReferencesById store identifier = sort . concat <$> queryRowsStatement store (statementReferences store)
  [Integer identifier]

-- Older stores used an all-zero SHA256 digest for an unknown NAR hash.
unknownNarHash :: ByteString -> Bool
unknownNarHash digest = digest == B.replicate 32 0

queryPathHash :: Store -> ByteString -> IO ByteString
queryPathHash store = fmap infoHash . queryPathInfo store

queryReferences :: Store -> ByteString -> IO [ByteString]
queryReferences store = fmap infoReferences . queryPathInfo store

queryReferrers :: Store -> ByteString -> IO [ByteString]
queryReferrers store path = do
  _ <- either (throwIO . storeError) pure (storePath store path)
  sort . concat <$> queryRowsStatement store (statementReferrers store)
    [Bytes path]

queryDeriver :: Store -> ByteString -> IO ByteString
queryDeriver store = fmap infoDeriver . queryPathInfo store

queryValidDerivers :: Store -> ByteString -> IO [ByteString]
queryValidDerivers store path = do
  _ <- either (throwIO . storeError) pure (storePath store path)
  sort . concat <$> queryRowsStatement store (statementValidDerivers store)
    [Bytes path]

queryDerivationOutputs :: Store -> ByteString -> IO [ByteString]
queryDerivationOutputs store path = do
  identifier <- pathId store path
  rows <- queryRowsStatement store (statementDerivationOutputs store) [Integer identifier]
  pure (sort [path | [_, path] <- rows])

queryDerivationOutputNames :: Store -> ByteString -> IO [ByteString]
queryDerivationOutputNames store path = do
  identifier <- pathId store path
  rows <- queryRowsStatement store (statementDerivationOutputs store) [Integer identifier]
  pure (sort [name | [name, _] <- rows])

queryPathFromHashPart :: Store -> ByteString -> IO ByteString
queryPathFromHashPart store hashPart
  | B.length hashPart /= 32 = throwIO (storeError "invalid hash part")
  | otherwise = do
      let prefix = storeDirectory store <> "/" <> hashPart
      result <- queryRowsStatement store (statementHashPart store) [Bytes prefix]
      pure $ case result of
        [[path]] | B.isPrefixOf prefix path -> path
        _ -> B.empty

queryFailedPaths :: Store -> IO [ByteString]
queryFailedPaths store = sort . concat <$> queryRowsStatement store (statementFailedPaths store) []

hasPathFailed :: Store -> ByteString -> IO Bool
hasPathFailed store path = not . null <$> queryRows (database store)
  "select path from FailedPaths where path = ?;" [Bytes path]

parseHashField :: ByteString -> ByteString -> Either String ByteString
parseHashField path field = case B.break (== 58) field of
  (algorithmName', rest) | not (B.null rest) -> do
    algorithm <- algorithmFromName algorithmName'
    digest <- decodeBase16 (B.drop 1 rest)
    if B.length digest == digestLength algorithm
      then Right digest
      else Left ("corrupt hash in valid-path entry for `" ++ C.unpack path ++ "'")
  _ -> Left ("corrupt hash `" ++ C.unpack field ++ "' in valid-path entry for `" ++ C.unpack path ++ "'")
