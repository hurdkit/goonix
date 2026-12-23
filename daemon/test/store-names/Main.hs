{-# LANGUAGE GHC2024 #-}
{-# LANGUAGE OverloadedStrings #-}
-- | Registration makes no store path from a name that is not a store name,
-- whichever name of a derivation it is.  By daemon/test/store-names.sh.
module Main (main) where

import Control.Exception (SomeException, displayException, try)
import Control.Monad (forM_, unless)
import Data.ByteString (ByteString)
import qualified Data.ByteString as B
import qualified Data.ByteString.Char8 as C
import Data.IORef (IORef, newIORef, readIORef, modifyIORef')
import Data.List (isInfixOf)
import qualified Data.Map.Strict as Map
import System.Directory (createDirectoryIfMissing)
import System.Environment (getArgs)
import System.Exit (die)
import System.IO (hPutStrLn, stderr)
import qualified System.Posix.Files.ByteString as Files

import Goonix.Store.Base32 (encodeBase16, encodeBase32)
import Goonix.Store.Derivation (derivationOutputPaths, parseDerivation)
import Goonix.Store.Files (withTempRootFile)
import Goonix.Store.Hash (compressHash, sha256)
import Goonix.Store.Nar (hashNarSize)
import Goonix.Store.ReadOnly (Store, isValidPath, openStore)
import Goonix.Store.Settings (defaultSettings)
import Goonix.Store.Writing (addTextToStore, registerPath)

refused :: IORef Int -> String -> String -> IO a -> IO ()
refused failures name message action = do
  result <- try action
  case result of
    Left e | message `isInfixOf` displayException (e :: SomeException) -> pure ()
    Left e -> failure (": " ++ displayException e)
    Right _ -> failure ": accepted"
  where
    failure how = do
      hPutStrLn stderr ("FAIL " ++ name ++ how)
      modifyIORef' failures (+ 1)

main :: IO ()
main = do
  [directory] <- getArgs
  let storeDir = C.pack directory <> "/store"
      stateDir = C.pack directory <> "/state"
  createDirectoryIfMissing True (C.unpack storeDir <> "/.links")
  createDirectoryIfMissing True (C.unpack stateDir)
  Files.setFileMode storeDir 0o755
  failures <- newIORef (0 :: Int)
  store <- openStore storeDir (C.unpack (stateDir <> "/db.sqlite")) stateDir
  withTempRootFile (stateDir <> "/temproots") (stateDir <> "/gc.lock") $ \roots -> do
    let settings = defaultSettings False True
        -- An output name, in an ordinary derivation: its path is what
        -- registration computes, or any path where it computes none.
        inputAddressed output = do
          let text path = derivation [output, path, "", ""] [(output, path)]
              placeholder = storeDir <> "/x"
              computed = do
                drv <- parseDerivation (text placeholder)
                derivationOutputPaths storeDir (storeDir <> "/" <> B.replicate 32 97 <> "-probe.drv") drv
                  (const (Left "no inputs"))
          text (either (const placeholder) (Map.findWithDefault placeholder output) computed)
    forM_ ["a@", "a/b"] $ \output ->
      refused failures ("output name " ++ C.unpack output) "invalid character" $
        addTextToStore settings roots store "probe.drv" (inputAddressed output) []

    -- A fixed output of a content-addressed derivation is named by the same
    -- rule, and its path does not depend on the derivation.
    let digest = sha256 "content"
        fixed name = storePath storeDir "output:out"
          (sha256 ("fixed:out:sha256:" <> encodeBase16 digest <> ":")) name
        output = "a/b"
        path = fixed ("probe-" <> output)
    refused failures "fixed output name of an addressed derivation" "invalid character" $
      addTextToStore settings roots store "probe.drv"
        (derivation [output, path, "sha256", encodeBase16 digest] [(output, path), ("goonixAddressing", "content")]) []

    -- The name of a derivation that arrives as a path, as an imported or a
    -- substituted one does.
    let drvPath = storeDir <> "/" <> B.replicate 32 97 <> "-bad@name.drv"
        text out = derivation ["out", out, "", ""] [("out", out)]
        outPath = either (const (storeDir <> "/x")) (Map.findWithDefault "" "out") $ do
          drv <- parseDerivation (text (storeDir <> "/x"))
          derivationOutputPaths storeDir drvPath drv (const (Left "no inputs"))
    B.writeFile (C.unpack drvPath) (text outPath)
    (hash, size) <- hashNarSize drvPath
    refused failures "name of a derivation registered by its path" "invalid character" $
      registerPath store drvPath hash size [] ""
    valid <- isValidPath store drvPath
    unless (not valid) $ do
      hPutStrLn stderr "FAIL the refused derivation is registered"
      modifyIORef' failures (+ 1)

  count <- readIORef failures
  unless (count == 0) $ die (show count ++ " failures")
  -- Said at the end, so that a run which ends early is not taken for a pass.
  putStrLn "store names: PASS"

-- | A derivation with one output, no inputs, and the given environment.
derivation :: [ByteString] -> [(ByteString, ByteString)] -> ByteString
derivation output environment =
  "Derive([(" <> B.intercalate "," (map quote output) <> ")],[],[],\"sys\",\"/bin/sh\",[],["
    <> B.intercalate "," ["(" <> quote name <> "," <> quote value <> ")" | (name, value) <- environment]
    <> "])"
  where
    quote value = "\"" <> value <> "\""

-- | C++ makeStorePath without its name check, to name a path that the check
-- refuses to make.
storePath :: ByteString -> ByteString -> ByteString -> ByteString -> ByteString
storePath store kind hash name =
  let input = kind <> ":sha256:" <> encodeBase16 hash <> ":" <> store <> ":" <> name
  in store <> "/" <> encodeBase32 (compressHash 20 (sha256 input)) <> "-" <> name
