{-# LANGUAGE GHC2024 #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE StrictData #-}

module Goonix.Store.Settings
  ( Settings (..)
  , defaultSettings
  , setSetting
  , setting
  , settingBool
  , settingInt
  , deduplicateOnRegistration
  , applySetOptions
  , substituteURLs
  , parseDaemonOptions
  , DaemonAction (..)
  , OptionError (..)
  , DaemonOptions (..)
  , defaultDaemonOptions
  ) where

import Data.Bits ((.&.))
import Data.Char (isDigit, isSpace, toLower)
import Data.ByteString (ByteString)
import qualified Data.ByteString as B
import qualified Data.ByteString.Char8 as C
import qualified Data.Map.Strict as Map
import Data.Word (Word32)
import qualified Goonix.Config as Config
import Goonix.Store.Wire (goonixPeerLevel, goonixSettingsLevel)

data Settings = Settings
  { values :: !(Map.Map ByteString ByteString)
  , trusted :: !Bool
  , remote :: !Bool
  , keepFailed :: !Bool
  , keepGoing :: !Bool
  , verbosity :: !Int
  , buildVerbosity :: !Int
  , logType :: !Int
  , printBuildTrace :: !Bool
  , clientUser :: !(Maybe (Word32, Word32))
  -- ^ The user and group of a client on this machine, when the system tells.
  , namedUser :: !(Maybe ByteString)
  -- ^ The user which a client without that names in its options.
  } deriving (Eq, Show)

defaultSettings :: Bool -> Bool -> Settings
defaultSettings isTrusted isRemote = Settings Map.empty isTrusted isRemote False False 1 0 0 False Nothing Nothing

setSetting :: ByteString -> ByteString -> Settings -> Settings
setSetting key value settings = settings { values = Map.insert key value (values settings) }

setting :: ByteString -> ByteString -> Settings -> ByteString
setting key fallback settings = Map.findWithDefault fallback key (values settings)

settingBool :: ByteString -> Bool -> Settings -> Bool
settingBool key fallback settings = case setting key (if fallback then "true" else "false") settings of
  "true" -> True
  "false" -> False
  _ -> fallback

settingInt :: ByteString -> Int -> Settings -> Int
settingInt key fallback settings = case reads (C.unpack (setting key (C.pack (show fallback)) settings)) of
  [(number, "")] -> number
  _ -> fallback

-- | Whether newly registered store paths are deduplicated immediately, as
-- C++ LocalStore::optimisePath does only when autoOptimiseStore is set.  The
-- daemon defaults that setting on and --disable-deduplication turns it off;
-- clients likewise use build-deduplicate.  Whole-store optimisation remains
-- an explicit operation.
deduplicateOnRegistration :: Settings -> Bool
deduplicateOnRegistration settings =
  settingBool "build-deduplicate" True settings
    && settingBool "auto-optimise-store" True settings

-- | Apply the fields of wopSetOptions.  The first argument is the word the
-- client sent as its version in the greeting: its minor version says which
-- fields there are, and its goonix level whether the client has the setting
-- of goonix (Wire.hs).
applySetOptions :: Word32 -> [ByteString] -> Settings -> Either String Settings
applySetOptions clientVersion fields initial = do
  (keepFailedValue, rest1) <- takeField fields
  (keepGoingValue, rest2) <- takeField rest1
  (fallbackValue, rest3) <- takeField rest2
  (verbosityValue, rest4) <- takeField rest3
  (afterOldJobs, rest5) <- if minor < 0x61 then takeFields 2 rest4 else Right ([], rest4)
  (buildHook, rest6) <- if minor >= 2 then takeField rest5 else Right ("0", rest5)
  (buildVerbosityValue, rest7) <- if minor >= 4 then takeField rest6 else Right ("0", rest6)
  (logTypeValue, rest8) <- if minor >= 4 then takeField rest7 else Right ("0", rest7)
  (traceValue, rest9) <- if minor >= 4 then takeField rest8 else Right ("0", rest8)
  (cores, rest10) <- if minor >= 6 && minor < 0x61 then takeField rest9 else Right ("0", rest9)
  (useSubstitutes, rest11) <- if minor >= 10 then takeField rest10 else Right ("0", rest10)
  pairs <- if minor >= 12 then readPairs rest11 else Right []
  let settings0 = initial
        { keepFailed = not (remote initial) && keepFailedValue /= zero
        , keepGoing = keepGoingValue /= zero
        , verbosity = intValue verbosityValue
        , buildVerbosity = intValue buildVerbosityValue
        , logType = intValue logTypeValue
        , printBuildTrace = traceValue /= zero
        }
      settings1 = setSetting "build-fallback" (if fallbackValue == zero then "false" else "true") settings0
      settings2 = if minor < 0x61 then applyNumberPairs ["build-max-jobs", "build-max-silent-time"] afterOldJobs settings1 else settings1
      settings3 = if minor >= 6 && minor < 0x61 then applyNumberPairs ["build-cores"] [cores] settings2 else settings2
      settings4 = if minor >= 10 && settingBool "build-use-substitutes" True settings3
        then setSetting "build-use-substitutes" (if useSubstitutes == zero then "false" else "true") settings3 else settings3
      settings5 = if minor >= 2
        then setSetting "build-use-build-hook" (if buildHook == zero then "false" else "true") settings4
        else settings4
  pure (foldl applyPair settings5 pairs)
  where
    minor = clientVersion .&. 0xff
    zero = B.replicate 8 0
    intValue = littleInt
    applyPair settings (key, value)
      | key `elem` ["build-timeout", "build-max-silent-time", "build-max-log-size", "build-max-jobs", "build-cores", "build-repeat", "multiplexed-build-output"] = setSetting key value settings
      -- goonix: any client may make its own builds stricter with this one
      -- (C++ nix-daemon.cc), if it gave the signal.  Without the signal the
      -- name is handled as upstream handles a name it does not list.
      | key == "goonix-deep-scan" && goonixPeerLevel clientVersion >= goonixSettingsLevel = setSetting key value settings
      | key == "user-name" = if clientUser settings == Nothing then settings { namedUser = Just value } else settings
      | trusted settings = setSetting key value settings
      | otherwise = setSetting ("untrusted-" <> key) value settings

applyNumberPairs :: [ByteString] -> [ByteString] -> Settings -> Settings
applyNumberPairs keys numbers settings = foldl apply settings (zip keys numbers)
  where
    -- Older clients send these as integers before the string overrides.
    apply s (key, value) = setSetting key (C.pack (show (littleInt value))) s

substituteURLs :: Settings -> [ByteString]
substituteURLs settings
  | not (settingBool "build-use-substitutes" False settings) = []
  | B.null override = C.words (setting "substitute-urls" "" settings)
  | otherwise = C.words override
  where
    override = setting "untrusted-substitute-urls" "" settings

takeField :: [ByteString] -> Either String (ByteString, [ByteString])
takeField [] = Left "truncated set-options"
takeField (x:xs) = Right (x, xs)

takeFields :: Int -> [ByteString] -> Either String ([ByteString], [ByteString])
takeFields count fields
  | length fields < count = Left "truncated set-options"
  | otherwise = Right (splitAt count fields)

readPairs :: [ByteString] -> Either String [(ByteString, ByteString)]
readPairs [] = Left "missing option-pair count"
readPairs (countBytes:rest) = go (littleInt countBytes) rest
  where
    go 0 fields | null fields = Right []
                | otherwise = Left "trailing set-options fields"
    go n fields = do
      (key, rest1) <- takeField fields
      (value, rest2) <- takeField rest1
      ((key, value) :) <$> go (n - 1) rest2

littleInt :: ByteString -> Int
littleInt bytes = sum [fromIntegral (B.index bytes i) * (256 ^ i) | i <- [0 .. min 7 (B.length bytes - 1)]]

data DaemonOptions = DaemonOptions
  { listenOptions :: ![ByteString]
  , settings :: !Settings
  , debug :: !Bool
  } deriving (Eq, Show)

defaultDaemonOptions :: DaemonOptions
defaultDaemonOptions = DaemonOptions []
  (setSetting "substitute-urls" (C.pack Config.defaultSubstituteUrls)
    (setSetting "build-use-substitutes" "true" (defaultSettings True False))) False

-- | What the command line asks the daemon to do.
data DaemonAction
  = RunDaemon DaemonOptions
  | ShowHelp
  | ShowUsage
  | ShowVersion
  deriving (Eq, Show)

-- | A refused command line.  C++ guix-daemon parses its command line with
-- argp: what argp refuses (an unknown or ambiguous option, a missing or
-- unexpected argument, a non-option argument) ends it with status 64
-- (EX_USAGE); a value that parse_opt or the settings refuse ends it with
-- status 1.
data OptionError
  = UsageError String
  | ValueError String
  deriving (Eq, Show)

data Argument = NoArgument | RequiredArgument | OptionalArgument
  deriving (Eq, Show)

-- | An option of the C++ table (nix/nix-daemon/guix-daemon.cc, `options'),
-- hidden and alias entries included, or one that argp adds (--help, --usage,
-- --version).  Entries with one key are one option, as argp gives the
-- aliases one key.
data OptionSpec = OptionSpec
  { optionName :: !ByteString
  , optionKey :: !ByteString
  , optionArgument :: !Argument
  }

optionTable :: [OptionSpec]
optionTable =
  [ OptionSpec "system" "system" RequiredArgument
  , OptionSpec "cores" "cores" RequiredArgument
  , OptionSpec "max-jobs" "max-jobs" RequiredArgument
  , OptionSpec "timeout" "timeout" RequiredArgument
  , OptionSpec "max-silent-time" "max-silent-time" RequiredArgument
  , OptionSpec "disable-chroot" "disable-chroot" NoArgument
  , OptionSpec "chroot-directory" "chroot-directory" RequiredArgument
  , OptionSpec "build-users-group" "build-users-group" RequiredArgument
  , OptionSpec "no-substitutes" "no-substitutes" NoArgument
  , OptionSpec "substitute-urls" "substitute-urls" RequiredArgument
  , OptionSpec "no-offload" "no-offload" NoArgument
  , OptionSpec "no-build-hook" "no-offload" NoArgument
  , OptionSpec "cache-failures" "cache-failures" NoArgument
  , OptionSpec "rounds" "rounds" RequiredArgument
  , OptionSpec "lose-logs" "lose-logs" NoArgument
  , OptionSpec "disable-log-compression" "disable-log-compression" NoArgument
  , OptionSpec "log-compression" "log-compression" RequiredArgument
  , OptionSpec "discover" "discover" OptionalArgument
  , OptionSpec "disable-deduplication" "disable-deduplication" NoArgument
  , OptionSpec "disable-store-optimization" "disable-deduplication" NoArgument
  , OptionSpec "impersonate-linux-2.6" "impersonate-linux-2.6" NoArgument
  , OptionSpec "gc-keep-outputs" "gc-keep-outputs" OptionalArgument
  , OptionSpec "gc-keep-derivations" "gc-keep-derivations" OptionalArgument
  , OptionSpec "listen" "listen" RequiredArgument
  , OptionSpec "debug" "debug" NoArgument
  , OptionSpec "isolate-host-loopback" "isolate-host-loopback" NoArgument
  , OptionSpec "allow-aslr" "allow-aslr" NoArgument
  , OptionSpec "help" "help" NoArgument
  , OptionSpec "usage" "usage" NoArgument
  , OptionSpec "version" "version" NoArgument
  ]

-- | The short options of the table and of argp: -c, -M, -? and -V.
shortOptions :: [(Char, ByteString)]
shortOptions = [('c', "cores"), ('M', "max-jobs"), ('?', "help"), ('V', "version")]

specOf :: ByteString -> OptionSpec
specOf key = case [spec | spec <- optionTable, optionKey spec == key] of
  spec:_ -> spec
  [] -> OptionSpec key key NoArgument

-- | The command line, as argp parses it with GNU getopt_long: a long option
-- with a required argument takes it as --NAME=VALUE or as the next argument,
-- one with an optional argument only as --NAME=VALUE, and one without an
-- argument refuses --NAME=VALUE; an unambiguous abbreviation of a long
-- option names it; a short option takes its argument attached or as the
-- next argument, and flags may be grouped.  Options are applied in order,
-- so --help, --usage and --version act when they are reached; non-option
-- arguments, which C++ does not take, are refused after the options, and
-- "--" ends the options.
parseDaemonOptions :: [ByteString] -> Either OptionError DaemonAction
parseDaemonOptions = go defaultDaemonOptions []
  where
    go options positional [] = finish options positional
    go options positional ("--":rest) = finish options (positional ++ rest)
    go options positional (arg:rest)
      | Just body <- B.stripPrefix "--" arg = long options positional arg body rest
      | Just cluster <- B.stripPrefix "-" arg, not (B.null cluster) = short options positional cluster rest
      | otherwise = go options (positional ++ [arg]) rest

    finish options [] = Right (RunDaemon options)
    finish _ (arg:_) = Left (UsageError ("too many arguments: " ++ C.unpack arg))

    long options positional arg body rest =
      let (name, value) = case C.elemIndex '=' body of
            Just index -> (B.take index body, Just (B.drop (index + 1) body))
            Nothing -> (body, Nothing)
      in case lookupLong arg name of
        Left failure -> Left failure
        Right spec -> case (optionArgument spec, value) of
          (NoArgument, Just _) ->
            Left (UsageError ("option '--" ++ C.unpack (optionName spec) ++ "' doesn't allow an argument"))
          (RequiredArgument, Nothing) -> case rest of
            next:more -> continue positional (apply options (optionKey spec) (Just next)) more
            [] -> Left (UsageError ("option '--" ++ C.unpack (optionName spec) ++ "' requires an argument"))
          _ -> continue positional (apply options (optionKey spec) value) rest

    short options positional cluster rest = case C.uncons cluster of
      Nothing -> go options positional rest
      Just (letter, more) -> case lookup letter shortOptions of
        Nothing -> Left (UsageError ("invalid option -- '" ++ [letter] ++ "'"))
        Just key
          | optionArgument (specOf key) == RequiredArgument ->
              if not (B.null more)
                then continue positional (apply options key (Just more)) rest
                else case rest of
                  next:others -> continue positional (apply options key (Just next)) others
                  [] -> Left (UsageError ("option requires an argument -- '" ++ [letter] ++ "'"))
          | otherwise -> case apply options key Nothing of
              Left failure -> Left failure
              Right (Left action) -> Right action
              Right (Right options') -> short options' positional more rest

    continue positional result rest = case result of
      Left failure -> Left failure
      Right (Left action) -> Right action
      Right (Right options') -> go options' positional rest

    -- getopt_long: an exact name, or else the one option that the name
    -- abbreviates (several names of one option are one).
    lookupLong arg name = case [spec | spec <- optionTable, optionName spec == name] of
      spec:_ -> Right spec
      [] -> case [spec | spec <- optionTable, name `B.isPrefixOf` optionName spec] of
        [] -> Left (UsageError ("unrecognized option '" ++ C.unpack arg ++ "'"))
        candidates@(spec:_)
          | all ((== optionKey spec) . optionKey) candidates -> Right spec
          | otherwise -> Left (UsageError ("option '--" ++ C.unpack name ++ "' is ambiguous; possibilities:"
              ++ concatMap (\candidate -> " '--" ++ C.unpack (optionName candidate) ++ "'") candidates))

    -- C++ parse_opt.
    apply :: DaemonOptions -> ByteString -> Maybe ByteString -> Either OptionError (Either DaemonAction DaemonOptions)
    apply options key value = case key of
      "help" -> Right (Left ShowHelp)
      "usage" -> Right (Left ShowUsage)
      "version" -> Right (Left ShowVersion)
      "system" -> set "system" argument
      "cores" -> integer "build-cores"
      "max-jobs" -> integer "build-max-jobs"
      "timeout" -> integer "build-timeout"
      "max-silent-time" -> integer "build-max-silent-time"
      "disable-chroot" -> set "build-use-sandbox" "false"
      "chroot-directory" ->
        let current = setting "build-extra-chroot-dirs" "" (settings options)
        in set "build-extra-chroot-dirs" (if B.null current then argument else current <> " " <> argument)
      "build-users-group" -> set "build-users-group" argument
      "no-substitutes" -> set "build-use-substitutes" "false"
      "substitute-urls" -> set "substitute-urls" argument
      "no-offload" -> set "build-use-build-hook" "false"
      "cache-failures" -> set "build-cache-failures" "true"
      "rounds" -> case parseRounds argument of
        Just rounds -> set "build-repeat" (C.pack (show (max 0 (rounds - 1))))
        Nothing -> Left (ValueError (C.unpack argument ++ ": invalid number of rounds"))
      "lose-logs" -> set "build-keep-logs" "false"
      "disable-log-compression" -> set "build-log-compression" "none"
      "log-compression"
        | argument `elem` ["none", "gzip", "bzip2"] -> set "build-log-compression" argument
        | otherwise -> Left (ValueError (C.unpack argument ++ ": unknown compression type"))
      "discover" -> boolean "build-discover"
      "disable-deduplication" -> set "build-deduplicate" "false"
      "impersonate-linux-2.6" -> set "build-impersonate-linux-26" "true"
      "gc-keep-outputs" -> boolean "gc-keep-outputs"
      "gc-keep-derivations" -> boolean "gc-keep-derivations"
      "listen" -> Right (Right options { listenOptions = listenOptions options ++ [argument] })
      "debug" -> Right (Right options { debug = True })
      "isolate-host-loopback" -> set "build-isolate-host-loopback" "true"
      "allow-aslr" -> set "build-allow-aslr" "true"
      _ -> Left (UsageError ("unrecognized option '--" ++ C.unpack key ++ "'"))
      where
        argument = maybe "" id value
        set name setValue = Right (Right options { settings = setSetting name setValue (settings options) })
        -- C++ stores the text and refuses it when the settings are read
        -- (string2Int, an istream extraction that must use all of it).
        integer name = case parseInteger argument of
          Just number -> set name (C.pack (show number))
          Nothing -> Left (ValueError ("configuration setting `" ++ C.unpack name ++ "' should have an integer value"))
        -- C++ string_to_bool: no argument is true, then "yes" or "no" in
        -- any case.
        boolean name = case C.map toLower <$> value of
          Nothing -> set name "true"
          Just "yes" -> set name "true"
          Just "no" -> set name "false"
          Just _ -> Left (ValueError ("'" ++ C.unpack argument ++ "': invalid Boolean value"))

-- | An istream extraction of an integer that uses the whole text: blanks
-- first, a sign, then digits.
parseInteger :: ByteString -> Maybe Integer
parseInteger text =
  let body = C.dropWhile isSpace text
      (sign, digits) = case C.uncons body of
        Just ('-', more) -> (negate, more)
        Just ('+', more) -> (id, more)
        _ -> (id, body)
  in if not (B.null digits) && C.all isDigit digits
       then Just (sign (read (C.unpack digits)))
       else Nothing

-- | C++ strtoul, which must use the whole text: blanks, a sign, digits, or
-- nothing at all (0).  C++ then stores the count less one, which for 0 or a
-- negative count wraps around and fails every build that reads it; here
-- such a count builds once (daemon/DIFFERENCES.md).
parseRounds :: ByteString -> Maybe Integer
parseRounds text
  | B.null text = Just 0
  | otherwise = parseInteger text
