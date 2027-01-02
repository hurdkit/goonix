{-# LANGUAGE CPP #-}
{-# LANGUAGE GHC2024 #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE StrictData #-}

-- The engine interprets Goonix.Build.Scheduler.  Pure step calls choose all
-- starts and failures; IO threads only execute jobs and report their events.
module Goonix.Build.Engine
  ( BuildMode (..)
  , buildThings
  , buildThingsWithTrace
  , buildThingsWithConfig
  , buildThingsWithCancel
  , ensureStorePath
  , repairBySubstitute
  , BuildTrace (..)
  , Held (..)
    -- * Builder-log copying (exported for test/copylog-cancel.hs)
  , copyLog
  , openLog
  , closeLog
    -- * Platform contract (exported for test/platform-contract.hs)
  , daemonSystem
  , canBuildLocally
  , willBuildLocally
  , sameOperatingSystemKernel
  ) where

import Goonix.Build.CaDecision

import Control.Concurrent (forkIO, threadDelay, killThread)
import Control.Concurrent.MVar (modifyMVar, newEmptyMVar, newMVar, putMVar, takeMVar, withMVar)
import Control.Concurrent.STM (STM, atomically, newEmptyTMVarIO, orElse, putTMVar, readTMVar, registerDelay, takeTMVar)
import Data.IORef (IORef, newIORef, readIORef, writeIORef, atomicWriteIORef, atomicModifyIORef')
import Data.Time.Clock.POSIX (POSIXTime)
import Control.Exception (Exception (displayException), IOException, SomeAsyncException, SomeException, bracket, catch, finally, fromException, mask, mask_, onException, throwIO, try, uninterruptibleMask_)
import Control.Concurrent.MVar (MVar)
import Control.Monad (filterM, foldM, forM, forM_, forever, unless, when)
import Data.Bits ((.&.), (.|.))
import Data.Time.Clock.POSIX (getPOSIXTime)
import Data.ByteString (ByteString)
import qualified Data.ByteString as B
import qualified Data.ByteString.Char8 as C
import qualified Data.Map.Strict as Map
import qualified Data.Set as Set
import Data.Word (Word32)
import Goonix.Store.Base32 (decodeBase16, decodeBase32, encodeBase16, encodeBase32)
import Goonix.Store.Derivation
import Goonix.Store.Files
import Goonix.Store.Hash
import Goonix.Store.Nar (hashNar, hashNarWithAlgorithm, narSize)
import Goonix.Store.Archive (rewriteNarPaths)
import Goonix.Store.Open (pathExists, readPlainFile)
import qualified Goonix.Store.Plain as Plain
import Goonix.Store.Path (storePathToName, validateStoreName)
import Goonix.Failure (Rejection (..), failureText, logLine, ownFailure, reject)
import Goonix.Store.ReadOnly
import Goonix.Store.References (scanReferences)
import Goonix.Store.Settings
import Goonix.Store.Config (ServerConfig, configGuixProgram, configBuildUsers, configSharedScheduler, configTicket, configStore, configDatabase, configStateDirectory)
import Goonix.Store.GuixProgram (guixProgram, canonPath)
import qualified Goonix.Config as Config
import Goonix.Store.Substitute (SubstitutableInfo, substitutableInfos, substitutePath, packSettings)
import Goonix.Store.Writing
import System.Posix.ByteString (RawFilePath)
import qualified System.Posix.Directory.ByteString as Dir
import qualified System.Posix.Files.ByteString as Files
import System.Exit (ExitCode (ExitSuccess, ExitFailure))
import System.IO (Handle, hClose, hFlush, hIsEOF, hSetBinaryMode, hWaitForInput)
import System.Process (CreateProcess (..), CmdSpec (..), StdStream (..), createProcess, getPid, proc, waitForProcess)
import System.IO.Unsafe (unsafePerformIO)
import System.Posix.Files (fileGroup)
import System.Posix.Process (getProcessID, ProcessStatus (Exited, Terminated, Stopped))
import System.Posix.Signals (sigKILL, signalProcessGroup)
import System.Posix.IO.ByteString (fdToHandle)
import System.Posix.User (getEffectiveGroupID, getEffectiveUserID)
import qualified System.Posix.Unistd as Unistd
import System.FilePath (takeDirectory)
import System.Directory (findExecutable)
import System.IO.Error (isDoesNotExistError, isEOFError)
import GHC.IO.Exception (IOErrorType (IllegalOperation), ioe_type, ioe_errno, ioe_description)
import Foreign.C.Error (Errno (..), ePIPE, getErrno, throwErrnoIfMinus1_)
import Data.List (intercalate, isInfixOf)
import Data.Maybe (fromMaybe, isJust, isNothing)
import Data.Word (Word8, Word64)
import System.Posix.Types (Fd (..), CPid (..), CUid (..), CGid (..), FileMode)
import Foreign.C.String (CString, peekCString, withCString)
import Foreign.C.Types (CInt (..), CSize (..))
import Foreign.Marshal.Alloc (alloca, allocaBytes)
import Foreign.Marshal.Array (withArray, withArray0)
import Foreign.Marshal.Utils (withMany)
import Foreign.Ptr (Ptr, castPtr, nullPtr)
import Foreign.Storable (peek, pokeByteOff)
import Goonix.Build.Sandbox
import Goonix.Build.Runtime (GoalFailure (..), JobSpec (..), Outcome (..), runScheduled, runScheduledWithCancel, runScheduledReporting)
import Goonix.Build.Graph (runGraphLookup)
import Goonix.Build.Scheduler (JobKind (..))
import Goonix.Build.AtExit (withAtExit)
import Goonix.Build.Leftovers (planFile, removeSandbox, sandboxName)
import Goonix.Build.Shared (Pool (..), Ticket, dropTicket, newTicket, noBuildSlots, withGoal, withLimits, withSlot)
import Goonix.Build.Offload
import Goonix.Build.Wait (waitEndedNonBlocking, waitProcessStatusNonBlocking)
import Goonix.Build.Users (BuildUser (..), UserPool, beginUser, endProcessGroupSaying, killUser, killUserSaying, loadUserPool, withBuildUser)
import Goonix.Build.Seccomp (nativeArchitecture, slirpSeccompFilter)
import System.Environment (getEnvironment, getExecutablePath, lookupEnv)
import System.Posix.Env.ByteString (getEnv)
-- goonix: content addressing (HS-11).
import Goonix.Store.Ca (isReservedStorePath, goonixAddressed, resolvedDerivation, addressingOf, Addressing (..), tokenPath, selfToken)
import Goonix.Store.DeepScan (checkDeepOutput)
import Goonix.Store.CaBuild (resolveDerivation, checkInputAddressedPolicy, contentOutputOrder, finaliseContentOutput, Finalised (..), removeGoonixEnvironment, materialiseGoonixFiles, checkResolvedDerivation, isStorePathStrict)
import Goonix.Store.CaStore (derivationFromPath, chosenOutputForCurrentGraph, realisedOutputPath, Selection (..), selectGoonixOutput, selectGoonixOutputs, writeResolvedDerivation, recordGoonixOutput, recordBuild, resolvedHashOf, initCaRecords)
import Goonix.Store.Records (BuildRecord (..), chosenOutput, chooseOutput, allChoices, queryRecordsByResolved)

data BuildMode = Normal | Repair | Check deriving (Eq, Show)
data BuildTrace = BuildTrace
  { traceStarted :: ByteString -> ByteString -> ByteString -> Int -> IO ()
  , traceSucceeded :: ByteString -> IO ()
  , traceFailed :: ByteString -> String -> IO ()
  , traceError :: ByteString -> IO ()
  -- ^ A line of the daemon's own for the client (C++ printMsg at lvlError),
  -- sent whatever the client asked of the build's output and traces.
  , traceOutput :: ByteString -> IO ()
  , traceNotice :: ByteString -> IO ()
  -- ^ A line of the daemon's own that the client gets whatever its
  -- verbosity, as with C++ printMsg at lvlError.
  , traceHashMismatch :: ByteString -> ByteString -> ByteString -> ByteString -> IO ()
  -- ^ PATH ALGORITHM EXPECTED ACTUAL of a fixed output that a build made
  -- with another hash than the declared one.
  , traceHolding :: forall a. Held -> IO a -> IO a
  -- ^ Run an action while the client's session is on record as holding
  -- something for it.  The C++ daemon needs no such record: each of its
  -- sessions is a process, whose open lock files and child processes anyone
  -- can read in /proc, and that is where `guix processes' reads them.  The
  -- sessions of one process cannot be told apart there.
  }

-- | What a session holds while the engine works for it: the lock file of an
-- output it builds or substitutes, from before it waits for the lock until
-- it has let go of it, as the file is open in a C++ session process all that
-- time; or a builder, or the offload hook that builds in its place, by PID.
data Held = HeldLock ByteString | HeldChild Int
  deriving (Eq, Ord, Show)

-- | A trace for work that no client's session answers for.
holdingNothing :: Held -> IO a -> IO a
holdingNothing _ action = action

buildThingsWithTrace :: Fd -> Store -> Settings -> BuildTrace -> [ByteString] -> BuildMode -> IO ()
buildThingsWithTrace rootFd store settings trace things mode =
  buildThingsInternal Nothing rootFd store settings trace Nothing things mode neverCancelled

buildThingsWithConfig :: ServerConfig -> Fd -> Store -> Settings -> BuildTrace -> [ByteString] -> BuildMode -> IO ()
buildThingsWithConfig config rootFd store settings trace things mode =
  buildThingsWithCancel config rootFd store settings trace things mode neverCancelled

-- | The cancel action of a build that nobody cancels.  The runtime cancels a
-- build when its cancel action returns, so this one never does.
neverCancelled :: IO ()
neverCancelled = forever (threadDelay maxBound)

buildThingsWithCancel :: ServerConfig -> Fd -> Store -> Settings -> BuildTrace -> [ByteString] -> BuildMode -> IO () -> IO ()
buildThingsWithCancel config rootFd store settings trace things mode cancel = do
  program <- if settingBool "build-use-build-hook" True settings then offloadProgram config else pure Nothing
  pool <- forM program $ \path -> do
    hook <- newIORef (HookSlot Nothing)
    pure (hook, path)
  bracket (pure pool) (mapM_ closeHooks) $ \hooks ->
    buildThingsInternal (Just config) rootFd store settings trace hooks things mode cancel

downloadJobId :: ByteString -> ByteString
downloadJobId path = path <> "\0download"

-- | The job of a second substitution goal for an output, once the inputs of
-- its derivation are realised (C++ retrySubstitution).
retryDownloadJobId :: ByteString -> ByteString
retryDownloadJobId path = path <> "\0retry\0download"

-- | How a substitution goal ended, as C++ Goal::ExitCode of a
-- SubstitutionGoal: ecSuccess, ecNoSubstituters, ecIncompleteClosure and
-- ecFailed.
data Substitution = SubstitutionSucceeded | NoSubstituters | IncompleteClosure | SubstitutionFailed
  deriving (Eq, Show)

-- | Where the goal of an input-addressed derivation is in C++'s sequence
-- haveDerivation, outputsSubstituted, inputsRealised: it waits for the
-- substitution goals of its invalid outputs, then for its inputs (True: and
-- tries the outputs' substitution once more after them, as after an
-- incomplete closure), then for the second substitution goals.
data OutputGoals = OutputsUntried | OutputsWaited | InputsWaited Bool | OutputsRetried
  | ClosureWaited [ByteString]
  deriving (Eq, Show)

type Dependency = (ByteString, Set.Set ByteString, JobKind)

-- | The build hooks of one request: one which declined is kept for the next
-- offer, as C++ keeps @worker.hook@.  Unlike there, goals offer at the same
-- time, each with a hook of its own, and a goal which other clients wait for
-- may still hold one when the request has ended.
data HookSlot = HookSlot (Maybe Hook) | HooksClosed

type HookPool = (IORef HookSlot, ByteString)

buildThingsInternal config rootFd store settings trace hook things mode cancel = do
  let userPool = config >>= configBuildUsers
  -- How each substitution goal of this request ended, by path.
  substitutions <- newIORef Map.empty
  -- C++ gives only the top-level goals the caller's build mode; the inputs of a
  -- derivation are built in normal mode unless the caller is repairing
  -- (DerivationGoal::haveDerivation).  A valid input in normal mode is done at
  -- once, so --check of a derivation rebuilds that derivation and nothing else.
  -- Passing the caller's mode to every job would rebuild valid inputs in check
  -- mode with redirected outputs (re-downloading fixed-output inputs, rebuilding
  -- the whole input closure), which C++ never does.
  let inputMode = if mode == Repair then Repair else Normal
  -- C++ Worker::isTopGoal: only a goal the client asked for requests a graph.
  -- An input stays an input whatever outputs are wanted of it, so it is built
  -- or substituted here and never looked up in a cache on its own.
  let topGoals = Set.fromList [path | thing <- things
        , let path = B.takeWhile (/= 33) thing, ".drv" `B.isSuffixOf` path]
      topGoal path = Set.member path topGoals
  -- HS-11: graph lookups are separate jobs and hold no build slot.  Their CA
  -- dependent waits while another top goal can build, as C++ addWaitee does.
  let discover jobMode path wanted role = case role of
        GraphJob -> pure JobSpec
          { jobId = path, jobWanted = wanted, jobKind = GraphJob
          , jobRun = \_ _ _ -> do
              let actualPath = B.take (B.length path - B.length "\0graph") path
              case config of
                Just serverConfig -> runGraphLookup rootFd store settings (configGuixProgram serverConfig)
                  actualPath (C.words (setting "substitute-urls" "" settings)) (traceOutput trace)
                Nothing -> pure ()
              pure Done }
        DownloadJob -> do
          -- The substitute found and the references it waits for.
          waited <- newIORef Nothing
          pure JobSpec
            { jobId = path, jobWanted = wanted, jobKind = DownloadJob
            , jobRun = \_ _ ticket -> do
              let actualPath = B.takeWhile (/= 0) path
                  finish result = do
                    atomicModifyIORef' substitutions (\seen -> (Map.insert actualPath result seen, ()))
                    pure Done
                  substitute info = case config of
                    Just serverConfig -> do
                      substituted <- substituteWith (withTicket ticket serverConfig) store settings trace actualPath info
                      finish (if substituted then SubstitutionSucceeded else SubstitutionFailed)
                    Nothing -> finish NoSubstituters
              references <- readIORef waited
              case references of
                -- SubstitutionGoal::referencesValid: the path is given up when
                -- a reference could not be realised, with ecIncompleteClosure
                -- when that reference had no substitute or an incomplete
                -- closure itself, ecFailed otherwise.
                Just (info, missing) -> do
                  absent <- filterM (fmap not . isValidPath store) missing
                  seen <- readIORef substitutions
                  if null absent then substitute info
                    else finish (if any (\reference -> Map.lookup reference seen `elem` [Just NoSubstituters, Just IncompleteClosure]) absent
                      then IncompleteClosure else SubstitutionFailed)
                Nothing -> do
                  -- SubstitutionGoal::init: a path that is valid already is
                  -- done, and no substituter is asked about it.  The sources of
                  -- every derivation a request walks come through here.
                  alreadyValid <- isValidPath store actualPath
                  -- LocalStore::querySubstitutablePathInfos asks nothing when
                  -- substitutes are off.
                  infos <- case config of
                    Just serverConfig | not alreadyValid && settingBool "build-use-substitutes" False settings ->
                      substitutableInfos serverConfig settings (traceNotice trace) [actualPath]
                    _ -> pure []
                  case infos of
                    _ | alreadyValid -> finish SubstitutionSucceeded
                    info@(_, _, references', _, _):_ -> do
                      mapM_ (appendTempRoot rootFd) (actualPath:references')
                      -- SubstitutionGoal::tryNext: a goal for every reference
                      -- but the path itself, before the substituter runs.
                      missing <- filterM (fmap not . isValidPath store)
                        [reference | reference <- references', reference /= actualPath]
                      if null missing then substitute info else do
                        writeIORef waited (Just (info, missing))
                        pure (Need [(downloadJobId reference, Set.empty, DownloadJob) | reference <- missing])
                    [] -> finish NoSubstituters }
        BuildJob -> do
          phase <- newIORef False
          graphRequested <- newIORef False
          inputsRealised <- newIORef False
          substitutionSettled <- newIORef False
          outputGoals <- newIORef OutputsUntried
          lastWanted <- newIORef wanted
          pure JobSpec
            { jobId = path, jobWanted = wanted, jobKind = BuildJob
            , jobRun = \requested pendingInput ticket -> do
                let jobConfig = withTicket ticket <$> config
                discovered <- readIORef phase
                if discovered
                  then do
                    bytes <- readPlainFile path
                    drv <- either (throwIO . storeError) pure (parseDerivation bytes)
                    if goonixAddressed (Map.lookup "goonixAddressing" (environment drv))
                      then do
                        -- What a check fetched has to be there now.
                        when (jobMode == Check) $ do
                          (unchosen, missing) <- caCheckLacks store path drv requested
                          unless (null unchosen && null missing) $ throwIO (missingForCheck path)
                        decision <- prepareCaGoalDecision substitutionSettled path drv requested graphRequested inputsRealised
                        -- C++ goonixHaveDerivation, once the graph has settled:
                        -- an input goal of this request that is still running
                        -- may supersede the graph's provisional choice.  Join
                        -- only goals that already exist and are unresolved,
                        -- and come back here when they settle, so that
                        -- chosenOutputForCurrentGraph judges the choice against
                        -- what was built.  Nothing is created by this wait: a
                        -- new input goal or download would bypass the imported
                        -- dependent in the ordinary case.
                        graphSettled <- readIORef graphRequested
                        pendingInputs <- if waitsForExistingInputs graphSettled
                            (resolvedDerivation (Map.lookup "goonixResolved" (environment drv)))
                            (decisionAction decision)
                          then filterM pendingInput (Map.keys (inputDrvs drv)) else pure []
                        if not (null pendingInputs)
                          then pure (Need [(input, Set.empty, BuildJob) | input <- pendingInputs])
                          else case decisionAction decision of
                          CaGraph -> do
                            writeIORef graphRequested True
                            -- C++ attaches the graph as an auxiliary waitee;
                            -- the input goal still runs while it is pending.
                            pure (Need ([(input, selected, BuildJob)
                              | (input, selected) <- Map.toList (inputDrvs drv)]
                              ++ [(path <> "\0graph", Set.empty, GraphJob)]))
                          CaSubstituteOutputs -> do
                            writeIORef substitutionSettled True
                            pure (Need [(downloadJobId (C.pack output), Set.empty, DownloadJob)
                              | output <- Map.elems (decisionOutputs decision), not (null output)])
                          CaDone -> pure Done
                          CaLocalBuild -> do
                            -- C++ resolveGoonixBuild, followed by
                            -- goonixPrepareLocalBuild: a failed selected-output
                            -- fetch falls back to the logical token, never to
                            -- another substitution of the collected path.
                            resolved <- resolveDerivation (storeDirectory store) (derivationFromPath store) path drv (realisedOutputPath ForBuild store)
                            resolvedPath <- writeResolvedDerivation settings rootFd store path resolved
                            appendTempRoot rootFd resolvedPath
                            selected <- selectGoonixOutputs (selectionFor jobMode) store path resolved
                            prepared <- prepareLocalCaBuild (traceOutput trace) rootFd store jobMode path selected
                            buildPhaseWith jobConfig requested path prepared resolvedPath
                          CaBuild -> do
                            -- C++ resolveGoonixBuild stores the resolved
                            -- derivation before prepareResolvedBuild applies
                            -- normal choices or in-memory check tokens.  The
                            -- original path remains the choice key; the resolved
                            -- text path is the deriver in the permanent record.
                            resolved <- if resolvedDerivation (Map.lookup "goonixResolved" (environment drv))
                              then pure drv
                              else resolveDerivation (storeDirectory store) (derivationFromPath store) path drv (realisedOutputPath ForBuild store)
                            resolvedPath <- writeResolvedDerivation settings rootFd store path resolved
                            appendTempRoot rootFd resolvedPath
                            -- C++ resolveGoonixBuild calls selectGoonixOutputs
                            -- before prepareResolvedBuild.  Without this, R has
                            -- valid facts but no adopted choice and the resumed
                            -- unresolved goal rebuilds an already realised input.
                            selected <- selectGoonixOutputs (selectionFor jobMode) store path resolved
                            prepared <- prepareResolvedBuild (traceOutput trace) rootFd store jobMode path selected
                            -- C++ prepareResolvedBuild: a resolved derivation
                            -- whose outputs are all realised is done in normal
                            -- mode.  That is how an unresolved goal with valid
                            -- choices ends, after its inputs.
                            realised <- resolvedBuildRealised store jobMode prepared
                            if realised then pure Done
                              else buildPhaseWith jobConfig requested path prepared resolvedPath
                          CaSubstituteInputs -> do
                            -- C++ goonixRealiseInputsFirst clears wantedOutputs
                            -- before adding input waitees.  Do not restart a
                            -- completed input for a collected selected output.
                            writeIORef inputsRealised True
                            pure (Need [(input, Set.empty, BuildJob)
                              | (input, selected) <- Map.toList (inputDrvs drv)])
                      else do
                        previous <- readIORef lastWanted
                        when (not (Set.isSubsetOf requested previous)) $ do
                          writeIORef lastWanted requested
                          writeIORef outputGoals OutputsUntried
                        goals <- readIORef outputGoals
                        invalid <- filterM (fmap not . isValidPath store) (map outputPath (Map.elems
                          (if Set.null requested then outputs drv else Map.restrictKeys (outputs drv) requested)))
                        case goals of
                          ClosureWaited damaged -> do
                            repaired <- allM (pathContentsGood store) damaged
                            unless repaired $ throwIO (closureFailure path)
                            pure Done
                          OutputsUntried ->
                            buildDerivation outputGoals (discover inputMode) graphRequested
                              substitutionSettled (topGoal path) jobConfig rootFd store settings trace hook
                              jobMode requested path
                          -- C++ outputsSubstituted: done when the substitution
                          -- goals produced every output.  Otherwise the inputs
                          -- are realised first and, if a goal ended with an
                          -- incomplete closure, the outputs' substitution is
                          -- tried once more after them (retrySubstitution).
                          OutputsWaited
                            -- C++ outputsSubstituted: what a check could not
                            -- fetch it does not build.
                            | jobMode == Check -> do
                                unless (null invalid) $ throwIO (missingForCheck path)
                                writeIORef outputGoals (InputsWaited False)
                                Need <$> inputGoals store drv
                            | null invalid -> pure Done
                            | otherwise -> do
                                seen <- readIORef substitutions
                                writeIORef outputGoals (InputsWaited
                                  (any (\output -> Map.lookup output seen == Just IncompleteClosure) invalid))
                                Need <$> inputGoals store drv
                          -- C++ inputsRealised with retrySubstitution:
                          -- haveDerivation once more.  A second failure
                          -- builds, as AlreadyRetried does in later Nix; this
                          -- C++ daemon goes round again for ever.
                          InputsWaited True -> do
                            writeIORef outputGoals OutputsRetried
                            pure (if null invalid then Done
                              else Need [(retryDownloadJobId output, Set.empty, DownloadJob) | output <- invalid])
                          OutputsRetried | null invalid -> pure Done
                          _ -> buildPhase jobConfig requested
                  else do
                    -- A derivation file is itself a substitution goal, in
                    -- every build mode.  Let that goal realise its references
                    -- before reading the file (DerivationGoal::init).
                    appendTempRoot rootFd path
                    valid <- isValidPath store path
                    if valid then do
                      writeIORef phase True
                      buildDerivation outputGoals (discover inputMode) graphRequested
                        substitutionSettled (topGoal path) jobConfig rootFd store settings trace hook
                        jobMode requested path
                    else do
                      seen <- readIORef substitutions
                      if isJust config && settingBool "build-use-substitutes" False settings
                          && Map.notMember path seen
                        then pure (Need [(downloadJobId path, Set.empty, DownloadJob)])
                        else throwIO (storeError ("cannot build missing derivation `" ++ C.unpack path ++ "'")) }
          where
            -- Whether a job of this client may wait for a build slot.
            mayWait = settingInt "build-max-jobs" 1 settings > 0
            buildPhaseWith jobConfig requested original prepared resolvedPath = do
                    -- HS-12: one goal per derivation across the clients of this
                    -- daemon.  The build runs in a daemon-owned thread that owns
                    -- its temporary roots and store handle and tolerates a gone
                    -- client, so it outlives the client that started it while any
                    -- other client is still interested (and is killed when the
                    -- last leaves).  The output locks still exclude other daemons.
                    case jobConfig >>= configSharedScheduler of
                      Just shared | jobMode == Normal -> withGoal shared path mayWait (dropSlot jobConfig)
                        (daemonOwnedPrepared jobConfig userPool settings trace hook jobMode requested original prepared resolvedPath)
                      _ -> buildDerivationPrepared userPool jobConfig rootFd store settings trace hook jobMode requested original prepared resolvedPath
                    pure Done
            buildPhase jobConfig requested = do
                    -- HS-12: one goal per derivation across the clients of this
                    -- daemon.  The build runs in a daemon-owned thread that owns
                    -- its temporary roots and store handle and tolerates a gone
                    -- client, so it outlives the client that started it while any
                    -- other client is still interested (and is killed when the
                    -- last leaves).  The output locks still exclude other daemons.
                    --
                    -- Goals are shared only between NORMAL-mode requests.  A
                    -- Check or Repair request always runs its own build, as in
                    -- C++: attaching a check to a normal goal would check nothing,
                    -- and attaching a normal request to a check goal would take
                    -- "success" from a build that writes redirected paths and
                    -- registers nothing.
                    case jobConfig >>= configSharedScheduler of
                      Just shared | jobMode == Normal -> withGoal shared path mayWait (dropSlot jobConfig)
                        (daemonOwnedBuild jobConfig userPool settings trace hook jobMode requested path)
                      _ -> buildDerivationNow userPool jobConfig rootFd store settings trace hook jobMode requested path
                    pure Done
            prepareCaGoalDecision substitutionSettled originalPath drv wanted graphRequested inputsRealised = do
              let resolved = resolvedDerivation (Map.lookup "goonixResolved" (environment drv))
              prepared <- if resolved then prepareResolvedBuild (traceOutput trace) rootFd store jobMode originalPath drv else pure drv
              choices <- forM (Map.toList (outputs prepared)) $ \(name, out) -> do
                chosen <- chosenOutputForCurrentGraph (traceOutput trace) store originalPath name
                valid <- if B.null chosen then pure False else isValidPath store chosen
                pure (C.unpack name, CaOutputChoice
                  (C.unpack (if resolved && (B.null chosen || chosen /= outputPath out)
                    then B.empty else chosen)) valid (not (B.null chosen)))
              alreadyRequested <- readIORef graphRequested
              realised <- readIORef inputsRealised
              settled <- readIORef substitutionSettled
              pure (prepareCaGoal CaDecisionInput
                { decisionNormal = jobMode == Normal
                , decisionResolved = resolved
                , decisionTopGoal = topGoal originalPath
                , decisionGraphRequested = alreadyRequested
                , decisionInputsRealised = realised
                , decisionSubstitutionSettled = settled
                , decisionGraphAvailable = maybe False (const True) config
                    && settingBool "build-use-substitutes" False settings
                , decisionChoices = Map.fromList choices })
  specs <- forM things $ \thing -> do
    let (path, wanted) = case B.break (== 33) thing of
          (drv, selected) | not (B.null selected) ->
            (drv, Set.fromList (filter (not . B.null) (C.split ',' (B.drop 1 selected))))
          _ -> (thing, Set.empty)
    if ".drv" `B.isSuffixOf` path
      then discover mode path wanted BuildJob
      else discover mode (downloadJobId thing) Set.empty DownloadJob
  let maxJobs = settingInt "build-max-jobs" 1 settings
      separateDownloads = if settingBool "build-separate-download-slots" False settings
        then Just (settingInt "build-max-download-jobs" 1 settings)
        else Nothing
      shared = config >>= configSharedScheduler
  -- With no build slots (--max-jobs=0) the C++ daemon still substitutes, offers
  -- a builder to the build hook, and runs one that must run here
  -- (preferLocalBuild on this platform, or a non-Normal mode); any other is
  -- refused.  Without substitutes and the hook only the must-build-locally case
  -- is left for a derivation, so read the requested ones (the ordinary path
  -- stays untouched) and refuse at once when one of them is not such.
  -- Only a valid derivation is read: a requested path which is no valid store
  -- path is not opened.
  allMustBuildLocally <- if maxJobs /= 0 || mode /= Normal
    then pure (mode /= Normal)
    else do
      flags <- forM things $ \thing -> do
        let drvPath = B.takeWhile (/= 33) thing
        valid <- if ".drv" `B.isSuffixOf` drvPath && isStorePathStrict (storeDirectory store) drvPath
          then isValidPath store drvPath
          else pure False
        if valid
          then do
            parsed <- try (readPlainFile drvPath) :: IO (Either IOException B.ByteString)
            pure $ case parsed of
              Left _ -> False
              Right bytes -> either (const False) (willBuildLocally settings) (parseDerivation bytes)
          else pure False
      pure (not (null things) && and flags)
  -- Only a derivation can need a builder: plain store paths are substituted.
  let isDerivation thing = ".drv" `B.isSuffixOf` B.takeWhile (/= 33) thing
  when (maxJobs == 0 && separateDownloads == Nothing &&
      not (settingBool "build-use-build-hook" True settings) &&
      not (settingBool "build-use-substitutes" False settings) &&
      not allMustBuildLocally && any isDerivation things) $
    throwIO (storeError noBuildSlots)
  -- A derivation job holds one of the request's slots while it finds out what
  -- it needs, so it gets one at a zero limit; buildWithHook refuses the builder.
  let jobSlots = if maxJobs == 0 && any isDerivation things then 1 else maxJobs
  -- C++ inputsRealised.
  let dependenciesFailed path count = traceError trace
        ("cannot build derivation `" <> path <> "': " <> C.pack (show count)
         <> " dependencies couldn't be built")
  -- Do not turn the request's implicit one job into an explicit limit
  -- on other clients.  Settings include the daemon's own options.
  let jobs = if Map.member "build-max-jobs" (values settings) then Just maxJobs else Nothing
      asked = case shared of
        Just scheduler -> withLimits scheduler jobs (settingInt "build-max-download-jobs" 1 settings)
        Nothing -> id
  asked $ runScheduledReporting dependenciesFailed shared jobSlots separateDownloads (keepGoing settings) (discover inputMode) specs cancel

-- | C++ LocalStore::ensurePath: a valid path is left as it is, any other is
-- substituted, a derivation file like any other; nothing is built.  A
-- SubstitutionGoal realises the substitute's references before the path
-- itself.  Use the engine's DownloadJob rather than
-- trySubstitute, which deliberately reports an incomplete closure to callers
-- that can fall back to building.
ensureStorePath :: ServerConfig -> Fd -> Store -> Settings -> BuildTrace -> ByteString -> IO ()
ensureStorePath config rootFd store settings trace path = do
  present <- isValidPath store path
  unless present $ do
    -- By the name of its download, not of the path, which would ask for a
    -- derivation to be built.
    buildThingsWithConfig config rootFd store settings trace [downloadJobId path] Normal
    -- A DownloadJob without a substituter is not a scheduler failure: an
    -- ordinary build may realise its inputs and retry.  ensure-path has no
    -- such fallback, so preserve its protocol error when the goal left PATH
    -- invalid.
    valid <- isValidPath store path
    unless valid $ throwIO (storeError ("path `" ++ C.unpack path ++ "' does not exist and cannot be created"))

buildThings :: Fd -> Store -> Settings -> [ByteString] -> BuildMode -> IO ()
buildThings rootFd store settings things mode =
  buildThingsWithTrace rootFd store settings (BuildTrace
    { traceStarted = \_ _ _ _ -> pure ()
    , traceSucceeded = \_ -> pure ()
    , traceFailed = \_ _ -> pure ()
    , traceError = \_ -> pure ()
    , traceOutput = \_ -> pure ()
    , traceNotice = \_ -> pure ()
    , traceHashMismatch = \_ _ _ _ -> pure ()
    , traceHolding = holdingNothing
    }) things mode

buildDerivation :: IORef OutputGoals -> (ByteString -> Set.Set ByteString -> JobKind -> IO JobSpec) -> IORef Bool -> IORef Bool -> Bool -> Maybe ServerConfig -> Fd -> Store -> Settings -> BuildTrace -> Maybe HookPool -> BuildMode -> Set.Set ByteString -> ByteString -> IO (Outcome [Dependency])
buildDerivation outputGoals discover graphRequested substitutionSettled topGoal config rootFd store settings trace hook mode wanted drvPath = do
  bytes <- readPlainFile drvPath
  drv <- either (throwIO . storeError) pure (parseDerivation bytes)
  mapM_ (appendTempRoot rootFd . outputPath) (Map.elems (outputs drv))
  let unknown = Set.difference wanted (Map.keysSet (outputs drv))
  unless (Set.null unknown) $
    throwIO (storeError ("derivation `" ++ C.unpack drvPath ++ "' does not have requested output `" ++ C.unpack (Set.findMin unknown) ++ "'"))
  -- goonix: content/resolved-addressed derivations resolve against the
  -- machine's choices before they build (HS-11, C++ goonixHaveDerivation).
  if goonixAddressed (Map.lookup "goonixAddressing" (environment drv))
    then buildCaDerivation drvPath drv
    else do
      checkInputAddressedPolicy drv (loadIfValid store)
      let selectedOutputs = if Set.null wanted then outputs drv else Map.restrictKeys (outputs drv) wanted
          requestedPaths = map outputPath (Map.elems selectedOutputs)
      ready <- and <$> mapM (isValidPath store . outputPath) (Map.elems selectedOutputs)
      -- C++ haveDerivation(): AlreadyValid is terminal in normal mode. Requested
      -- input outputs can be valid even when another output of that drv is absent.
      if ready && mode == Normal
        then pure Done
        else buildDerivationMissing requestedPaths drvPath drv
  where
    -- goonix: the CA goal path.  An unresolved derivation realises ALL its
    -- inputs first (C++ goonixRealiseInputsFirst clears wantedOutputs), then
    -- resolves to a resolved derivation and re-enters the goal machinery on it.
    buildCaDerivation drvPath drv = do
      -- C++ goonixHaveDerivation, for --check: a declared output which is
      -- missing is fetched first where substitutes are allowed.
      fetch <- if mode /= Check then pure [] else do
        (unchosen, missing) <- caCheckLacks store drvPath drv wanted
        let substituting = isJust config && settingBool "build-use-substitutes" False settings
              && Map.findWithDefault "1" "allowSubstitutes" (environment drv) == "1"
        unless (null unchosen && (null missing || substituting)) $ throwIO (missingForCheck drvPath)
        pure missing
      if not (null fetch)
        then pure (Need [(downloadJobId path, Set.empty, DownloadJob) | path <- fetch])
        else buildCaPrepared drvPath drv
    buildCaPrepared drvPath drv = do
      decision <- prepareCaGoalDecision drvPath drv wanted graphRequested
      case decisionAction decision of
        CaGraph -> do
          writeIORef graphRequested True
          pure (Need [(drvPath <> "\0graph", Set.empty, GraphJob)])
        CaSubstituteOutputs -> do
          -- C++ goonixSubstitutionRequested: the goal that asked for its
          -- selected outputs is finished by them once they are valid; any
          -- other unresolved goal goes on to its inputs.
          writeIORef substitutionSettled True
          pure (Need [(downloadJobId (C.pack path), Set.empty, DownloadJob)
            | path <- Map.elems (decisionOutputs decision), not (null path)])
        CaSubstituteInputs
          | Map.null (inputDrvs drv) -> do
              resolved <- resolveDerivation (storeDirectory store) (derivationFromPath store) drvPath drv (realisedOutputPath ForBuild store)
              prepared <- prepareResolvedBuild (traceOutput trace) rootFd store mode drvPath resolved
              resolvedPath <- writeResolvedDerivation settings rootFd store drvPath resolved
              appendTempRoot rootFd resolvedPath
              -- C++ prepareResolvedBuild: a resolved derivation whose
              -- outputs are all realised is done in normal mode.
              realised <- resolvedBuildRealised store mode prepared
              unless realised $
                buildDerivationPrepared (config >>= configBuildUsers) config rootFd store settings trace hook mode wanted drvPath prepared resolvedPath
              pure Done
          | otherwise -> do
              -- C++ outputsSubstituted adds a substitution goal for every
              -- source before inputsRealised.  A source may be a symlink whose
              -- target is itself a required store reference, so register the
              -- closure before the builder reads it.
              sources <- sourceDependencies store drv
              pure (Need ([(input, outputsOf, BuildJob)
                | (input, outputsOf) <- Map.toList (inputDrvs drv)]
                ++ [(downloadJobId source, Set.empty, DownloadJob) | source <- sources]))
        CaDone -> pure Done
        CaBuild -> do
          if resolvedDerivation (Map.lookup "goonixResolved" (environment drv))
            then buildDerivationNow (config >>= configBuildUsers) config rootFd store settings trace hook mode wanted drvPath
            else do
              resolved <- resolveDerivation (storeDirectory store) (derivationFromPath store) drvPath drv (realisedOutputPath ForBuild store)
              resolvedPath <- writeResolvedDerivation settings rootFd store drvPath resolved
              appendTempRoot rootFd resolvedPath
              prepared <- prepareResolvedCaBuild drvPath resolved
              buildDerivationPrepared (config >>= configBuildUsers) config rootFd store settings trace hook mode wanted drvPath prepared resolvedPath
          pure Done

    -- prepareGoonixGoal has one decision for both unresolved and resolved
    -- derivations.  prepareResolvedBuild selects only a valid path; a record's
    -- invalid candidate is substituted before resolution, then the next pass
    -- finishes without rebuilding it.
    prepareCaGoalDecision originalPath drv wanted graphRequested = do
      let selectedOutputs = if Set.null wanted then outputs drv else Map.restrictKeys (outputs drv) wanted
          resolved = resolvedDerivation (Map.lookup "goonixResolved" (environment drv))
      prepared <- if resolved then prepareResolvedBuild (traceOutput trace) rootFd store mode originalPath drv else pure drv
      choices <- forM (Map.toList (outputs prepared)) $ \(name, out) -> do
        -- Unresolved prepareGoonixGoal uses the current choice, even before it
        -- is valid.  Resolved prepareResolvedBuild exposes only a valid choice;
        -- an invalid one remains a token until the local build fallback.
        path <- chosenOutputForCurrentGraph (traceOutput trace) store originalPath name
        valid <- if B.null path then pure False else isValidPath store path
        pure (C.unpack name, CaOutputChoice
          (C.unpack (if resolved && not valid then B.empty else path)) valid (not (B.null path)))
      alreadyRequested <- readIORef graphRequested
      pure (prepareCaGoal CaDecisionInput
        { decisionNormal = mode == Normal
        , decisionResolved = resolved
        , decisionTopGoal = topGoal
        , decisionGraphRequested = alreadyRequested
        , decisionInputsRealised = False
        , decisionSubstitutionSettled = False
        , decisionGraphAvailable = maybe False (const True) config
            && settingBool "build-use-substitutes" False settings
            && not (null (C.words (setting "substitute-urls" "" settings)))
        , decisionChoices = Map.fromList choices })
    -- C++ prepareResolvedBuild: root the choices, select each output's realised
    -- path; a check builds at the logical token, never the selected final path.
    prepareResolvedCaBuild originalPath resolved =
      prepareResolvedBuild (traceOutput trace) rootFd store mode originalPath resolved
    tokenOutputs originalPath drv' =
      let outputs' = Map.mapWithKey (\output out ->
            if not (B.null (outputHash out)) then out
            else out { outputPath = tokenPath (storeDirectory store) output
              (storePathToName (storeDirectory store) (outputPath (outputs drv' Map.! output))) }) (outputs drv')
      in syncOutputEnv (drv' { outputs = outputs' })
    syncOutputEnv drv' = drv' { environment = foldl (\env (output, out) -> Map.insert output (outputPath out) env)
                                 (environment drv') (Map.toList (outputs drv')) }
    loadIfValid store path = do
      valid <- isValidPath store path
      if not valid then pure Nothing else do
        bytes <- readPlainFile path
        pure (either (const Nothing) Just (parseDerivation bytes))
    buildDerivationMissing requestedPaths drvPath drv = do
      let good = if mode == Repair then pathContentsGood store else isValidPath store
      invalid <- filterM (fmap not . good) requestedPaths
      checkFailureCache settings store trace drvPath (Set.toAscList (Set.fromList invalid))
      -- A check of outputs that are all there has nothing to fetch.
      let allowed = settingBool "build-use-substitutes" False settings
              && Map.findWithDefault "1" "allowSubstitutes" (environment drv) == "1"
          substituting = allowed && case mode of
            Normal -> True
            Check -> not (null invalid)
            Repair -> False
      case config of
        -- C++ haveDerivation: with substitutes on, a substitution goal for
        -- every invalid output, which realises the output's missing
        -- references before it substitutes the output (the DownloadJob).  The
        -- job comes back in outputsSubstituted once they have ended.  With
        -- build-separate-download-slots, those goals have a job limit of
        -- their own; the sequence is the same.
        Just _ | substituting -> do
          writeIORef outputGoals OutputsWaited
          pure (Need [(downloadJobId path, Set.empty, DownloadJob) | path <- invalid])
        _ -> do
          -- C++ outputsSubstituted: a check compares with what is there.
          when (mode == Check && not (null invalid)) $ throwIO (missingForCheck drvPath)
          -- Otherwise the derivation is built after its inputs; a repair
          -- first substitutes what it can of the outputs that are missing or
          -- damaged.
          case config of
            Just serverConfig | mode == Repair && allowed ->
              forM_ invalid $ \path -> do
                registered <- isValidPath store path
                _ <- if registered
                  then repairBySubstitute serverConfig rootFd store settings trace path
                  else trySubstitute serverConfig rootFd store settings trace path
                pure ()
            _ -> pure ()
          intact <- if mode == Repair then allM (pathContentsGood store) requestedPaths else pure False
          if intact then repairClosure requestedPaths drv else do
            -- This Need is the non-substituting input-wait boundary. The next
            -- pass must enter inputsRealised, not request valid inputs again.
            writeIORef outputGoals (InputsWaited False)
            Need <$> inputGoals store drv
    -- C++ repairClosure: only the damaged references of the requested
    -- outputs need work.  Find their producers in the derivation closure,
    -- leaving build-time inputs that do not occur in the result alone.
    repairClosure paths drv = do
      closure <- Set.fromList . concat <$> mapM (referenceClosure store) paths
      let own = Set.fromList (map outputPath (Map.elems (outputs drv)))
      broken <- filterM (fmap not . pathContentsGood store) (Set.toAscList (Set.difference closure own))
      if null broken then pure Done else do
        inputs <- referenceClosure store drvPath
        producers <- fmap (Map.fromList . concat) $ forM (filter (".drv" `B.isSuffixOf`) inputs) $ \input -> do
          producer <- derivationFromPath store input
          pure [(outputPath out, input) | out <- Map.elems (outputs producer)]
        forM_ broken $ \path -> do
          traceError trace ("found corrupted or missing path `" <> path
            <> "' in the output closure of `" <> drvPath <> "'")
          when (Map.notMember path producers) $ do
            repaired <- case config of
              Just serverConfig | settingBool "build-use-substitutes" False settings ->
                repairBySubstitute serverConfig rootFd store settings trace path
              _ -> pure False
            unless repaired $ throwIO (closureFailure drvPath)
        let jobs = Set.fromList [producer | path <- broken, Just producer <- [Map.lookup path producers]]
        if Set.null jobs then pure Done else do
          writeIORef outputGoals (ClosureWaited broken)
          pure (Need [(producer, Set.empty, BuildJob) | producer <- Set.toAscList jobs])

closureFailure :: ByteString -> StoreError
closureFailure path = storeError ("some paths in the output closure of derivation `"
  ++ C.unpack path ++ "' could not be repaired")

-- | C++ goonixEarlierResults: what a --check compares OUTPUT of the derivation
-- at DRVPATH with.  That is its choice (True), or, where it has none, as for a
-- resolved derivation checked by itself, what its records hold but for those
-- of checks.
earlierResults :: Store -> ByteString -> ByteString -> IO (Bool, [ByteString])
earlierResults store drvPath output = do
  chosen <- chosenOutput (database store) drvPath output
  if not (B.null chosen)
    then pure (True, [chosen])
    else do
      records <- queryRecordsByResolved (database store) drvPath
      pure (False, [ recordPath record | record <- records
                   , recordOutput record == output, recordOrigin record /= "local-check" ])

-- | What a --check of a content-addressed derivation lacks.  It compares
-- content addresses, so each content output asked for needs an earlier result,
-- whose path may have been collected, and each one with a declared hash has to
-- be valid.  The content outputs without a result, and the declared paths
-- which are not there.
caCheckLacks :: Store -> ByteString -> Derivation -> Set.Set ByteString -> IO ([ByteString], [RawFilePath])
caCheckLacks store drvPath drv wanted = do
  let asked = if Set.null wanted then outputs drv else Map.restrictKeys (outputs drv) wanted
      (content, declared) = Map.partition (B.null . outputHash) asked
  unchosen <- filterM (fmap (null . snd) . earlierResults store drvPath) (Map.keys content)
  missing <- filterM (fmap not . isValidPath store) (map outputPath (Map.elems declared))
  pure (unchosen, missing)

-- | C++ outputsSubstituted, for --check of a derivation whose outputs are not
-- all there.
missingForCheck :: ByteString -> StoreError
missingForCheck drvPath = storeError ("`" ++ C.unpack drvPath
  ++ "' is missing outputs; build it normally before using `--check'")

-- | C++ prepareResolvedBuild, allRealised: in normal mode a prepared resolved
-- derivation whose every output is valid needs no build.  A check or a repair
-- always runs.
resolvedBuildRealised :: Store -> BuildMode -> Derivation -> IO Bool
resolvedBuildRealised store mode prepared
  | mode == Normal = allOutputsValid store prepared
  | otherwise = pure False

-- | C++ goonixBuildAlreadyRealised: a resolved derivation is realised when
-- each output has a valid choice, or a valid recorded result that then becomes
-- the choice of ORIGINAL.  Its floating outputs stay at their tokens until a
-- build ends, so whether those are valid says nothing about one.
recordedRealisation :: Fd -> Store -> ByteString -> Derivation -> IO Bool
recordedRealisation rootFd store originalPath drv
  | not (resolvedDerivation (Map.lookup "goonixResolved" (environment drv)))
      || addressingOf (Map.lookup "goonixAddressing" (environment drv)) == Right Input = pure False
  | otherwise = every (Map.keys (outputs drv))
  where
    every [] = pure True
    every (output : rest) = do
      selected <- selectGoonixOutput ForBuild store originalPath output (resolvedHashOf drv) B.empty False
      if B.null selected then pure False else appendTempRoot rootFd selected >> every rest

prepareLocalCaBuild :: (ByteString -> IO ()) -> Fd -> Store -> BuildMode -> ByteString -> Derivation -> IO Derivation
prepareLocalCaBuild report rootFd store mode originalPath resolved = do
  prepared <- prepareResolvedBuild report rootFd store mode originalPath resolved
  -- C++ goonixPrepareLocalBuild: a normal build of a content-addressed
  -- derivation builds each floating output that is not valid at its token;
  -- a valid selected output keeps its path, and the build leaves it alone.
  -- A resolved-addressed derivation builds at its own paths.
  if mode /= Normal || addressingOf (Map.lookup "goonixAddressing" (environment prepared)) /= Right Content
    then pure prepared
    else do
      outputs' <- forM (Map.toList (outputs prepared)) $ \(output, out) -> do
        valid <- isValidPath store (outputPath out)
        pure (output, if not (B.null (outputHash out)) || valid then out else out
          { outputPath = tokenPath (storeDirectory store) output
            (storePathToName (storeDirectory store) (outputPath out)) })
      let tokenised = prepared { outputs = Map.fromList outputs' }
      pure tokenised
        { environment = foldl (\env (output, out) -> Map.insert output (outputPath out) env)
            (environment tokenised) (Map.toList (outputs tokenised)) }

-- | A --check takes nothing which only a check has made for its choice.
selectionFor :: BuildMode -> Selection
selectionFor mode = if mode == Check then ForCheck else ForBuild

prepareResolvedBuild :: (ByteString -> IO ()) -> Fd -> Store -> BuildMode -> ByteString -> Derivation -> IO Derivation
prepareResolvedBuild report rootFd store mode originalPath resolved = do
  choices <- allChoices (database store) originalPath
  mapM_ (appendTempRoot rootFd . snd) choices
  -- C++ prepareResolvedBuild: each output's choice is selected before it is
  -- read.
  let resolvedHash = resolvedHashOf resolved
  forM_ (Map.keys (outputs resolved)) $ \name -> do
    path <- selectGoonixOutput (selectionFor mode) store originalPath name resolvedHash B.empty False
    unless (B.null path) $ appendTempRoot rootFd path
  selected <- forM (Map.toList (outputs resolved)) $ \(name, out) -> do
    chosen <- chosenOutputForCurrentGraph report store originalPath name
    pure (name, if B.null chosen then out else out { outputPath = chosen })
  let withEnv = resolved { outputs = Map.fromList selected }
      synced = withEnv { environment = foldl (\env (name, out) ->
        Map.insert name (outputPath out) env) (environment withEnv) (Map.toList (outputs withEnv)) }
  if addressingOf (Map.lookup "goonixAddressing" (environment synced)) == Right Content && mode /= Normal
    then do
      -- C++ changes both the in-memory output and its environment entry to
      -- the logical token for a check.  The resolved file keeps its own form.
      let tokenised = synced
            { outputs = Map.mapWithKey (\output out ->
                if not (B.null (outputHash out)) then out else out
                  { outputPath = tokenPath (storeDirectory store) output
                    (storePathToName (storeDirectory store) (outputPath out)) }) (outputs synced) }
      pure tokenised
        { environment = foldl (\env (output, out) -> Map.insert output (outputPath out) env)
            (environment tokenised) (Map.toList (outputs tokenised)) }
    else pure synced

-- | Execute a derivation already prepared by the CA decision.  Its output
-- paths are not recomputed here; in particular an authenticated candidate is
-- never replaced by its token after substitution.
buildDerivationPrepared :: Maybe UserPool -> Maybe ServerConfig -> Fd -> Store -> Settings -> BuildTrace -> Maybe HookPool -> BuildMode -> Set.Set ByteString -> ByteString -> Derivation -> ByteString -> IO ()
buildDerivationPrepared userPool config rootFd store settings trace hook mode wanted original drv path = do
  appendTempRoot rootFd path
  forM_ (Set.toList (inputSrcs drv)) $ \input -> do
    present <- isValidPath store input
    unless present $ throwIO (storeError ("input `" ++ C.unpack input ++ "' is not valid"))
  buildWithHook config userPool rootFd store settings trace hook mode original path drv

daemonOwnedPrepared :: Maybe ServerConfig -> Maybe UserPool -> Settings -> BuildTrace -> Maybe HookPool -> BuildMode -> Set.Set ByteString -> ByteString -> Derivation -> ByteString -> IO ()
daemonOwnedPrepared config userPool settings trace hook mode wanted original drv path = case config of
  Nothing -> pure ()
  Just serverConfig -> do
    pid <- getProcessID
    let rootPath = tempRootsDir serverConfig <> "/" <> C.pack (show pid <> "-goal-" <> C.unpack (storePathToName (configStore serverConfig) original))
        gcPath = storeGcLockPathOf (configStore serverConfig) (configStateDirectory serverConfig)
        tolerant = tolerantTrace trace
    withTempRootFile rootPath gcPath $ \goalRootFd ->
      bracket (openStore (configStore serverConfig) (configDatabase serverConfig) (configStateDirectory serverConfig)) closeStore $ \goalStore ->
        buildDerivationPrepared userPool config goalRootFd (registrationStore settings goalStore)
          settings tolerant hook mode wanted original drv path

buildDerivationNow :: Maybe UserPool -> Maybe ServerConfig -> Fd -> Store -> Settings -> BuildTrace -> Maybe HookPool -> BuildMode -> Set.Set ByteString -> ByteString -> IO ()
buildDerivationNow userPool config rootFd store settings trace hook mode wanted drvPath = do
  bytes <- readPlainFile drvPath
  drv <- either (throwIO . storeError) pure (parseDerivation bytes)
  -- goonix: an unresolved CA derivation resolves here, after its inputs are
  -- realised (the planning phase returned Need for them).  The resolved
  -- derivation is written to the store and built; the original path stays the
  -- choice key (C++ goonixResolveInputs).
  (buildPath, buildDrv, originalPath) <-
    if goonixAddressed (Map.lookup "goonixAddressing" (environment drv))
       && not (resolvedDerivation (Map.lookup "goonixResolved" (environment drv)))
      then do
        resolved <- resolveDerivation (storeDirectory store) (derivationFromPath store) drvPath drv (realisedOutputPath ForBuild store)
        resolvedPath <- writeResolvedDerivation settings rootFd store drvPath resolved
        appendTempRoot rootFd resolvedPath
        -- goonix: a --check of a content-addressed derivation rebuilds at the
        -- logical token, never the selected final path (C++ prepareResolvedBuild,
        -- build-ca.cc:50).  A normal build keeps the selected candidate.
        if mode /= Normal && addressingOf (Map.lookup "goonixAddressing" (environment resolved)) == Right Content
          then do
            let tokenised = resolved
                  { outputs = Map.mapWithKey (\output out ->
                      if not (B.null (outputHash out)) then out
                      else out { outputPath = tokenPath (storeDirectory store) output
                        (storePathToName (storeDirectory store) (outputPath (outputs drv Map.! output))) })
                      (outputs resolved)
                  }
                synced = tokenised { environment = foldl (\env (output, out) ->
                  Map.insert output (outputPath out) env) (environment tokenised) (Map.toList (outputs tokenised)) }
            pure (resolvedPath, synced, drvPath)
          else do
            selected <- selectGoonixOutputs (selectionFor mode) store drvPath resolved
            pure (resolvedPath, selected, drvPath)
      else if mode /= Normal
              && goonixAddressed (Map.lookup "goonixAddressing" (environment drv))
              && resolvedDerivation (Map.lookup "goonixResolved" (environment drv))
              && addressingOf (Map.lookup "goonixAddressing" (environment drv)) == Right Content
        then do
          -- goonix: a --check of an already-resolved CA derivation rebuilds at the
          -- logical token (C++ bmCheck).  The on-disk resolved derivation carries
          -- the token outputs already; sync the environment to them.
          let synced = drv { environment = foldl (\env (output, out) ->
                Map.insert output (outputPath out) env) (environment drv) (Map.toList (outputs drv)) }
          pure (drvPath, synced, drvPath)
      else pure (drvPath, drv, drvPath)
  forM_ (Set.toList (inputSrcs buildDrv)) $ \input -> do
    present <- isValidPath store input
    unless present $ throwIO (storeError ("input `" ++ C.unpack input ++ "' is not valid"))
  buildWithHook config userPool rootFd store settings trace hook mode originalPath buildPath buildDrv

-- | HS-12: a build run by the daemon-owned shared goal.  It owns its temporary
-- roots and its store handle (the client that started the goal may disconnect,
-- releasing its roots and closing its store), and its trace tolerates a gone
-- client.  The goal outlives any one client while another is still interested.
daemonOwnedBuild :: Maybe ServerConfig -> Maybe UserPool -> Settings -> BuildTrace -> Maybe HookPool -> BuildMode -> Set.Set ByteString -> ByteString -> IO ()
daemonOwnedBuild config userPool settings trace hook mode wanted drvPath = case config of
  Nothing -> pure ()
  Just serverConfig -> do
    pid <- getProcessID
    let rootPath = tempRootsDir serverConfig <> "/" <> C.pack (show pid <> "-goal-" <> C.unpack (storePathToName (configStore serverConfig) drvPath))
        gcPath = storeGcLockPathOf (configStore serverConfig) (configStateDirectory serverConfig)
        tolerant = tolerantTrace trace
    withTempRootFile rootPath gcPath $ \goalRootFd ->
      bracket (openStore (configStore serverConfig) (configDatabase serverConfig) (configStateDirectory serverConfig)) closeStore $ \goalStore ->
        buildDerivationNow userPool config goalRootFd (registrationStore settings goalStore)
          settings tolerant hook mode wanted drvPath

-- | The temporary-roots directory of a store, as the server uses it.
tempRootsDir :: ServerConfig -> ByteString
tempRootsDir config = configStateDirectory config <> "/temproots"

-- | A trace that tolerates a gone client: the daemon-owned goal may outlive the
-- client that started it, whose socket is then closed.  A write to that socket
-- fails; swallow the error so the build keeps running for the other clients.
tolerantTrace :: BuildTrace -> BuildTrace
tolerantTrace trace = BuildTrace
  { traceStarted = \drv platform log pid -> swallow (traceStarted trace drv platform log pid)
  , traceSucceeded = \drv -> swallow (traceSucceeded trace drv)
  , traceFailed = \drv reason -> swallow (traceFailed trace drv reason)
  , traceError = \line -> swallow (traceError trace line)
  , traceOutput = \bytes -> swallow (traceOutput trace bytes)
  , traceNotice = \line -> swallow (traceNotice trace line)
  , traceHashMismatch = \path algorithm expected actual ->
      swallow (traceHashMismatch trace path algorithm expected actual)
  -- What the goal holds stays on the record of the session that started it.
  , traceHolding = traceHolding trace
  }
  where
    swallow action = action `catch` (\(_ :: SomeException) -> pure ())

-- A failure belongs to an actual output, never to a placeholder shared
-- by unrelated derivations.  Check only the outputs wanted before asking
-- for substitutes, then all outputs once the build holds their locks.
checkFailureCache :: Settings -> Store -> BuildTrace -> ByteString -> [ByteString] -> IO ()
checkFailureCache settings store trace drvPath paths =
  when (settingBool "build-cache-failures" False settings) $
    forM_ paths $ \path -> unless (isReservedStorePath (storeDirectory store) path) $ do
      failed <- hasPathFailed store path
      when failed $ do
        let message = "builder for `" <> path <> "' failed previously (cached)"
        traceError trace message
        traceFailed trace drvPath "cached"
        throwIO (GoalFailure message True False)

buildWithHook :: Maybe ServerConfig -> Maybe UserPool -> Fd -> Store -> Settings -> BuildTrace -> Maybe HookPool -> BuildMode -> ByteString -> ByteString -> Derivation -> IO ()
buildWithHook config userPool rootFd store settings trace pool mode originalPath drvPath drv = do
  -- The shared slot is taken here, where a builder actually starts:
  -- localBuild is reached only after the output locks are held and
  -- the outputs re-checked invalid, so a job that waits on a lock or
  -- finds its outputs already valid never takes one.  Counting
  -- follows the C++ daemon (childStarted counts the running builder
  -- process).  A build which finds none free throws 'NoSlotFree' and
  -- leaves the output locks, as C++ tryToBuild unlocks before it
  -- waits for a slot: its job waits in the daemon's line and begins
  -- again, so the same outputs may be substituted or built by another
  -- meanwhile.  A daemon-owned goal worker reaches this code inside
  -- its own build, so it owns the slot for as long as its builder
  -- runs.  A builder that must run here (preferLocalBuild on this
  -- platform, or a non-Normal mode) is admitted at a zero limit when
  -- idle, as in C++; any other is refused when the request has no
  -- build slots.
  let mustBuildLocally = mode /= Normal || willBuildLocally settings drv
      noSlots = settingInt "build-max-jobs" 1 settings == 0
      withSlot' action = case config >>= configSharedScheduler of
        Just scheduler -> do
          ticket <- maybe newTicket pure (config >>= configTicket)
          withSlot scheduler ticket BuildPool mustBuildLocally action
        Nothing -> action
      localBuild = do
        when (noSlots && not mustBuildLocally) $ throwIO (storeError noBuildSlots)
        withSlot' $ runBuilder userPool rootFd store settings trace mode originalPath drvPath drv
      withOutputLocks action =
        foldr (\path inner -> traceHolding trace (HeldLock (path <> ".lock")) (withPathLock path inner))
          action (map outputPath (Map.elems (outputs drv)))
      -- C++ tryToBuild under the output locks: goonixRecheckRealised first,
      -- then the validity of the outputs.
      realisedUnderLocks = do
        ready <- case mode of
          Normal -> do
            recorded <- recordedRealisation rootFd store originalPath drv
            if recorded then pure True else allOutputsValid store drv
          Repair -> nothingToRepair store originalPath drv
          Check -> pure False
        unless ready $ checkFailureCache settings store trace drvPath (map outputPath (Map.elems (outputs drv)))
        pure ready
      tryBuild Nothing = withOutputLocks $ do
        ready <- realisedUnderLocks
        unless ready localBuild
      tryBuild (Just currentPool)
        | mode /= Normal || willBuildLocally settings drv = withOutputLocks $ do
            ready <- realisedUnderLocks
            unless ready localBuild
        -- A hook is in the pool only when no goal has it: from taking it to
        -- handing it back after a refusal, a goal holds it alone and stops it
        -- on every other way out.  Stopping one cannot be interrupted, and no
        -- exception comes between these steps but inside `restore`.
        | otherwise = withOutputLocks $ mask $ \restore -> do
            hook <- acquireHook settings currentPool
            outcome <- restore (offer hook) `onException` stopHook hook
            case outcome of
              BuildRemotely -> do
                -- A slot waited for is not for a build elsewhere.
                dropSlot config
                -- The helper exits after one accepted build; unlike
                -- decline/postpone it must never be offered to another
                -- derivation.
                restore
                  (traceHolding trace (HeldChild (fromIntegral (hookPid hook))) $ do
                    inputRoots <- Set.toList <$> derivationInputs store drvPath drv
                    inputs <- Set.toList . Set.fromList . concat <$> mapM (referenceClosure store) (drvPath:inputRoots)
                    let outputPaths = map outputPath (Map.elems (outputs drv))
                    logPath <- buildLogPath settings store drvPath
                    traceStarted trace drvPath (platform drv) logPath (fromIntegral (hookPid hook))
                    acceptOffload hook inputs outputPaths
                    bracket (openLog settings logPath) closeLog $ \logHandle -> do
                      outputLock <- newMVar ()
                      (admit, logPassed) <- newLogLimit settings (killBuilder (fromIntegral (hookPid hook)))
                      let emit bytes = withMVar outputLock $ \_ -> writeLog logHandle bytes >> traceOutput trace bytes
                          built bytes = admit bytes >>= \within -> when within (emit bytes)
                      status <- finishOffload hook emit built
                      valid <- and <$> mapM (isValidPath store) outputPaths
                      passed <- logPassed
                      if passed then do
                        let message = C.pack (logLimitMessage settings drvPath)
                        traceError trace message
                        traceFailed trace drvPath "timeout"
                        throwIO (GoalFailure message False True)
                      else case (status, valid) of
                        (HelperExited 0, True) -> traceSucceeded trace drvPath
                        _ -> offloadFailed settings store trace drvPath drv status)
                  `finally` stopHook hook
              BuildLocally -> do
                releaseHook currentPool hook
                -- `offer` returns BuildLocally for an output that is already
                -- valid (as well as when the hook declines).  Re-check inside
                -- the output locks: another client may have registered the
                -- output since this goal decided to build, and rebuilding it
                -- would delete a path a concurrent build is using.  C++
                -- re-checks validity after acquiring the output locks and skips
                -- a valid output (DerivationGoal::tryToBuild, "someone beat us
                -- to it").
                restore $ do
                  ready <- realisedUnderLocks
                  unless ready localBuild
      offer hook = do
        ready <- realisedUnderLocks
        if ready then pure BuildLocally else do
          -- C++ holds the output locks while offering the job to the hook,
          -- and says whether it could run the builder itself.
          reply <- requestOffload hook (traceOutput trace) (not noSlots) (platform drv) drvPath
            (C.words (Map.findWithDefault "" "requiredSystemFeatures" (environment drv)))
          case reply of
            HookDecline -> pure BuildLocally
            HookPostpone -> do
              -- waitForAWhile: keep the same live hook for the next offer.
              dropSlot config
              threadDelay 5000000
              offer hook
            HookAccept -> pure BuildRemotely
  tryBuild pool

data HookOutcome = BuildLocally | BuildRemotely

-- | CONFIG for the job which holds TICKET.
withTicket :: Ticket -> ServerConfig -> ServerConfig
withTicket ticket config = config { configTicket = Just ticket }

-- | Give back a slot the job waited for, when it turns out not to use it now.
dropSlot :: Maybe ServerConfig -> IO ()
dropSlot config = forM_ config $ \server ->
  forM_ ((,) <$> configSharedScheduler server <*> configTicket server) (uncurry dropTicket)

acquireHook :: Settings -> HookPool -> IO Hook
acquireHook settings (state, program) = do
  kept <- atomicModifyIORef' state $ \slot -> case slot of
    HookSlot held -> (HookSlot Nothing, held)
    HooksClosed -> (HooksClosed, Nothing)
  maybe (startHelper settings program) pure kept

-- | Keep a hook which declined, or stop it: one is enough for the next offer,
-- and no offer is kept for after the end of the request.
releaseHook :: HookPool -> Hook -> IO ()
releaseHook (state, _) hook = do
  spare <- atomicModifyIORef' state $ \slot -> case slot of
    HookSlot Nothing -> (HookSlot (Just hook), Nothing)
    _ -> (slot, Just hook)
  mapM_ stopHook spare

closeHooks :: HookPool -> IO ()
closeHooks (state, _) = do
  slot <- atomicModifyIORef' state $ \slot -> (HooksClosed, slot)
  case slot of
    HookSlot held -> mapM_ stopHook held
    HooksClosed -> pure ()

-- | The daemon's own system type: C++ @settings.thisSystem@ (globals.cc,
-- SYSTEM from the configure run), which Goonix.Config.systemType carries
-- (the same guix_system the C++ daemon is configured with, in the make
-- build and the package), unless @--system@ or a trusted client's
-- setting overrides it.
daemonSystem :: Settings -> ByteString
daemonSystem settings = setting "system" (C.pack Config.systemType) settings

-- | C++ @canBuildLocally@ (nix/libstore/build.cc): the daemon's own system
-- or, on Linux only, its 32-bit system on the kernel that can run it.
canBuildLocally :: Settings -> ByteString -> Bool
canBuildLocally settings target =
  target == system
#if defined(linux_HOST_OS)
  || (target == "i686-linux" && system == "x86_64-linux")
  || (target == "armhf-linux" && system == "aarch64-linux")
#endif
  where system = daemonSystem settings

-- | C++ @sameOperatingSystemKernel@ (nix/libstore/build.cc): the part of a
-- system type from its first hyphen on, which names the kernel.
sameOperatingSystemKernel :: ByteString -> ByteString -> Bool
sameOperatingSystemKernel a b = kernel a == kernel b
  where kernel s = maybe "" (`B.drop` s) (B.elemIndex 45 s)

willBuildLocally :: Settings -> Derivation -> Bool
willBuildLocally settings drv =
  Map.findWithDefault "" "preferLocalBuild" (environment drv) == "1" &&
    canBuildLocally settings (platform drv)

offloadProgram :: ServerConfig -> IO (Maybe ByteString)
offloadProgram config = do
  configured <- getEnv "GUIX"
  override <- getEnv "GOONIX_OFFLOAD_PROGRAM"
  pure $ Just $ case override of
    Just path -> path
    Nothing -> maybe (configGuixProgram config) id configured

startHelper :: Settings -> ByteString -> IO Hook
startHelper settings = \program -> startOffloadHook program (daemonSystem settings)
  (settingInt "build-max-silent-time" 3600 settings) (printBuildTrace settings) (settingInt "build-timeout" 86400 settings)

offloadFailed :: Settings -> Store -> BuildTrace -> ByteString -> Derivation -> HelperStatus -> IO a
offloadFailed settings store trace drvPath drv status = do
  -- C++ buildDone: of a hook's exit statuses, 100 is a permanent failure and
  -- 101 a timeout; any other is the hook's own failure.
  let permanent = case status of
        HelperExited 100 -> True
        _ -> False
      timedOut = case status of
        HelperExited 101 -> True
        _ -> False
  missing <- filterM (fmap not . isValidPath store) (map outputPath (Map.elems (outputs drv)))
  ended <- case status of
    HelperExited 0 -> pure ("failed to produce output path `" ++ concatMap C.unpack (take 1 missing) ++ "'")
    HelperExited code -> describeStatus (Exited (ExitFailure code))
    HelperSignalled signal -> describeStatus (Terminated (fromIntegral signal) False)
    HelperAbnormal -> pure "died abnormally"
  let failure = "builder for `" ++ C.unpack drvPath ++ "' " ++ ended
      -- The wait status, as C++ traces it for a hook that failed itself.
      waitStatus = case status of
        HelperExited code -> code * 256
        HelperSignalled signal -> signal
        HelperAbnormal -> -1
  case status of
    HelperExited 101 -> traceFailed trace drvPath "timeout"
    HelperExited 100 -> traceFailed trace drvPath ("1 " ++ failure)
    _ -> when (printBuildTrace settings) $ traceError trace
      (C.pack ("@ hook-failed " ++ C.unpack drvPath ++ " - " ++ show waitStatus ++ " " ++ failure))
  when (permanent && settingBool "build-cache-failures" False settings && not (isFixedOutput drv)) $
    mapM_ (registerFailedPath store . outputPath) (Map.elems (outputs drv))
  throwIO (GoalFailure (C.pack failure) permanent timedOut)

-- | The input paths of a derivation, matching C++ DerivationGoal::inputsRealised
-- (nix/libstore/build.cc:1108-1125): the selected outputs of each DIRECT input
-- derivation plus the input sources.  It NEVER recurses into an input
-- derivation's own inputs.  The caller computeFSClosures these (referenceClosure)
-- to get the chroot/offload closure.  Recursing collected the whole build-time
-- graph down to source tarballs, which (a) crashes with "path ... is not valid"
-- when a transitive source is absent (a CI store keeps packages but not their
-- sources) and (b) leaks undeclared build-time dependencies into the chroot.
--
-- The builder is an input only where the derivation declares it, except for a
-- resolved content-addressed goal, to which C++ goonixInputPaths
-- (nix/libstore/build-ca.cc:147-155) adds the store item the builder's name is
-- in.  A builder that is not there is therefore found by the child, with the
-- sandbox as without it, and its failure is in the build log.
derivationInputs :: Store -> ByteString -> Derivation -> IO (Set.Set ByteString)
derivationInputs store drvPath current = do
  inputs <- derivationInputPaths store drvPath current
  let resolvedCa = goonixAddressed (Map.lookup "goonixAddressing" (environment current))
        && resolvedDerivation (Map.lookup "goonixResolved" (environment current))
  pure (if resolvedCa && (storeDirectory store <> "/") `B.isPrefixOf` builder current
    then Set.insert (topLevelStorePath store (builder current)) inputs
    else inputs)

-- | The input paths exactly as C++ DerivationGoal::inputsRealised gathers them
-- (nix/libstore/build.cc:1127-1145), before their closure: the selected
-- outputs of each direct input derivation and the input sources.
derivationInputPaths :: Store -> ByteString -> Derivation -> IO (Set.Set ByteString)
derivationInputPaths store drvPath current = do
  let direct = Set.filter (\path -> not ("builtin:" `B.isPrefixOf` path)) (inputSrcs current)
  dependencies <- mapM (\(path, selected) -> (\drv -> (path, selected, drv)) <$> derivationFromPath store path)
    (Map.toList (inputDrvs current))
  -- C++: for each direct input derivation, iterate the SELECTED output names; a
  -- selected name absent from the input's outputs is an error; an EMPTY selection
  -- selects nothing (the loop over i.second is empty).
  dependencyOutputs <- fmap concat $ forM dependencies $ \(path, selected, dependency) ->
    if Set.null selected
      then pure []
      else forM (Set.toList selected) $ \name ->
        case Map.lookup name (outputs dependency) of
          Just output -> pure (outputPath output)
          Nothing -> throwIO (storeError
            ("derivation `" ++ C.unpack drvPath ++ "' requires non-existent output `"
              ++ C.unpack name ++ "' from input derivation `" ++ C.unpack path ++ "'"))
  pure (Set.union direct (Set.fromList dependencyOutputs))

-- | The paths a built output of an input-addressed derivation may refer to:
-- C++ allPaths, its outputs and the closure of its input paths
-- (DerivationGoal::inputsRealised, nix/libstore/build.cc:1120-1149), which
-- registerOutputs scans for (build.cc:3301).  Not every valid path: an output
-- whose contents name some other store item (a derivation file in a comment,
-- say) must not refer to it.  Such a reference pulled that derivation's whole
-- build-time graph into the closure of the output, and a references graph
-- over it failed on the first source that was not in the store.
outputReferenceCandidates :: Store -> ByteString -> Derivation -> IO [ByteString]
outputReferenceCandidates store drvPath drv = do
  inputs <- derivationInputPaths store drvPath drv
  closureWithOutputs store drv (Set.toList inputs)

-- | The same for a content-addressed goal, C++ goonixInputPaths
-- (nix/libstore/build-ca.cc:147-155): the outputs and the closure of the
-- sources and of the builder, which finaliseGoonixOutputs and registerOutputs
-- scan for.  A resolved derivation has no input derivations; its chosen input
-- outputs are among its sources.
goonixReferenceCandidates :: Store -> Derivation -> IO [ByteString]
goonixReferenceCandidates store drv =
  closureWithOutputs store drv (Set.toList (inputSrcs drv) ++
    [topLevelStorePath store (builder drv)
    | (storeDirectory store <> "/") `B.isPrefixOf` builder drv])

closureWithOutputs :: Store -> Derivation -> [ByteString] -> IO [ByteString]
closureWithOutputs store drv roots = do
  closure <- Set.unions . map Set.fromList <$> mapM (referenceClosure store) roots
  pure (Set.toList (Set.union closure (Set.fromList (map outputPath (Map.elems (outputs drv))))))

trySubstitute :: ServerConfig -> Fd -> Store -> Settings -> BuildTrace -> ByteString -> IO Bool
trySubstitute config rootFd store settings trace path = do
  valid <- isValidPath store path
  if valid then pure True else do
    infos <- substitutableInfos config settings (traceNotice trace) [path]
    case infos of
      [] -> pure False
      info@(_, _, references, _, _):_ -> do
        mapM_ (appendTempRoot rootFd) (path:references)
        -- C++ SubstitutionGoal::tryNext ignores a self-reference.
        present <- mapM (isValidPath store) [reference | reference <- references, reference /= path]
        -- C++ SubstitutionGoal::referencesValid (nix/libstore/build.cc:3878-3894)
        -- does NOT raise when a reference is not realised: it finishes with
        -- ecIncompleteClosure or ecNoSubstituters, and the CALLER then builds.
        -- Throwing a store-protocol-error here aborted the whole client request
        -- (tests/guix-ca-files.sh) instead of letting the build proceed.
        -- The engine's substitution goals (DownloadJob) realise the missing
        -- references first; this function, for a repair and ensurePath,
        -- does not.
        if not (and present)
          then pure False
          else substituteWith config store settings trace path info

-- The daemon's substitution events follow print-build-trace, even if
-- the client did not ask for builder output.  The helper's own diagnostics
-- go to the client independently of either setting.
substitutionEvent :: Settings -> BuildTrace -> ByteString -> IO ()
substitutionEvent settings trace line =
  when (printBuildTrace settings) (traceNotice trace line)

substitutionFailure :: Settings -> BuildTrace -> ByteString -> ByteString -> IO ()
substitutionFailure settings trace path status = do
  let mismatch = "hash-mismatch" `B.isPrefixOf` status
      message
        | mismatch = "hash mismatch for substituted item `" <> path <> "'"
        | B.null status = "fetching path `" <> path <> "' (empty status)"
        | otherwise = "fetching path `" <> path <> "' (status: '" <> status <> "')"
  case C.words status of
    ("hash-mismatch":algorithm:expected:actual:_) ->
      substitutionEvent settings trace ("@ hash-mismatch " <> path <> " " <> algorithm <> " " <> expected <> " " <> actual)
    _ -> pure ()
  when (verbosity settings >= 1) (traceNotice trace message)
  substitutionEvent settings trace ("@ substituter-failed " <> path <> " " <> status <> " " <> message)

-- | C++ SubstitutionGoal with repair: fetch PATH beside itself, and put it in
-- place only once the whole of it is there with the hash that the substituter
-- announced (C++ PATH.tmp and replaceValidPath).  False when there is no
-- substitute for it or the fetch fails; PATH is then as it was.
repairBySubstitute :: ServerConfig -> Fd -> Store -> Settings -> BuildTrace -> ByteString -> IO Bool
repairBySubstitute config rootFd store settings trace path = do
  infos <- substitutableInfos config settings (traceNotice trace) [path]
  case infos of
    [] -> pure False
    (_, deriver, references, _, _):_ -> do
      mapM_ (appendTempRoot rootFd) (path : references)
      present <- mapM (isValidPath store) [reference | reference <- references, reference /= path]
      if not (and present) then pure False else
        traceHolding trace (HeldLock (path <> ".lock")) $ withPathLock path $ do
          good <- pathContentsGood store path
          if good then pure True else fetch deriver references
  where
    fetch deriver references = do
      let fetched = besidePath (storeDirectory store) "substitute" path
          discard = withWritableStore (storeDirectory store) (deleteTree fetched)
          -- Files deduplicated while they are fetched could come out of
          -- .links as damaged as the ones they replace.
          undeduplicated = settings { values = Map.insert "build-deduplicate" "false" (values settings) }
      appendTempRoot rootFd fetched
      discard
      flip finally discard $ do
        substitutionEvent settings trace ("@ substituter-started " <> path <> " substitute")
        result <- substitutePath config undeduplicated (traceNotice trace) path fetched
        case result of
          Left message -> do
            substitutionFailure settings trace path message
            pure False
          Right (printedHash, size) -> do
            digest <- case C.break (== ':') printedHash of
              ("sha256", encoded) -> either (throwIO . storeError) pure (decodeBase32 (B.drop 1 encoded))
              _ -> throwIO (storeError "unsupported substitute hash")
            exists <- pathExists fetched
            if not exists then pure False else do
              (actualHash, _) <- canonicaliseAndHash store fetched
              if hashDigest actualHash /= digest then pure False else do
                when (settingBool "build-deduplicate" True settings) $ do
                  dropDamagedLinks (storeDirectory store) fetched
                  deduplicateTree (storeDirectory store) fetched
                registerItems store (traceOutput trace)
                  [Item path fetched actualHash size references deriver]
                substitutionEvent settings trace ("@ substituter-succeeded " <> path)
                pure True

-- | A repair builds only when an output is missing or damaged.  The outputs of
-- a content-addressed derivation are the paths chosen for it, those of DRV
-- being placeholders to build at.
nothingToRepair :: Store -> ByteString -> Derivation -> IO Bool
nothingToRepair store originalPath drv = allM sound (Map.toList (outputs drv))
  where
    content = goonixAddressed (Map.lookup "goonixAddressing" (environment drv))
      && addressingOf (Map.lookup "goonixAddressing" (environment drv)) == Right Content
    sound (name, out)
      | content && B.null (outputHash out) = do
          chosen <- chosenOutput (database store) originalPath name
          if B.null chosen then pure False else pathContentsGood store chosen
      | otherwise = pathContentsGood store (outputPath out)

allM :: (a -> IO Bool) -> [a] -> IO Bool
allM test = foldM (\so item -> if so then test item else pure False) True

-- | C++ SubstitutionGoal::tryToRun and finished: substitute PATH, whose
-- substitute is INFO and whose references other than itself are valid and
-- temporary roots.
substituteWith :: ServerConfig -> Store -> Settings -> BuildTrace -> ByteString -> SubstitutableInfo -> IO Bool
substituteWith config store settings trace path (_, deriver, references, _, _) =
  case configSharedScheduler config of
    Nothing -> substitute id
    Just scheduler -> do
      -- The daemon's limit on substituters is their own, so that a fetch never
      -- waits for another client's build.  Whether this request's fetches count
      -- among its jobs is the request's scheduler's affair.
      -- A caller which is not a job of its own has no ticket to bring.
      ticket <- maybe newTicket pure (configTicket config)
      substitute (withSlot scheduler ticket DownloadPool False)
  where
    -- The slot is taken only past the validity recheck, where the substituter
    -- actually starts, and released on every exit.  One who finds none throws
    -- 'NoSlotFree' and leaves the output lock: its job waits in the daemon's
    -- line and begins again.
    substitute holdingSlot =
      traceHolding trace (HeldLock (path <> ".lock")) $ withPathLock path $ do
          validNow <- isValidPath store path
          if validNow then pure True else holdingSlot $ do
            deleteTree path
            substitutionEvent settings trace ("@ substituter-started " <> path <> " substitute")
            result <- substitutePath config settings (traceNotice trace) path path
            case result of
              Left message -> do
                substitutionFailure settings trace path message
                if settingBool "build-fallback" False settings
                  then pure False
                  else throwIO (storeError ("fetching path `" ++ C.unpack path ++ "' failed: " ++ C.unpack message))
              Right (printedHash, size) -> do
                digest <- case C.break (== ':') printedHash of
                  ("sha256", encoded) -> either (throwIO . storeError) pure (decodeBase32 (B.drop 1 encoded))
                  _ -> throwIO (storeError "unsupported substitute hash")
                exists <- pathExists path
                unless exists $ throwIO (storeError ("substitute did not produce path `" ++ C.unpack path ++ "'"))
                (actualHash, _) <- canonicaliseAndHash store path
                when (hashDigest actualHash /= digest) $ do
                  deleteTree path
                  throwIO (storeError ("corrupt output path `" ++ C.unpack path ++ "' from substitute"))
                when (deduplicateOnRegistration settings) $
                  deduplicateTree (storeDirectory store) path
                registerPath store path actualHash size references deriver
                substitutionEvent settings trace ("@ substituter-succeeded " <> path)
                pure True

allOutputsValid :: Store -> Derivation -> IO Bool
allOutputsValid store drv = and <$> mapM (isValidPath store . outputPath) (Map.elems (outputs drv))

runBuilder :: Maybe UserPool -> Fd -> Store -> Settings -> BuildTrace -> BuildMode -> ByteString -> ByteString -> Derivation -> IO ()
runBuilder userPool rootFd store settings trace mode originalPath drvPath drv = do
  -- C++ startBuilder takes the builder's base name for its first argument
  -- before it sets anything up, and throws a plain Error for a name with no
  -- slash in it: no build is started.
  unless ("builtin:" `B.isPrefixOf` builder drv || C.elem '/' (builder drv)) $
    throwIO (storeError ("invalid file name `" ++ C.unpack (builder drv) ++ "'"))
  -- Keep the output locks for all rounds.  A repeated build is still a
  -- normal build, so it uses the real output paths and leaves valid
  -- siblings alone.  An explicit check has its own rules for both.
  let repeats
        | mode == Normal && any (B.null . outputHash) (outputs drv) =
            max 0 (settingInt "build-repeat" 0 settings)
        | otherwise = 0
      build previous remaining = do
        let run user = runBuilderWithUser user rootFd store settings trace mode
                         originalPath drvPath drv previous (remaining == 0)
        result <- case userPool of
          Nothing -> run Nothing
          Just pool -> withBuildUser pool (run . Just)
        when (remaining > 0) $ build (Just result) (remaining - 1)
  build Nothing repeats

-- Only the fields compared by ValidPathInfo::operator== survive a round.
type RoundResult = [(ByteString, Hash, [ByteString])]

runBuilderWithUser :: Maybe BuildUser -> Fd -> Store -> Settings -> BuildTrace -> BuildMode
  -> ByteString -> ByteString -> Derivation -> Maybe RoundResult -> Bool -> IO RoundResult
runBuilderWithUser buildUser rootFd store settings trace mode originalPath drvPath drv previous lastRound = withAtExit $ \atExit -> do
  let isBuiltin = "builtin:" `B.isPrefixOf` builder drv
      isCaResolved = goonixAddressed (Map.lookup "goonixAddressing" (environment drv))
        && resolvedDerivation (Map.lookup "goonixResolved" (environment drv))
      isCaContent = addressingOf (Map.lookup "goonixAddressing" (environment drv)) == Right Content
      -- goonix: a --check of a resolved CA derivation builds at the logical
      -- token (C++ bmCheck, build-ca.cc:300), never the generic hash redirect:
      -- the token is rewritten to the content-addressed path and compared to
      -- the recorded choice.  The generic redirect would delete/rewrite the
      -- valid final output and mis-handle a self-referencing result.
      caCheck = mode == Check && isCaResolved && isCaContent
      outPaths = map outputPath (Map.elems (outputs drv))
      -- C++ has no chroot build on GNU/Hurd (CHROOT_ENABLED is 0 there), so
      -- it takes the plain spawn path even when useChroot is set.  Mirror
      -- that here; the guest service also passes --disable-chroot.
#if defined(gnu_HOST_OS)
      sandboxed = False
#else
      sandboxed = settingBool "build-use-sandbox" True settings && not isBuiltin
#endif
  -- C++ startBuilder, without a chroot: HOME has to be a directory which is
  -- not there, or builds would read what another left in it.  A plain error:
  -- it ends the request.
  unless sandboxed $ do
    present <- pathExists homeDirectory
    when present $ throwIO (storeError
      ("directory `" ++ C.unpack homeDirectory ++ "' exists; please remove it"))
  -- C++ DerivationGoal::tryToBuild and startBuilder: a normal build leaves
  -- the outputs that are valid already alone and builds the others.  In the
  -- sandbox the builder writes every output inside it, and only the others
  -- come out.  Without it, the valid outputs are redirected by hash
  -- rewriting, the builder writes them elsewhere, and the others are
  -- rewritten back before they are registered, as in C++ (addHashRewrite,
  -- prepareGoonixBuilder).  The same holds for a content-addressed derivation,
  -- whose outputs to build are tokens or paths of its own, and whose valid
  -- selected outputs are kept (C++ finaliseGoonixOutputs works on the
  -- missing paths only).  A repair likewise leaves alone the outputs that are
  -- as registered (C++ builds the damaged and the missing ones).
  valid <- case mode of
    Normal -> filterM (isValidPath store) outPaths
    Repair -> filterM (pathContentsGood store) outPaths
    Check -> pure []
  -- An output that the database has is not removed to make room for the build:
  -- what is built for it goes beside it and takes its place only once it has
  -- passed every check.
  beside <- if mode /= Repair then pure [] else do
    registered <- filterM (isValidPath store) [path | path <- outPaths, path `notElem` valid]
    pure [(path, redirectOutput store drvPath path) | path <- registered]
  let location path = fromMaybe path (lookup path (if mode == Check then checks else beside))
      -- A check puts every output somewhere else, but for the content outputs
      -- of a content-addressed derivation: those are built at their tokens.
      -- In the sandbox the builder still writes them at their own paths, as in
      -- C++, and only the copies are elsewhere.  A builder that is told another
      -- path can put it where it cannot be found again, for example in a
      -- compressed manual page, and then the check would find a difference
      -- which is none.
      checked = if caCheck then [outputPath out | out <- Map.elems (outputs drv), not (B.null (outputHash out))]
        else outPaths
      checks = [(path, redirectOutput store drvPath path) | path <- checked]
      rewrites = if sandboxed then [] else [(path, redirectOutput store drvPath path) | path <- valid] ++ beside
      redirected = if mode == Check then [fromMaybe path (lookup path checks) | path <- outPaths]
        else [path | path <- outPaths, path `notElem` valid, path `notElem` map fst beside]
          ++ map snd (if sandboxed then beside else rewrites)
      replacements = zip outPaths redirected
      actualDrv = replaceDerivationPaths (if mode == Check && not sandboxed then checks else rewrites) drv
  -- Also where --check builds them a second time, so that a collection that
  -- runs meanwhile leaves them.
  mapM_ (appendTempRoot rootFd) (outPaths ++ redirected)
  inputRoots <- derivationInputs store drvPath drv
  mapM_ (appendTempRoot rootFd) (Set.toList inputRoots)
  -- A repair rebuilds what is valid; nothing else removes a valid path.
  withWritableStore (storeDirectory store) $
    mapM_ (if mode == Repair then deleteTree else deleteUnregistered store) redirected
  -- The builder's processes: in the sandbox they end with its process
  -- namespace.  Without it they are the build user's, or, with no build users,
  -- the process group of the builder.  While some of them may be left, what
  -- they can reach is not removed, given away or registered.
  builderGroup <- newIORef Nothing
  processesLeft <- newIORef Nothing
  -- A build that ends without removing the directory has failed.
  (outer, work) <- mask_ $ do
    directories@(outer, work) <- makeBuildDirectory store sandboxed buildUser
    atExit $ unlessLeft processesLeft $ if keepFailed settings
      then keepBuildDirectory (traceNotice trace) sandboxed (clientUser settings) buildUser outer work
      else removeBuildDirectory outer
    pure directories
  -- However the build ends, what it was making and has not made valid goes:
  -- what a failed builder wrote in the store without the sandbox, where C++
  -- leaves it until it builds or collects there again, and copies that were
  -- not registered.  The builder's processes are ended first, and the
  -- outputs' locks are held, so that a path that is valid here stays.  One
  -- that the registration made valid stays too, as in C++, also when the
  -- request is cancelled after that.
  forM_ (redirected ++ map (besidePath (storeDirectory store) "copy") redirected) $ \path ->
    atExit $ unlessLeft processesLeft $
      withWritableStore (storeDirectory store) (deleteUnregistered store path)
  -- C++ startBuilder: a derivation it cannot start as asked is rejected for
  -- good (BuildError, InputRejected).  As there, the reference graphs are
  -- written before the directory is handed to the build user.
  prepareReferenceGraphs store work drv `catch` \(StoreError message _) -> do
    traceError trace message
    traceFailed trace drvPath ("0 " ++ C.unpack message)
    throwIO (GoalFailure message True False)
  forM_ buildUser $ \user ->
    Files.setOwnerAndGroup work (fromIntegral (buildUserUid user)) (fromIntegral (buildUserGid user))
  -- goonix: materialise the embedded builder files (__files) into the build
  -- directory and point $NIX_BUILD_TOP/<name> arguments at the HOST work path
  -- (C++ materialiseGoonixFiles uses tmpDirInSandbox, which equals tmpDir when
  -- there is no chroot; with a chroot the spawn rewrites the prefix, below).
  materialisedArgs <- materialiseGoonixFiles drv (args actualDrv) work work
  let materialisedDrv = actualDrv { args = materialisedArgs }
  env <- builderEnvironment store settings work materialisedDrv
  logPath <- buildLogPath settings store drvPath
  -- The log is closed however the goal ends, also where it is stopped from
  -- outside, as C++ closes it where it destroys a goal.  Not while the copy of
  -- the output of processes that are left has it.
  logHandedOver <- newIORef False
  logHandle <- mask_ $ do
    writer <- openLog settings logPath
    atExit $ readIORef logHandedOver >>= \handedOver -> unless handedOver (closeLog writer)
    pure writer
  -- C++ execBuilderOrBuiltin (nix/libstore/build.cc): a builder whose
  -- platform is not the daemon's own and names another operating system
  -- kernel is never executed (the ELF would look native and crash); the
  -- exec phase fails with the platform message.  Builtins take the
  -- builtin branch first and are not checked.  Same-kernel targets are
  -- still tried, so binfmt_misc emulation works as in C++.
  let thisSystem = daemonSystem settings
      platformMessage = "a `" ++ C.unpack (platform drv) ++ "' is required to build `"
        ++ C.unpack drvPath ++ "', but I am a `" ++ C.unpack thisSystem ++ "'"
      rejected = not isBuiltin
        && not (sameOperatingSystemKernel (platform drv) thisSystem)
        && not (canBuildLocally settings (platform drv))
  when rejected $ do
    let unsupported = if printBuildTrace settings
          then C.pack ("@ unsupported-platform " ++ C.unpack drvPath ++ " " ++ C.unpack (platform drv) ++ "\n")
          else ""
        setupMessage = C.pack ("while setting up the child process: in phase exec: " ++ platformMessage ++ "\n")
        logBytes = unsupported <> setupMessage
        builderFailure = "builder for `" ++ C.unpack drvPath ++ "' failed with exit code 1"
    writeLog logHandle logBytes
    closeLog logHandle
    -- C++ forwards what the builder writes to the client's build output.
    traceOutput trace logBytes
    traceError trace (C.pack builderFailure)
    traceFailed trace drvPath ("1 " ++ builderFailure)
    when (mode == Normal && settingBool "build-cache-failures" False settings && not (isFixedOutput drv)) $
      mapM_ (registerFailedPath store . outputPath) (Map.elems (outputs drv))
    -- C++ buildDone: a fixed-output failure is transient, any other one
    -- permanent; neither is a timeout.
    throwIO (GoalFailure (C.pack builderFailure) (not (isFixedOutput drv)) False)
  let waiting message = do
        let line = C.pack ("guix-daemon: " ++ message)
        logLine line
        traceNotice trace (line <> "\n") `catch` \(_ :: SomeException) -> pure ()
      endBuilderProcesses = do
        outcome <- try $ uninterruptibleMask_ $ case buildUser of
          Just user -> killUserSaying waiting user
          Nothing -> readIORef builderGroup >>= mapM_ (endProcessGroupSaying waiting)
        case outcome of
          Right () -> pure ()
          Left (exception :: SomeException) -> do
            said <- readIORef processesLeft
            let failure = C.unpack (failureText exception)
            writeIORef processesLeft (Just failure)
            when (isNothing said) $ do
              let message = C.pack ("guix-daemon: " ++ failure ++ "; what this build made is left as it is")
              logLine message
              traceNotice trace (message <> "\n") `catch` \(_ :: SomeException) -> pure ()
      -- Without build users the builder's group is found by its number, which
      -- is nobody else's while the builder is not reaped.
      waitForGroupLeader pid = do
        watched <- waitEndedNonBlocking (fromIntegral pid)
        when watched $ endBuilderProcesses >> writeIORef builderGroup Nothing
        status <- waitForSandbox pid
        unless watched $ endBuilderProcesses >> writeIORef builderGroup Nothing
        pure status
  (readFd, writeFd) <- createPipeCloseOnExec
  writeHandle <- fdToHandle writeFd
  readHandle <- fdToHandle readFd
  hSetBinaryMode readHandle True
  guixProgram' <- C.unpack <$> guixProgram
  let command = if "builtin:" `B.isPrefixOf` builder drv
        then proc guixProgram' ["perform-download", C.unpack drvPath, C.unpack (outputPath (outputs actualDrv Map.! "out"))]
        else proc (C.unpack (builder drv)) (map C.unpack materialisedArgs)
  -- A child that failed before it could execute anything is the daemon's
  -- failure, not the build's: C++ throws the line it read as a plain Error,
  -- with no trace of a build.
  let setupFailed :: ByteString -> ByteString -> IO a
      setupFailed message logText = do
        writeLog logHandle logText
        closeLog logHandle
        hClose readHandle
        throwIO (StoreError (C.dropWhileEnd (== '\n') message) 1)
  -- Also for a builder that cannot be started: this releases what beginUser
  -- noted, and runs before the build directory is removed.
  mask_ $ mapM_ beginUser buildUser >> atExit endBuilderProcesses
  (childPid, wait, sandbox, sandboxOutputs, execFailure) <-
    try (mask $ \restore -> do
    spawned <- if sandboxed
      then spawnSandboxedBuilder atExit buildUser settings store work drvPath actualDrv command env writeFd
      else do
        -- As in builtins.cc, the downloader inherits the daemon's environment,
        -- plus NIX_STORE (for strip-store-file-name) and _NIX_OPTIONS (the packed
        -- settings), which C++ builtinDownload sets before exec (builtins.cc:49-52).
        inherited <- if isBuiltin then getEnvironment else pure []
        let childEnvironment = if isBuiltin
              then inherited ++ [("NIX_STORE", C.unpack (storeDirectory store)),
                                 ("_NIX_OPTIONS", C.unpack (packSettings settings))]
              else env
        case cmdspec command of
          RawCommand executable arguments ->
            spawnDirectBuilder buildUser (if isBuiltin then Nothing else Just (storeDirectory store))
              executable arguments childEnvironment work writeFd >>= traverse (\(pid, line) -> do
                when (isNothing buildUser) $ writeIORef builderGroup (Just pid)
                pure (pid, maybe (waitForGroupLeader pid) (const (waitForSandbox pid)) buildUser, Nothing, [], line))
          ShellCommand _ -> throwIO (storeError "shell builders are not supported")
    let handler = either (const (pure ())) (\(pid, _, _, _, _) -> killBuilder pid) spawned
    -- The child exists before this handler is installed only while masked.
    -- Cancellation after this point cannot orphan it in the fork/wait gap.
    restore (pure spawned) `onException` handler)
    >>= \case
      Left (exception :: IOException) -> do
        -- The daemon's own preparation failed, not the build (C++ SysError in
        -- startBuilder): the error is the answer, and nothing is remembered.
        hClose writeHandle
        hClose readHandle
        closeLog logHandle
        throwIO exception
      Right (Left line) -> do
        hClose writeHandle
        setupFailed line line
      Right (Right spawned) -> pure spawned
  -- The builder that the direct spawn could not execute: C++'s line goes where
  -- the builder's output would, and the child ends with status 1.
  unless (B.null execFailure) $ B.hPut writeHandle execFailure >> hFlush writeHandle
  hClose writeHandle
  -- The sandbox helper says whether its setup succeeded before anything of the
  -- builder can be read.
  early <- if isNothing sandbox then pure [] else
    (awaitSetup readHandle `onException` (killBuilder childPid >> wait)) >>= \case
      Right warnings -> pure warnings
      Left (message, logText) -> do
        killBuilder childPid
        _ <- wait
        setupFailed message logText
  -- A client that is gone fails this; nobody would wait for the builder.
  traceStarted trace drvPath (platform drv) logPath childPid
    `onException` (killBuilder childPid >> wait)
  forM_ early $ \line -> writeLog logHandle line >> traceOutput trace line
  lastOutput <- getPOSIXTime >>= newIORef
  drained <- newEmptyMVar
  (admit, logPassed) <- newLogLimit settings (killBuilder childPid)
  -- What still holds the log when the builder and its processes are gone is
  -- no part of the build: a process which was given the descriptor, or,
  -- without build users and sandbox, one which left the builder's group, where
  -- nothing finds it.  The rest of the log is waited for only for a while, from
  -- when this says.  C++ waits for its end.
  builderGone <- newIORef Nothing
  abandoned <- newIORef False
  _ <- forkIO $ (copyLog childPid (settingBool "multiplexed-build-output" False settings) readHandle logHandle trace lastOutput admit (Just builderGone)
    >>= writeIORef abandoned . not) `finally` putMVar drained ()
  (status, timeoutReason) <- traceHolding trace (HeldChild childPid)
    (waitForBuilder settings childPid wait lastOutput `onException` killBuilder childPid)
  -- As C++ buildDone, which ends the build user's processes there, before the
  -- end of the log is waited for: they can hold it open.  The builder's status
  -- is taken by now, so that the SIGKILL the Hurd shows for what is ended
  -- this way cannot pass for the builder's.
  endBuilderProcesses
  getPOSIXTime >>= writeIORef builderGone . Just
  left <- readIORef processesLeft
  case left of
    Nothing -> do
      takeMVar drained `onException` hClose readHandle
      givenUp <- readIORef abandoned
      -- Who it is can be asked only while our end is open.
      holders <- if givenUp then pipeWriters readFd else pure []
      hClose readHandle
      when givenUp $ do
        let who = if isNothing buildUser && not sandboxed
              then "a process that outlived the builder" else "a process outside the build"
            note = C.pack ("guix-daemon: " ++ who ++ " holds its log open; no more of it is taken\n")
        logLine (C.pack ("guix-daemon: " ++ who ++ " holds the log of " ++ C.unpack drvPath ++ " open: "
          ++ (if null holders then "/proc does not show which" else intercalate ", " (take 8 holders))))
        writeLog logHandle note
        traceNotice trace note `catch` \(_ :: SomeException) -> pure ()
      closeLog logHandle
    -- What is left can keep the log open; it is closed when they let go, or
    -- when that has taken too long.
    Just _ -> do
      _ <- forkIO (takeMVar drained >> hClose readHandle >> closeLog logHandle)
      writeIORef logHandedOver True
  -- C++ ends the goal where the log passes its limit, as it does for a time
  -- limit, whatever the builder does next.
  passed <- logPassed
  let stopped = if passed && isNothing timeoutReason then Just "log limit" else timeoutReason
  case if isJust stopped then Exited (ExitFailure 1) else status of
    Exited ExitSuccess -> do
      -- Processes that cannot be ended are the daemon's trouble, not the
      -- build's (C++ killUser raises a plain Error): nothing is remembered.
      forM_ left $ \reason -> do
        let message = reason ++ "; nothing of this build is registered or removed"
        traceFailed trace drvPath ("1 " ++ message)
        throwIO (storeError message)
      -- The sandbox output copy is part of registration: a builder that exits
      -- 0 without producing an output fails here, and the failure must reach
      -- the client as "@ build-failed drv - 1 <msg>" (C++ checks the output in
      -- registerOutputs, build.cc:3196, inside the traced try/catch).  Throwing
      -- outside the try lost the trace and the client saw only @ build-started.
      registration <- try $ do
        -- C++ registerOutputs, and its copy of what a fixed-output builder
        -- made: what a build made is checked and put in the store as new files
        -- that are as the store keeps them.  Validity is asked again before
        -- anything is removed to make room for a copy.
        -- Where an output of a repair is registered already, what was built
        -- for it goes beside it.
        let toCopy = case sandbox of
              Just (_, root) -> [(location path, root <> path) | path <- sandboxOutputs, path `notElem` valid]
              Nothing -> [(location path, location path) | path <- if mode == Check then redirected
                                                                   else [path | path <- outPaths, path `notElem` valid]]
        forM_ toCopy $ \(path, made) -> do
          registered <- isValidPath store path
          unless registered $ withWritableStore (storeDirectory store) $ case sandbox of
            Just _ -> do
              deleteTree path
              found <- copyOutput buildUser path made path
              unless found $ reject ("builder for `" ++ C.unpack drvPath ++ "' failed to produce output path `" ++ C.unpack path ++ "'")
            -- The builder made it in its place: the copy is made beside that
            -- and then takes it.
            Nothing -> do
              let copy = besidePath (storeDirectory store) "copy" path
              appendTempRoot rootFd copy
              deleteUnregistered store copy
              found <- copyOutput buildUser path made copy `onException` deleteTree copy
              when found $ do
                deleteTree path
                Files.rename copy path
        -- Not left to the end: the copies take room until then.
        forM_ sandbox (removeSandbox . fst)
        if mode == Check
          then do
            if caCheck
              then checkCaBuiltOutputs buildUser settings rootFd store trace originalPath drvPath drv checks
              else checkBuiltOutputs store drvPath replacements (keepFailed settings)
            pure []
          else do
            -- C++ registerOutputs, rewritesFromTmp: the redirected paths
            -- of the valid outputs back to theirs in what was built.
            unless (null rewrites) $ forM_ outPaths $ \path -> when (path `notElem` valid) $ do
              exists <- pathExists (location path)
              when exists $ rewriteNarPaths (location path)
                [(temporary, original) | (original, temporary) <- rewrites]
            let options = if lastRound then settings else setSetting "build-deduplicate" "false" settings
            (items, register) <- if isCaResolved
              then prepareCaBuiltOutputs atExit buildUser options rootFd store trace (mode == Repair) originalPath drvPath drv valid beside
              else prepareBuiltOutputs options store trace (mode == Repair) drvPath drv valid beside
            let result = [(itemPath item, itemHash item, itemReferences item) | item <- items]
            forM_ previous $ compareRound result (keepFailed settings && not isCaResolved)
            when lastRound register
            pure result
      result <- case registration of
        Left (exception :: SomeException)
          | Just (PlainError failure) <- fromException exception -> throwIO failure
          | otherwise ->
            -- What was made and is not valid goes at the end; an output that the
            -- registration made valid stays, as in C++.
            if isRejection exception
              -- C++ BuildError from registerOutputs: OutputRejected, neither
              -- permanent nor a timeout, and remembered like any failure.
              then buildFailed (C.unpack (failureText exception)) False False True
              else do
                -- No failure of the build (C++ SysError, or a cancelled
                -- request): the error passes through and nothing is remembered.
                when (isNothing (fromException exception :: Maybe SomeAsyncException)) $
                  traceFailed trace drvPath ("1 " ++ C.unpack (failureText exception))
                throwIO exception
        Right outputs' -> pure outputs'
      removeBuildDirectory outer
      when lastRound (traceSucceeded trace drvPath)
      pure result
    _ -> case stopped of
      Just reason -> buildFailed (timeoutMessage reason) False True False
      Nothing -> do
        -- C++ buildDone: a build that fails with the disk all but full may
        -- succeed later, so its failure is not a permanent one.
        full <- anyM nearlyFull [storeDirectory store, work]
        ended <- describeStatus status
        when full $ traceError trace "note: build failure may have been caused by lack of free disk space"
        buildFailed ("builder for `" ++ C.unpack drvPath ++ "' " ++ ended)
          (not (isFixedOutput drv) && not full) False (not full)
  where
    compareRound result retain before = unless (before == result) $ do
      let changed = [path | entry@(path, _, _) <- result, entry `notElem` before]
      case changed of
        [] -> reject ("outputs of `" ++ C.unpack drvPath ++ "' differ from previous round")
        path:_ -> do
          when retain $ withWritableStore (storeDirectory store) $ do
            let saved = path <> "-check"
            occupied <- isValidPath store saved
            unless occupied $ deleteTree saved >> Files.rename path saved
          reject ("output `" ++ C.unpack path ++ "' of `" ++ C.unpack drvPath
            ++ "' differs from previous round")

    -- Only what a check raised when it refused an output; a system call, the
    -- database or a helper which failed on the way judges nothing.
    isRejection exception = isJust (fromException exception :: Maybe Rejection)
    -- C++ Worker::waitForInput; the goal's name is "building of `DRV'".
    timeoutMessage "log limit" = logLimitMessage settings drvPath
    timeoutMessage reason = "building of `" ++ C.unpack drvPath ++ "' timed out after "
      ++ if reason == "silence timeout"
           then show (settingInt "build-max-silent-time" 0 settings) ++ " seconds of silence"
           else show (settingInt "build-timeout" 0 settings) ++ " seconds"
    nearlyFull path = B.useAsCString path $ \path' -> (/= 0) <$> c_less_free_than path' (8 * 1024 * 1024)
    anyM check = foldM (\found item -> if found then pure True else check item) False
    buildFailed failure permanent timedOut remember = do
      -- C++ prints each failed goal's message and traces it; the request's
      -- answer then only names the goals.
      traceError trace (C.pack failure)
      -- goonix: the C++ goal traces "@ build-failed drv - 1 e.msg()"
      -- (build.cc:1531), so the failure detail reaches the client's
      -- build-output port; the client matches (build-failed drv . _) and
      -- ignores the extra fields.  A bare "builder failed" hid why a CA
      -- output was rejected (deep-scan/opaque/placeholder diagnostics).
      traceFailed trace drvPath (if timedOut then "timeout" else "1 " ++ failure)
      when (mode == Normal && remember && settingBool "build-cache-failures" False settings && not (isFixedOutput drv)) $
        mapM_ (registerFailedPath store . outputPath) (Map.elems (outputs drv))
      throwIO (GoalFailure (C.pack failure) permanent timedOut)

foreign import ccall unsafe "string.h strsignal"
  c_strsignal :: CInt -> IO CString

foreign import ccall unsafe "goonix_less_free_than"
  c_less_free_than :: CString -> Word64 -> IO CInt

foreign import ccall unsafe "goonix_kill_builder"
  c_kill_builder :: CPid -> IO CInt

foreign import ccall safe "goonix_spawn_sandbox"
  c_spawn_sandbox :: CString -> CString -> CInt -> CGid -> Ptr CInt -> CString -> CSize -> IO CInt

foreign import ccall safe "goonix_spawn_builtin"
  c_spawn_builtin :: CString -> CString -> Ptr CString -> Ptr CString -> CString -> CInt -> CInt
                  -> CUid -> CGid -> Ptr CGid -> CInt -> Ptr CInt -> CString -> CSize -> IO CInt

-- | Make at DESTINATION a copy of what a build made at SOURCE for the output
-- PATH, as new files that are as the store keeps them.  False when nothing is
-- at SOURCE; what the store cannot hold, or the builder does not own, is
-- refused.  Without a build user anybody's file is taken, as in C++.
copyOutput :: Maybe BuildUser -> ByteString -> RawFilePath -> RawFilePath -> IO Bool
copyOutput buildUser path source destination =
  allocaBytes 4096 $ \which -> do
    result <- B.useAsCString source $ \from ->
      B.useAsCString destination $ \to ->
        c_copy_output from to (maybe (-1) (fromIntegral . buildUserUid) buildUser) which 4096
    Errno failure <- getErrno
    let output = "build output `" ++ C.unpack path ++ "'"
        named what = what . C.unpack <$> B.packCString which
        refused what = named what >>= reject
    case result of
      0 -> pure True
      1 -> pure False
      2 -> named (\file -> "file `" ++ file ++ "' of " ++ output ++ " has an unsupported type")
        >>= throwIO . PlainError . storeError
      3 -> refused (\file -> "invalid ownership on file `" ++ file ++ "' of " ++ output)
      4 -> refused (\file -> "there is a translator on `" ++ file ++ "' of " ++ output ++ "; rejecting this build output")
      5 -> reject ("suspicious ownership or permission on `" ++ C.unpack path ++ "'; rejecting this build output")
      _ -> ioError (ownFailure failure ("cannot copy " ++ output ++ ": errno=" ++ show failure))

foreign import ccall safe "goonix_copy_output"
  c_copy_output :: CString -> CString -> CInt -> CString -> CSize -> IO CInt

-- | Do ACTION unless processes of the builder are left, which LEFT tells.
unlessLeft :: IORef (Maybe String) -> IO () -> IO ()
unlessLeft left action = readIORef left >>= maybe action (const (pure ()))

-- | Remove what is at PATH unless it is a valid store path.
deleteUnregistered :: Store -> RawFilePath -> IO ()
deleteUnregistered store path = do
  registered <- isValidPath store path
  unless registered (deleteTree path)

topLevelStorePath :: Store -> RawFilePath -> RawFilePath
topLevelStorePath store path =
  storeDirectory store <> "/" <> C.takeWhile (/= '/') (B.drop (B.length (storeDirectory store) + 1) path)

spawnSandboxedBuilder :: (IO () -> IO ()) -> Maybe BuildUser -> Settings -> Store -> RawFilePath -> RawFilePath -> Derivation -> CreateProcess -> [(String, String)] -> Fd -> IO (Either ByteString (Int, IO ProcessStatus, Maybe (RawFilePath, RawFilePath), [RawFilePath], ByteString))
spawnSandboxedBuilder atExit buildUser settings store work drvPath drv command env (Fd logFd) = do
  helper <- do
    explicit <- getEnv "GUIX_SANDBOX"
    case explicit of
      Just path -> pure path
      Nothing -> do
        executable <- getExecutablePath
        pure (C.pack (takeDirectory executable) <> "/guix-sandbox")
  (sandboxDirectory, root) <- mask_ $ do
    directories@(directory, _) <- makeSandboxRoot store
    atExit $ do
      -- A builder of another user can outlive the helper that was killed.
      mapM_ killUser buildUser
      removeSandbox directory
    pure directories
  mkdirParents (root <> "/tmp")
  Files.setFileMode (root <> "/tmp") 0o1777
  hostUid <- fromIntegral <$> getEffectiveUserID
  hostGid <- fromIntegral <$> getEffectiveGroupID
  let (uid, gid) = maybe (hostUid, hostGid) (\user -> (buildUserUid user, buildUserGid user)) buildUser
      (insideUid, insideGid) = maybe (30001, 30000) (\user -> (buildUserUid user, buildUserGid user)) buildUser
      hostIdentities = hostUid == 0 && maybe False (const True) buildUser
      identityFlag = if hostIdentities then sandboxFlagHostIdentities else 0
      userNamespaceFlag = if hostIdentities then 0 else sandboxFlagUserNamespace
      lockMountsFlag = if hostIdentities then 0 else sandboxFlagLockMounts
  -- C++ startBuilder: with a build user the chroot's root is root:<build gid>.
  when hostIdentities $ Files.setOwnerAndGroup root 0 (fromIntegral gid)
  network <- fixedOutputNetwork settings drv
  kvmExists <- Files.fileExist "/dev/kvm"
  hostPtmx <- Files.fileExist "/dev/pts/ptmx"
  host <- Unistd.getSystemID
  hostKvm <- if kvmExists
    then Just . fileGroup <$> Files.getSymbolicLinkStatus "/dev/kvm"
    else pure Nothing
  let (networkFlags, slirpProgram, slirpFilter) = case network of
        Nothing -> (0, "", [])
        Just (program, ipv6, isolate) ->
          (sandboxFlagSlirpNetwork .|. (if ipv6 then sandboxFlagIpv6Network else 0) .|.
            (if isolate then sandboxFlagIsolateHostLoopback else 0),
            C.pack program, slirpSeccompFilter nativeArchitecture)
  inputs <- derivationInputs store drvPath drv
  closure <- Set.unions . map Set.fromList <$> mapM (referenceClosure store) (Set.toList inputs)
  let sandboxWork = "/tmp/guix-build-" <> storePathToName (storeDirectory store) drvPath <> "-0"
      program = case cmdspec command of
        RawCommand executable _ -> C.pack executable
        ShellCommand _ -> throwIO (storeError "shell builders are not supported") `seq` B.empty
      arguments = case cmdspec command of
        RawCommand executable args -> C.pack executable : map C.pack args
        ShellCommand _ -> []
      environment = map (\(name, value) -> (C.pack name, C.pack value)) env
      replaceWork path = if work `B.isPrefixOf` path then sandboxWork <> B.drop (B.length work) path else path
      -- goonix: __files arguments name the host work path; rewrite them to the
      -- inside path exactly as the environment (C++ tmpDirInSandbox).
      arguments' = map replaceWork arguments
      environment' = map (\(name, value) -> (name, replaceWork value)) (Map.toList (Map.fromList environment))
      -- C++ startBuilder's filesInChroot: a map from the path in the chroot
      -- to the path on the host, filled in this order, a later entry
      -- replacing an earlier one: build-chroot-dirs and
      -- build-extra-chroot-dirs, each INSIDE or INSIDE=OUTSIDE; the build
      -- directory; the input closure, read-only; without the outputs; then,
      -- unless /dev itself is one of them, the devices of a nearly empty
      -- /dev.  Whatever comes from the store is read-only.  The mounts are
      -- made in the order of their paths in the chroot.
      configured = filter (not . B.null) (C.words (setting "build-chroot-dirs" "" settings <> " " <> setting "build-extra-chroot-dirs" "" settings))
      chrootDirs = [ (inside, if B.null outside then path else B.drop 1 outside)
                   | path <- configured, let (inside, outside) = B.break (== 61) path ]
      requested = foldl (\entries (inside, outside, readOnly) -> Map.insert inside (outside, readOnly) entries) Map.empty
        ([(inside, outside, False) | (inside, outside) <- chrootDirs]
          ++ [(sandboxWork, work, False)]
          ++ [(path, path, True) | path <- Set.toList closure])
      withoutOutputs = foldr Map.delete requested (map outputPath (Map.elems (outputs drv)))
      hostDev = Map.member "/dev" withoutOutputs
      devices = if hostDev then [] else
        ["/dev/full"] ++ ["/dev/kvm" | kvmExists] ++ ["/dev/null", "/dev/random", "/dev/tty", "/dev/urandom", "/dev/zero"]
      inChroot = foldl (\entries path -> Map.insert path (path, False) entries) withoutOutputs devices
      mounts = [ BindMount source target (readOnly || storeDirectory store `B.isPrefixOf` source)
               | (target, (source, readOnly)) <- Map.toAscList inChroot ]
      -- Mount a devpts unless the host has no multiple-instance devpts or
      -- the administrator gave /dev/pts (C++ maybeMountDevpts).
      devptsFlag = if hostPtmx && not (Map.member "/dev/pts" inChroot) then sandboxFlagDevpts else 0
      -- C++ startBuilder's persona: PER_LINUX32 for i686-linux on x86_64 and
      -- armhf-linux on aarch64, UNAME26 with --impersonate-linux-2.6.
      thisSystem = daemonSystem settings
      hostIs wanted arch = thisSystem == wanted
        || (Unistd.systemName host == "Linux" && Unistd.machine host == arch)
      linux32 = (platform drv == "i686-linux" && hostIs "x86_64-linux" "x86_64")
        || (platform drv == "armhf-linux" && hostIs "aarch64-linux" "aarch64")
      uname26 = settingBool "build-impersonate-linux-26" False settings
        && platform drv `elem` ["i686-linux", "x86_64-linux"]
      personalityFlags = sandboxFlagPersonality
        .|. (if linux32 then sandboxFlagLinux32 else 0)
        .|. (if uname26 then sandboxFlagUname26 else 0)
        .|. (if settingBool "build-allow-aslr" False settings then sandboxFlagAllowAslr else 0)
      plan = SandboxPlan
        { planFlags = identityFlag .|. userNamespaceFlag .|. sandboxFlagMountNamespace .|.
          sandboxFlagNetworkNamespace .|. sandboxFlagPidNamespace .|. sandboxFlagIpcNamespace .|.
          sandboxFlagUtsNamespace .|. sandboxFlagChroot .|. sandboxFlagProc .|. devptsFlag .|.
          sandboxFlagDevshm .|. lockMountsFlag .|. sandboxFlagSetSid .|. sandboxFlagCloseFds .|.
          sandboxFlagChdir .|. sandboxFlagStdinFile .|. sandboxFlagClearGroups .|.
          personalityFlags .|. sandboxFlagOomSacrifice .|. sandboxFlagDropAmbient .|.
          -- A user namespace has capabilities over its mapped ids.  Apply the
          -- declared synthetic identity and plan groups as well as a real
          -- build user's; clearGroups alone cannot do so when setgroups is
          -- denied by an unprivileged uid/gid mapping.
          sandboxFlagSetIds .|. sandboxFlagSetupSuccess .|. networkFlags .|.
          -- Never a builtin builder here: those are not sandboxed.
          sandboxFlagStoreProgram
        , planProgram = program, planArguments = arguments', planEnvironment = environment'
        , planWorkingDirectory = sandboxWork, planStdinFile = "/dev/null"
        , planUid = insideUid, planGid = insideGid, planStdinFd = maxBound, planLogFd = maxBound
        , planGroups = maybe [] buildUserGroups buildUser, planCloseFds = []
        , planUidMapInside = insideUid, planUidMapOutside = uid
        , planGidMapInside = insideGid, planGidMapOutside = gid
        , planRoot = root, planStoreDirectory = storeDirectory store, planHostname = "localhost", planDomainname = "(none)"
        , planMounts = mounts
        , planSeccomp = []
        , planSlirpProgram = slirpProgram, planSlirpSeccomp = slirpFilter
        }
      planPath = planFile sandboxDirectory
  mkdirParents (root <> "/etc")
  B.writeFile (C.unpack (root <> "/etc/passwd"))
    (C.pack ("nixbld:x:" ++ show insideUid ++ ":" ++ show insideGid ++ ":Nix build user:/:/noshell\n") <> "nobody:x:65534:65534:Nobody:/:/noshell\n")
  B.writeFile (C.unpack (root <> "/etc/group"))
    (C.pack ("nixbld:!:" ++ show insideGid ++ ":\n"))
  -- C++ startBuilder writes this /etc/hosts for a build that is not
  -- fixed-output only; a fixed-output one gets the files below.
  unless (isFixedOutput drv) $
    B.writeFile (C.unpack (root <> "/etc/hosts")) "127.0.0.1 localhost\n::1 localhost\n"
  -- The nearly empty /dev of C++ startBuilder: its directories and links;
  -- the devices are mounted from the plan, and so are a tmpfs on /dev/shm
  -- and a devpts on /dev/pts.
  unless hostDev $ do
    mkdirParents (root <> "/dev/shm")
    mkdirParents (root <> "/dev/pts")
    Files.createSymbolicLink "/proc/self/fd" (root <> "/dev/fd")
    Files.createSymbolicLink "/proc/self/fd/0" (root <> "/dev/stdin")
    Files.createSymbolicLink "/proc/self/fd/1" (root <> "/dev/stdout")
    Files.createSymbolicLink "/proc/self/fd/2" (root <> "/dev/stderr")
  when (isFixedOutput drv) $ do
    forM_ ["/etc/services", "/etc/nsswitch.conf"] (copyEtcFile root)
    case network of
      Nothing -> forM_ ["/etc/hosts", "/etc/resolv.conf"] (copyEtcFile root)
      Just (_, _, isolate) -> do
        B.writeFile (C.unpack (root <> "/etc/resolv.conf")) "nameserver 10.0.2.3"
        if isolate
          then copyEtcFile root "/etc/hosts"
          else do
            hosts <- B.readFile "/etc/hosts" `catch` \(_ :: SomeException) -> pure "127.0.0.1 localhost\n::1 localhost\n"
            B.writeFile (C.unpack (root <> "/etc/hosts"))
              (replaceBytes "::1" "fd00::2" (replaceBytes "127.0.0.1" "10.0.2.2" hosts))
  -- The builder's whole environment, with what impureEnvVars took from the
  -- daemon's own: for the daemon alone.
  writePrivateBytes planPath (encodeSandboxPlan plan)
  withCString (C.unpack helper) $ \program' -> withCString (C.unpack planPath) $ \path' -> alloca $ \pidPointer ->
    withFailureLine $ \line lineSize -> do
      result <- c_spawn_sandbox program' path' logFd (maybe (-1) fromIntegral hostKvm) pidPointer line lineSize
      case result of
        0 -> do
          pid <- fromIntegral <$> peek pidPointer
          pure (Right (pid, waitForSandbox pid, Just (sandboxDirectory, root), map outputPath (Map.elems (outputs drv)), B.empty))
        1 -> Left <$> B.packCString line
        _ -> throwIO (storeError "cannot spawn sandbox helper")

-- | A buffer for the line that the C spawn shim words a failed child in.
withFailureLine :: (CString -> CSize -> IO a) -> IO a
withFailureLine action = allocaBytes size $ \line -> do
  pokeByteOff line 0 (0 :: Word8)
  action line (fromIntegral size)
  where size = 8192

-- | C++ reads one line of the child before "@ build-started": empty when the
-- setup succeeded, else why it failed (build.cc).  The sandbox helper may warn
-- before it does either.  'Left' holds the message and what to log.
awaitSetup :: Handle -> IO (Either (ByteString, ByteString) [ByteString])
awaitSetup handle = go []
  where
    go seen = do
      end <- hIsEOF handle
      if end
        then pure (Left (if null seen then ("unexpected EOF reading a line", "") else (B.concat (reverse seen), B.concat (reverse seen))))
        else do
          line <- C.hGetLine handle
          let whole = line <> "\n"
          if B.null line
            then pure (Right (reverse seen))
            else if "while setting up the child process" `B.isPrefixOf` line
              then pure (Left (whole, B.concat (reverse (whole : seen))))
              else go (whole : seen)

copyEtcFile :: RawFilePath -> RawFilePath -> IO ()
copyEtcFile root path =
  (B.readFile (C.unpack path) >>= \contents -> B.writeFile (C.unpack (root <> path)) contents)
    `catch` \(_ :: SomeException) -> pure ()

fixedOutputNetwork :: Settings -> Derivation -> IO (Maybe (FilePath, Bool, Bool))
fixedOutputNetwork settings drv
  | not (isFixedOutput drv) = pure Nothing
  | otherwise = do
      -- Lookup order: the GUIX_SLIRP4NETNS override, then the
      -- slirp4netns configure found (Goonix.Config.slirp4netns, an absolute
      -- store path in packaged builds, so a service's short PATH cannot
      -- hide it), then PATH.  A configured path that does not exist is
      -- skipped, not trusted, so PATH still gets its chance.
      envProgram <- lookupEnv "GUIX_SLIRP4NETNS"
      let configured = Config.slirp4netns
      configProgram <- if null configured || '/' `notElem` configured
        then pure Nothing
        else do exists <- Files.fileExist (C.pack configured); if exists then pure (Just configured) else pure Nothing
      pathProgram <- findExecutable "slirp4netns"
      let program = case envProgram of
            Just path | not (null path) -> Just path
            _ -> case configProgram of
                   Just path -> Just path
                   Nothing -> pathProgram
      tun <- Files.fileExist "/dev/net/tun"
      case (program, tun) of
        (Just path, True) -> do
          ipv6 <- hasGlobalIpv6
          pure (Just (path, ipv6, settingBool "build-isolate-host-loopback" False settings))
        _ -> do
          logLine (C.pack ("guix-daemon: fixed-output network access disabled "
            ++ "(GUIX_SLIRP4NETNS=" ++ maybe "<unset>" id envProgram
            ++ ", configured slirp4netns=" ++ (if null configured then "<none>" else configured)
            ++ ", PATH slirp4netns=" ++ maybe "<not found>" id pathProgram
            ++ ", /dev/net/tun=" ++ (if tun then "present" else "missing") ++ ")"))
          pure Nothing
  where
    hasGlobalIpv6 = do
      contents <- B.readFile "/proc/net/if_inet6" `catch` \(_ :: SomeException) -> pure ""
      pure (any (\line -> case C.words line of
        (_:_:_:scope:_) -> scope == "00" || scope == "40"
        _ -> False) (C.lines contents))

killBuilder :: Int -> IO ()
killBuilder pid = throwErrnoIfMinus1_ "kill builder" (c_kill_builder (fromIntegral pid))

waitForBuilder :: Settings -> Int -> IO ProcessStatus -> IORef POSIXTime -> IO (ProcessStatus, Maybe String)
waitForBuilder settings pid wait lastOutput = do
  started <- getPOSIXTime
  status <- newEmptyMVar
  reason <- newIORef Nothing
  _ <- forkIO (try wait >>= putMVar status)
  let total = settingInt "build-timeout" 0 settings
      silent = settingInt "build-max-silent-time" 0 settings
      stop why = do
        atomicWriteIORef reason (Just why)
        signalProcessGroup sigKILL (fromIntegral pid) `catch` \exception ->
          if isDoesNotExistError exception then pure () else throwIO exception
      watch = do
        threadDelay 100000
        now <- getPOSIXTime
        latest <- readIORef lastOutput
        if total > 0 && now - started >= fromIntegral total
          then stop "timeout"
          else if silent > 0 && now - latest >= fromIntegral silent
            then stop "silence timeout"
            else watch
  timer <- if total > 0 || silent > 0 then Just <$> forkIO watch else pure Nothing
  result <- takeMVar status
  mapM_ killThread timer
  why <- readIORef reason
  either (\(exception :: SomeException) -> throwIO exception)
    (\ended -> pure (if why /= Nothing then Exited (ExitFailure 1) else ended, why)) result

waitForSandbox :: Int -> IO ProcessStatus
waitForSandbox pid = do
  _ended <- waitEndedNonBlocking (fromIntegral pid)
  status <- waitProcessStatusNonBlocking (fromIntegral pid)
  case status of
    Just (Stopped _) -> waitForSandbox pid
    Just ended -> pure ended
    Nothing -> throwIO (storeError "cannot wait for sandbox helper")

-- | C++ statusToString (nix/libutil/util.cc), of a builder or hook that did
-- not succeed.
describeStatus :: ProcessStatus -> IO String
describeStatus status = case status of
  Exited (ExitFailure code) -> pure ("failed with exit code " ++ show code)
  Terminated signal _ -> do
    description <- c_strsignal (fromIntegral signal) >>= peekCString
    pure ("failed due to signal " ++ show signal ++ " (" ++ description ++ ")")
  _ -> pure "died abnormally"

-- | Spawn a non-sandboxed builder (a builtin such as guix perform-download, or
-- an ordinary builder when the sandbox is disabled) as the leased build user.
-- C++ runs builtins outside the chroot but "under a separate build user, though"
-- (build.cc:2555-2558): the child drops to the build user before exec.  A root
-- daemon that ran the builtin as root would be refused by perform-download
-- ("refusing to run with elevated privileges").  The C shim drops supplementary
-- groups, gid, then uid (C++ setIDsAction order) between fork and exec; with no
-- build user the child keeps the daemon's identity (C++ build-users-group empty).
-- | Start a builder without a sandbox.  STORE is the store directory for a
-- derivation's builder, which has to be in it, and Nothing for the program of
-- a builtin one.
spawnDirectBuilder :: Maybe BuildUser -> Maybe ByteString -> FilePath -> [String] -> [(String, String)] -> RawFilePath -> Fd -> IO (Either ByteString (Int, ByteString))
spawnDirectBuilder buildUser store executable arguments environment work (Fd logFd) = do
  let argv = executable : arguments
      envStrings = map (\(name, value) -> name ++ "=" ++ value) environment
      dropIds = maybe 0 (const 1) buildUser
      uid = maybe 0 (fromIntegral . buildUserUid) buildUser
      gid = maybe 0 (fromIntegral . buildUserGid) buildUser
      groups = maybe [] (map fromIntegral . buildUserGroups) buildUser
  withCString executable $ \program' ->
    maybe ($ nullPtr) (withCString . C.unpack) store $ \store' ->
    withMany withCString argv $ \argvPtrs ->
    withArray0 nullPtr argvPtrs $ \argv' ->
    withMany withCString envStrings $ \envPtrs ->
    withArray0 nullPtr envPtrs $ \env' ->
    withCString (C.unpack work) $ \work' ->
    withArray groups $ \groups' ->
    alloca $ \pidPointer -> withFailureLine $ \line lineSize -> do
      result <- c_spawn_builtin program' store' argv' env' work' logFd dropIds uid gid groups'
        (fromIntegral (length groups)) pidPointer line lineSize
      case result of
        0 -> do
          pid <- fromIntegral <$> peek pidPointer
          Right . (,) pid <$> B.packCString line
        1 -> Left <$> B.packCString line
        _ -> throwIO (storeError "cannot spawn builder")

-- | A new directory for a sandbox, and the root in it with the mode of the C++
-- chroot.  The sandbox helper takes write access from the root, which opens it
-- to all who can reach it: the outer directory is what keeps them out, as the
-- one C++ makes around its chroot.
makeSandboxRoot :: Store -> IO (RawFilePath, RawFilePath)
makeSandboxRoot store = do
  let parent = storeStateDirectory store <> "/build"
  mkdirParents parent
  pid <- getProcessID
  stamp <- getPOSIXTime
  serial <- atomicModifyIORef' buildDirectoryCounter (\n -> (n + 1, n))
  let path = parent <> "/" <> sandboxName (toInteger pid) (floor stamp) (toInteger serial)
  -- This unique name has never belonged to another builder.  Do not delete a
  -- directory before recreating it: another thread must never lose its root.
  root <- makeClosedDirectory path Nothing 0o750
  pure (path, root)

redirectOutput :: Store -> ByteString -> RawFilePath -> RawFilePath
redirectOutput store drvPath path =
  let prefix = storeDirectory store <> "/"
      name = B.drop (B.length prefix + 32) path
      digest = encodeBase32 (sha256 ("rewrite:" <> drvPath <> ":" <> path))
  in prefix <> B.take 32 digest <> name

replaceDerivationPaths :: [(ByteString, ByteString)] -> Derivation -> Derivation
replaceDerivationPaths replacements drv = drv
  { outputs = Map.map (\output -> output { outputPath = replace (outputPath output) }) (outputs drv)
  , args = map replace (args drv)
  , environment = Map.map replace (environment drv)
  }
  where
    replace bytes = foldl (\current (old, new) -> replaceBytes old new current) bytes replacements

replaceBytes :: ByteString -> ByteString -> ByteString -> ByteString
replaceBytes old new bytes = B.intercalate new (splitBytes old bytes)

splitBytes :: ByteString -> ByteString -> [ByteString]
splitBytes separator input = case B.breakSubstring separator input of
  (before, after) | B.null after -> [before]
                  | otherwise -> before : splitBytes separator (B.drop (B.length separator) after)

-- | What C++ registerOutputs raises as a plain Error, not a BuildError: an
-- output holds a file of a type the store cannot, or a check build made
-- something else than what is valid.  The request ends with that message, the
-- build is not traced as failed and nothing is remembered.
newtype PlainError = PlainError StoreError
  deriving Show

instance Exception PlainError where
  displayException (PlainError failure) = displayException failure

checkBuiltOutputs :: Store -> ByteString -> [(ByteString, ByteString)] -> Bool -> IO ()
checkBuiltOutputs store drvPath replacements retain = forM_ replacements $ \(original, temporary) -> do
  exists <- pathExists temporary
  unless exists $ reject ("builder for `" ++ C.unpack drvPath ++ "' failed to produce output path `" ++ C.unpack original ++ "'")
  -- Without the sandbox the builder ran with every output redirected, so one that
  -- embeds $out (e.g. the bootstrap Guile wrapper) or the path of a sibling
  -- output wrote their temporary paths into this one.  Rewrite all of them
  -- back to the originals before hashing, as the C++ daemon does with
  -- rewritesFromTmp, which holds every output's; otherwise the determinism
  -- check would spuriously report a difference.
  rewriteNarPaths temporary [(temporary', original') | (original', temporary') <- replacements]
  _ <- canonicaliseAndHash store temporary
  valid <- isValidPath store original
  if not valid
    then deleteTree temporary
    else do
      expected <- queryPathHash store original
      actual <- hashNar temporary
      if expected == hashDigest actual
        then deleteTree temporary
        else do
          when retain $ do
            deleteTree (original <> "-check")
            Files.rename temporary (original <> "-check")
          unless retain $ deleteTree temporary
          throwIO (PlainError (storeError ("derivation `" ++ C.unpack drvPath ++ "' may not be deterministic: output `" ++ C.unpack original ++ "' differs"
            ++ if retain then " from `" ++ C.unpack original ++ "-check'" else "")))

buildLogPath :: Settings -> Store -> ByteString -> IO RawFilePath
buildLogPath settings _ _ | not (settingBool "build-keep-logs" True settings) = pure B.empty
buildLogPath settings store drvPath = do
  -- C++ nixLogDir = canonPath(getEnv("GUIX_LOG_DIRECTORY", NIX_LOG_DIR))
  -- (globals.cc:63): the configured log directory (NIX_LOG_DIR, /var/log/guix),
  -- NOT the state directory.  The client looks there for `guix build --log-file`;
  -- a state-dir fallback (/var/guix/log/guix) made CI report "Could not find
  -- build log".  Canonicalised as C++ does.
  configured <- getEnv "GUIX_LOG_DIRECTORY"
  let base = canonPath (maybe (C.pack Config.logDirectory) id configured)
      basename = B.drop (B.length (storeDirectory store) + 1) drvPath
      suffix = case setting "build-log-compression" "gzip" settings of
        "none" -> ""
        "bzip2" -> ".bz2"
        _ -> ".gz"
      path = base <> "/drvs/" <> B.take 2 basename <> "/" <> B.drop 2 basename <> suffix
  mkdirParents (C.pack (takeDirectory (C.unpack path)))
  pure path

-- | A build log, and its handle while it is open.  The thread which copies a
-- builder's output can still be at work when the goal closes the log, so a
-- write after that is dropped and a second close does nothing.
data LogWriter = LogWriter CInt (MVar (Maybe (Ptr ())))

foreign import ccall safe "goonix_open_log"
  c_open_log :: CString -> CInt -> IO (Ptr ())
foreign import ccall safe "goonix_write_log"
  c_write_log :: Ptr () -> CInt -> Ptr a -> CSize -> IO CInt
foreign import ccall safe "goonix_close_log"
  c_close_log :: Ptr () -> CInt -> IO CInt

openLog :: Settings -> RawFilePath -> IO LogWriter
-- With --lose-logs the trace has an empty name and the writer is
-- closed from the start.  Output still goes to the client and counts
-- towards the limit.
openLog _ path | B.null path = LogWriter 0 <$> newMVar Nothing
openLog settings path = do
  let kind = logKind settings
  writer <- B.useAsCString path (\path' -> c_open_log path' kind)
  if writer == nullPtr
    then throwIO (storeError ("cannot open build log `" ++ C.unpack path ++ "'"))
    else LogWriter kind <$> newMVar (Just writer)

logKind :: Settings -> CInt
logKind settings = case setting "build-log-compression" "gzip" settings of
  "none" -> 0
  "bzip2" -> 2
  _ -> 1

writeLog :: LogWriter -> ByteString -> IO ()
writeLog (LogWriter kind state) bytes = withMVar state $ mapM_ $ \writer -> do
  result <- B.useAsCStringLen bytes $ \(pointer, length') ->
    c_write_log writer kind (castPtr pointer) (fromIntegral length')
  when (result < 0) (throwIO (storeError "cannot write build log"))

closeLog :: LogWriter -> IO ()
closeLog (LogWriter kind state) = mask_ $ do
  open <- modifyMVar state (\open -> pure (Nothing, open))
  forM_ open $ \writer -> do
    result <- c_close_log writer kind
    when (result < 0) (throwIO (storeError "cannot close build log"))

-- | C++ handleChildOutput: a builder's output counts against
-- build-max-log-size (0: no limit).  The first action of the result says
-- whether a piece of output is still within it; what passes it is neither
-- logged nor sent on, and ON_PASS runs the first time.  The second says
-- whether the limit was passed.
newLogLimit :: Settings -> IO () -> IO (ByteString -> IO Bool, IO Bool)
newLogLimit settings onPass = do
  written <- newIORef (0 :: Int)
  passed <- newIORef False
  let limit = settingInt "build-max-log-size" 0 settings
      admit bytes = do
        total <- atomicModifyIORef' written $ \before ->
          let after = before + B.length bytes in (after, after)
        if limit <= 0 || total <= limit then pure True else do
          first <- atomicModifyIORef' passed (\already -> (True, not already))
          when first onPass
          pure False
  pure (admit, readIORef passed)

logLimitMessage :: Settings -> ByteString -> String
logLimitMessage settings drvPath = "building of `" ++ C.unpack drvPath
  ++ "' killed after writing more than "
  ++ show (settingInt "build-max-log-size" 0 settings) ++ " bytes of log output"

-- | More than can still be on its way when a builder and its processes are
-- gone: a pipe holds 1 MiB at most, unless a privileged process made it larger,
-- and the daemon has read a little of it ahead.
stillOnTheWay :: Int
stillOnTheWay = 2 * 1024 * 1024

-- | Pass what the builder writes to its log on to the log and the client,
-- until the end of it or until ADMIT refuses a piece.  With BUILDERGONE, once
-- that says when the builder was ended, the end is waited for only while
-- output comes, and not for long at all: False when it is given up.  What was
-- written before that is all taken, however long the client makes it last.
copyLog :: Int -> Bool -> Handle -> LogWriter -> BuildTrace -> IORef POSIXTime -> (ByteString -> IO Bool) -> Maybe (IORef (Maybe POSIXTime)) -> IO Bool
copyLog pid multiplexed input output trace lastOutput admit builderGone = go 0 0
  where
    -- Since the builder and its processes were gone, TAKEN is what has been
    -- read and HELD how long it took to write that out.
    go taken held = do
      ready <- case builderGone of
        Nothing -> pure True
        -- At the end, the read says so.
        Just _ -> hWaitForInput input 200 `catch` \(exception :: IOException) ->
          if isEOFError exception || isClosedHandle exception then pure True else throwIO exception
      since <- maybe (pure Nothing) readIORef builderGone
      now <- getPOSIXTime
      latest <- readIORef lastOutput
      let givenUp gone
            -- Something is there, and it may be theirs, left by a client which
            -- did not read: the time it made us wait does not count, unless
            -- more has been taken than they can have left.
            | ready = now - gone >= 60 && (now - gone - held >= 60 || taken > stillOnTheWay)
            | otherwise = now - max gone latest >= 10 || now - gone >= 60
      if maybe False givenUp since then pure False
        else if ready then takeSome taken held else go taken held
    takeSome taken held = do
      -- The build thread closes this handle under us on client cancel
      -- (hClose in buildDerivationNow's onException path, then again after
      -- the drained wait).  A read racing that close fails IllegalOperation
      -- ("handle is closed" / "handle is not open for reading" - the latter
      -- observed on GNU/Hurd guest iter-20): on this call path the handle
      -- was a valid read handle when forked and nothing changes its mode,
      -- so that failure means EOF-by-cancellation, quietly.  Other read
      -- errors are real log failures and propagate.
      bytes <- B.hGetSome input 32768 `catch` \(exception :: IOException) ->
        if isClosedHandle exception then pure B.empty else throwIO exception
      if B.null bytes then pure True else do
        getPOSIXTime >>= writeIORef lastOutput
        within <- admit bytes
        if not within then pure True else do
          handed <- getPOSIXTime
          writeLog output bytes
          let prefix = if multiplexed
                then "@ build-log " <> C.pack (show pid) <> " " <> C.pack (show (B.length bytes)) <> "\n"
                else B.empty
          -- A vanished client fails the trace write with EPIPE: also EOF for
          -- the logger.  Any other trace failure propagates.
          traceOutput trace (prefix <> bytes) `catch` \(exception :: IOException) ->
            if isBrokenPipe exception then pure () else throwIO exception
          written <- getPOSIXTime
          since <- maybe (pure Nothing) readIORef builderGone
          case since of
            Nothing -> go taken held
            Just gone -> go (taken + B.length bytes) (held + max 0 (written - max gone handed))

-- | The processes which can write to the pipe behind a descriptor, each as
-- its number and name, as far as /proc shows them.
pipeWriters :: Fd -> IO [String]
pipeWriters pipe = unseen [] $ do
  inode <- Files.fileID <$> Files.getFdStatus pipe
  let target = C.pack ("pipe:[" ++ show inode ++ "]")
      writes directory descriptor = unseen False $ do
        link <- Files.readSymbolicLink (directory <> "/fd/" <> descriptor)
        if link /= target then pure False else do
          info <- B.readFile (C.unpack (directory <> "/fdinfo/" <> descriptor))
          -- The flags are in octal; their last two bits say how it is open.
          pure (or [ (fromEnum (C.last value) - fromEnum '0') `mod` 4 /= 0
                   | Just value <- map (B.stripPrefix "flags:") (C.lines info), not (B.null value) ])
  processes <- filter (C.all (\c -> c >= '0' && c <= '9')) <$> directoryEntries "/proc"
  fmap concat $ forM processes $ \process -> unseen [] $ do
    let directory = "/proc/" <> process
    holds <- directoryEntries (directory <> "/fd") >>= filterM (writes directory)
    if null holds then pure [] else do
      name <- unseen "?" (B.readFile (C.unpack (directory <> "/comm")))
      -- A process chooses its own name: it must not write lines of ours.
      let shown = [ if c >= ' ' && c <= '~' then c else '?' | c <- C.unpack (C.takeWhile (/= '\n') name) ]
      pure [C.unpack process ++ " (" ++ shown ++ ")"]
  where
    -- A process which has ended, or one which may not be looked at.
    unseen :: a -> IO a -> IO a
    unseen none action = action `catch` \(_ :: IOException) -> pure none

-- | The handle was closed under the reader (hGetBufSome's IllegalOperation
-- on a closed handle; GHC words it "handle is closed" or "handle is not
-- open for reading" depending on where the close lands - both observed).
-- Only applied to copyLog's read operation, whose handle is a valid read
-- handle by construction; the wording lives in ioe_description
-- (ioeGetErrorString is only the type's summary, "illegal operation").
isClosedHandle :: IOException -> Bool
isClosedHandle exception =
  ioe_type exception == IllegalOperation &&
  any (`isInfixOf` ioe_description exception)
    ["handle is closed", "handle is not open"]

-- | EPIPE: the trace consumer (the client) went away mid-build.
isBrokenPipe :: IOException -> Bool
isBrokenPipe exception = ioe_errno exception == Just (let Errno code = ePIPE in code)

-- | The builder's HOME, a directory which is not to exist.
homeDirectory :: ByteString
homeDirectory = "/homeless-shelter"

builderEnvironment :: Store -> Settings -> RawFilePath -> Derivation -> IO [(String, String)]
builderEnvironment store settings work drv = do
  let base = [("PATH", "/path-not-set"), ("HOME", C.unpack homeDirectory),
              ("NIX_STORE", C.unpack (storeDirectory store)),
              ("NIX_BUILD_CORES", show (settingInt "build-cores" 0 settings))]
#if defined(gnu_HOST_OS)
              -- Up to glibc 2.42, malloc keeps lists of small free blocks
              -- (fastbins) which it changes without its lock, by atomic
              -- instructions.  On the Hurd they are atomic only in the first
              -- thread: _hurd_tls_new does not set multiple_threads.  With
              -- several processors this destroys the heap of a program that
              -- frees memory in another thread, as Guile does after each
              -- garbage collection.  Builders use the glibc of their inputs,
              -- so the lists are turned off here.  A later glibc does not
              -- have them and ignores this.
              ++ [("GLIBC_TUNABLES", "glibc.malloc.mxfast=0")]
#endif
      -- goonix: goonix* and __files/__file:* are daemon metadata, never builder
      -- environment (C++ removeGoonixEnvironment).
      custom = map (\(key, value) -> (C.unpack key, C.unpack value)) (Map.toList (removeGoonixEnvironment (environment drv)))
      buildEnv = [("NIX_BUILD_TOP", C.unpack work), ("TMPDIR", C.unpack work),
                  ("TEMP", C.unpack work), ("TMP", C.unpack work),
                  ("TEMPDIR", C.unpack work), ("PWD", C.unpack work)]
  leaked <- if isFixedOutput drv
    then mapM (\name -> (C.unpack name,) . maybe "" C.unpack <$> getEnv name)
         (C.words (Map.findWithDefault "" "impureEnvVars" (environment drv)))
    else pure []
  pure (Map.toList (Map.fromList (base ++ custom ++ leaked ++ buildEnv)))

-- | Prepare the items and their registration, leaving out KEPT, the outputs that were valid
-- before it, which C++ registerOutputs leaves alone (missingPaths).  An output
-- in BESIDE was built at the place named there, and is put where its path is
-- once all of them have passed (C++ replaceValidPath).
prepareBuiltOutputs :: Settings -> Store -> BuildTrace -> Bool -> ByteString -> Derivation -> [RawFilePath] -> [(RawFilePath, RawFilePath)] -> IO ([Item], IO ())
prepareBuiltOutputs settings store trace repairing drvPath drv kept beside = do
  candidates <- outputReferenceCandidates store drvPath drv
  scanned <- forM [output | output <- Map.elems (outputs drv), outputPath output `notElem` kept] $ \output -> do
    let path = outputPath output
        built = fromMaybe path (lookup path beside)
    exists <- pathExists built
    unless exists $ reject ("builder for `" ++ C.unpack drvPath ++ "' failed to produce output path `" ++ C.unpack path ++ "'")
    -- As C++ registerOutputs, a fixed output is checked as the builder left
    -- it, before anything else reads it.
    when (not (B.null (outputHash output))) $ verifyFixedOutput trace output path built
    _ <- canonicaliseAndHash store built
    -- The hash comes with the references, before the files can be replaced
    -- by those of .links (C++ registerOutputs: scanForReferences, then
    -- optimisePath).
    (found, hash) <- scanReferences built candidates
    when (deduplicateOnRegistration settings) $ do
      when repairing $ dropDamagedLinks (storeDirectory store) built
      deduplicateTree (storeDirectory store) built
    let refs = Set.toList found
    enforceReferencePolicy store drv path refs
    size <- narSize built
    pure (path, Item path built hash size refs drvPath)
  -- C++ keeps self-references: scanForReferences searches the output's own
  -- path among the candidates (build.cc allPaths inserts drv.outputs) and
  -- registerValidPaths adds every reference, including the path itself
  -- (local-store.cc, no self-filter).  A self-referencing output (e.g. a
  -- `self -> $out` symlink) must report itself in queryReferences, as the
  -- grafts indirect-dependency test requires.
  let table = Map.fromList scanned
  order <- siblingOrder [(path, itemReferences item) | (path, item) <- scanned]
  let items = map (table Map.!) order
  pure (items, registerItems store (traceOutput trace) items)

-- | The outputs of one build in an order to register them in.  C++
-- registerValidPaths adds them together and then sorts them topologically,
-- refusing a cycle between them (nix/libstore/local-store.cc:977-1008,
-- topoSortPaths, nix/libstore/misc.cc:68).  registerPath adds one path whose
-- references must be valid already, so each output comes after the sibling
-- outputs it refers to.  A reference of an output to itself is no cycle.
siblingOrder :: [(ByteString, [ByteString])] -> IO [ByteString]
siblingOrder entries = reverse . snd <$> foldM (visit Set.empty) (Set.empty, []) (map fst entries)
  where
    table = Map.fromList entries
    visit visiting (done, acc) path
      | Set.member path done = pure (done, acc)
      | Set.member path visiting =
          reject ("cycle detected in the references of `" ++ C.unpack path ++ "'")
      | otherwise = do
          let siblings = [reference | reference <- Map.findWithDefault [] path table
                         , reference /= path, Map.member reference table]
          (done', acc') <- foldM (visit (Set.insert path visiting)) (done, acc) siblings
          pure (Set.insert path done', path : acc')

-- | goonix: register a resolved CA derivation's outputs (HS-11, C++
-- finaliseGoonixOutputs + goonixRegisterValidPaths).  Content outputs are
-- finalised from their token trees to content-addressed paths in sibling
-- dependency order; resolved/fixed outputs keep their paths.  Every realised
-- output becomes a signed permanent fact and the original derivation's choice.
-- | KEPT are the outputs that were valid before the build, which neither the
-- finalisation nor the registration touches (C++ finaliseGoonixOutputs and
-- registerOutputs work on the missing paths only).
prepareCaBuiltOutputs :: (IO () -> IO ()) -> Maybe BuildUser -> Settings -> Fd -> Store -> BuildTrace -> Bool
  -> ByteString -> ByteString -> Derivation -> [RawFilePath] -> [(RawFilePath, RawFilePath)] -> IO ([Item], IO ())
prepareCaBuiltOutputs atExit buildUser settings rootFd store trace repairing originalPath drvPath drv kept beside = do
  let storeDir = storeDirectory store
      addressing = addressingOf (Map.lookup "goonixAddressing" (environment drv))
      isContent = addressing == Right Content
      contentOutputs = [(output, out) | (output, out) <- Map.toList (outputs drv)
                       , B.null (outputHash out), outputPath out `notElem` kept]
  -- allPaths: the input closure plus every output path (C++ goonixInputPaths).
  allPaths <- goonixReferenceCandidates store drv
  content <- if not isContent || null contentOutputs then pure [] else do
    order <- filter ((`notElem` kept) . snd) <$> contentAddressedOrder drv allPaths
    (_, finaliseds) <- foldM (finaliseOne allPaths) (Map.empty, Map.empty) order
    let made = [(output, finaliseds Map.! token) | (output, token) <- order]
    accepted <- if repairing then filterM rebuiltAsBefore made else pure made
    pure [(output, Item path path (finalNarHash info) (finalNarSize info) (finalReferences info) drvPath)
         | (output, info) <- accepted, let path = finalPath info]
  -- Resolved-addressed and fixed outputs are ordinary registrations, but they
  -- too become facts and choices of the original derivation.
  ordinary <- fmap concat $ forM [(output, out) | (output, out) <- Map.toList (outputs drv)
                                  , outputPath out `notElem` kept] $ \(output, out) -> do
    let path = outputPath out
    alreadyFinalised <- case addressing of
      Right Content | B.null (outputHash out) -> pure True
      _ -> pure False
    if alreadyFinalised then pure [] else do
      let built = fromMaybe path (lookup path beside)
      exists <- pathExists built
      unless exists $ reject ("builder for `" ++ C.unpack drvPath ++ "' failed to produce output path `" ++ C.unpack path ++ "'")
      -- As C++ registerOutputs, a fixed output is checked as the builder left
      -- it, before anything else reads it.
      when (not (B.null (outputHash out))) $ verifyFixedOutput trace out path built
      _ <- canonicaliseAndHash store built
      (refs, hash) <- scanReferences built allPaths
      when (deduplicateOnRegistration settings) $ do
        when repairing $ dropDamagedLinks storeDir built
        deduplicateTree storeDir built
      enforceReferencePolicy store drv path (Set.toList refs)
      size <- narSize built
      pure [(output, Item path built hash size (Set.toList refs) drvPath)]
  -- Like goonixRegisterValidPaths, publish the entire set in one
  -- transaction.  A fact or choice must never name an output from a
  -- registration that rolled back.
  let entries = content ++ ordinary
      table = Map.fromList [(itemPath item, item) | (_, item) <- entries]
  order <- siblingOrder [(path, itemReferences item) | (path, item) <- Map.toList table]
  let items = map (table Map.!) order
      register = do
        registerItems store (traceOutput trace) items
        forM_ entries $ \(output, item) ->
          recordGoonixOutput store originalPath drvPath output (itemPath item) "local"
  pure (items, register)
  where
    -- A repair builds a content-addressed output for the path chosen for it:
    -- another result is not that item.  It fails when the chosen one is
    -- missing or damaged, and else leaves it and the choice as they are.
    rebuiltAsBefore (output, finalised) = do
      chosen <- chosenOutput (database store) originalPath output
      if B.null chosen || chosen == finalPath finalised then pure True else do
        good <- pathContentsGood store chosen
        unless good $ reject ("cannot repair `" ++ C.unpack chosen
          ++ "': its derivation now gives `" ++ C.unpack (finalPath finalised) ++ "'")
        pure False
    finaliseOne allPaths (finals, finaliseds) (output, token) = do
      finalised <- finaliseCaOutput atExit buildUser settings rootFd store repairing drvPath drv allPaths finals output token
      pure (Map.insert token (finalPath finalised) finals, Map.insert token finalised finaliseds)

-- | Finalise one content-addressed output token to its content-addressed path
-- (C++ finaliseContentOutput via finaliseOne): canonicalise, deep-scan when
-- configured, rewrite the token tree, enforce the reference policy.  Shared by
-- the normal registration and the --check rebuild.
finaliseCaOutput :: (IO () -> IO ()) -> Maybe BuildUser -> Settings -> Fd -> Store -> Bool -> ByteString -> Derivation
                 -> [ByteString] -> Map.Map ByteString ByteString -> ByteString -> ByteString -> IO Finalised
finaliseCaOutput atExit buildUser settings rootFd store repairing drvPath drv allPaths finals output token = do
  let storeDir = storeDirectory store
      name = storePathToName storeDir token
  exists <- pathExists token
  unless exists $ reject ("builder for `" ++ C.unpack drvPath ++ "' failed to produce output path `" ++ C.unpack token ++ "'")
  _ <- canonicaliseAndHash store token
  -- goonix: deep CA scan (C++ checkDeepOutput) before finalisation, when
  -- goonix-deep-scan is set.  Every output's self token is checked in the
  -- decompressed tree; a found token or helper failure aborts the build.
  let deepTokens = map selfToken (Map.keys (outputs drv))
      deepUser = fmap (\user -> (fromIntegral (buildUserUid user), fromIntegral (buildUserGid user))) buildUser
  checkDeepOutput settings token deepTokens deepUser (pure ())
  let damaged path = if repairing then not <$> pathContentsGood store path else pure False
  finalised <- mask $ \restore -> do
    info <- restore (finaliseContentOutput store storeDir token output name allPaths finals "" (appendTempRoot rootFd) damaged)
    -- The ordinary cleanup knows only the token.  Account for the new
    -- name as well until the whole round has been accepted.
    when (finalCreated info) $
      atExit (withWritableStore storeDir (deleteUnregistered store (finalPath info)))
    pure info
  enforceCaReferencePolicy store drv (finalPath finalised) token finals (finalReferences finalised)
  when (deduplicateOnRegistration settings) $ do
    when repairing $ dropDamagedLinks storeDir (finalPath finalised)
    deduplicateTree storeDir (finalPath finalised)
  pure finalised

-- | C++ bmCheck for a resolved CA derivation (build-ca.cc:300): rebuild each
-- content output at its logical token, finalise to the content-addressed path,
-- register it if new and record a "local-check" fact; if the rebuilt path
-- differs from the recorded choice, report non-reproducibility and keep both
-- records (the choice is preserved).  The generic hash-redirect check is NOT
-- used: it would delete/rewrite the valid final output.
checkCaBuiltOutputs :: Maybe BuildUser -> Settings -> Fd -> Store -> BuildTrace -> ByteString -> ByteString -> Derivation
                    -> [(RawFilePath, RawFilePath)] -> IO ()
checkCaBuiltOutputs buildUser settings rootFd store trace originalPath drvPath drv elsewhere = do
  allPaths <- goonixReferenceCandidates store drv
  order <- contentAddressedOrder drv allPaths
  (finals, _) <- foldM (checkOne allPaths) (Map.empty, Map.empty) order
  -- A fixed output in a CA derivation: verify what was built elsewhere; the
  -- valid one is left as it is.
  forM_ (Map.toList (outputs drv)) $ \(output, out) ->
    when (not (B.null (outputHash out))) $ do
      let path = fromMaybe (outputPath out) (lookup (outputPath out) elsewhere)
      exists <- pathExists path
      unless exists $ reject ("builder for `" ++ C.unpack drvPath ++ "' failed to produce output path `" ++ C.unpack path ++ "'")
      verifyFixedOutput trace out path path
  where
    checkOne allPaths (finals, seen) (output, token) = do
      finalised <- finaliseCaOutput (const (pure ())) buildUser settings rootFd store False drvPath drv allPaths finals output token
      let checkFinal = finalPath finalised
      valid <- isValidPath store checkFinal
      unless valid $
        registerPath store checkFinal (finalNarHash finalised) (finalNarSize finalised)
          (finalReferences finalised) drvPath
      -- The record alone: a check makes no choice.  A resolved derivation
      -- checked by itself has none, and would be compared with this result.
      recordBuild store drvPath output checkFinal "local-check" False
      (chosen, earlier) <- earlierResults store originalPath output
      -- C++ prints this as a line of its own: the build did not fail.
      case earlier of
        first : _ | checkFinal `notElem` earlier ->
          traceError trace ("goonix: `" <> originalPath
            <> "' is not reproducible: output `" <> output <> "' rebuilt to `"
            <> checkFinal <> "', " <> (if chosen then "choice" else "record")
            <> " is `" <> first <> "' (second record stored)")
        _ -> pure ()
      pure (Map.insert token checkFinal finals, Map.insert token finalised seen)

-- | contentOutputOrder for the content outputs alone: C++
-- finaliseGoonixOutputs passes over an output with a declared hash, whose
-- path is that hash's.
contentAddressedOrder :: Derivation -> [RawFilePath] -> IO [(ByteString, ByteString)]
contentAddressedOrder drv allPaths = contentOutputOrder drv
  { outputs = Map.filter (B.null . outputHash) (outputs drv) } allPaths ""

-- | C++ checkGoonixReferences: an output-name reference specifier names that
-- output's FINAL path (or the path being checked for the current token).
enforceCaReferencePolicy :: Store -> Derivation -> ByteString -> ByteString -> Map.Map ByteString ByteString -> [ByteString] -> IO ()
enforceCaReferencePolicy store drv path token finalOutputs references = do
  forM_ ["allowedReferences", "allowedRequisites", "disallowedReferences", "disallowedRequisites"] $ \attribute ->
    forM_ (Map.lookup attribute (environment drv)) $ \specification -> do
      let allowed = attribute `elem` ["allowedReferences", "allowedRequisites"]
          recursive = attribute `elem` ["allowedRequisites", "disallowedRequisites"]
      specified <- parseReferenceSpecifiers store drv final specification
      used <- if recursive
        then Set.fromList . concat <$> mapM (referenceClosure store) [r | r <- references, r /= path, r /= token]
        else pure (Set.fromList references)
      forM_ (Set.toList used) $ \reference ->
        when (Set.member reference specified /= allowed) $
          reject ("output (`" ++ C.unpack path ++ "') is not allowed to refer to path `" ++ C.unpack reference ++ "'")
  where
    final output
      | output == token = path
      | otherwise = Map.findWithDefault output output finalOutputs

-- | C++ registerOutputs: a fixed output must have the declared hash, and a
-- flat one is a regular file without execute permission.  On a hash
-- mismatch the client gets both hashes in a "@ hash-mismatch" trace before
-- the build fails, as C++ sends them (build.cc, printHash16or32: base16 for
-- MD5, nix-base32 otherwise); `guix build' prints them from that trace.
verifyFixedOutput :: BuildTrace -> DerivationOutput -> RawFilePath -> RawFilePath -> IO ()
verifyFixedOutput trace output path built = do
  algorithm <- either (throwIO . storeError) pure (algorithmFromName (if "r:" `B.isPrefixOf` outputHashAlgo output then B.drop 2 (outputHashAlgo output) else outputHashAlgo output))
  expected <- case decodeBase16 (outputHash output) of
    Right digest | B.length digest == digestLength algorithm -> pure digest
    _ -> throwIO (storeError ("invalid " ++ C.unpack (C.map toUpperAscii (algorithmName algorithm)) ++ " hash"))
  hash <- if "r:" `B.isPrefixOf` outputHashAlgo output
    then hashNarWithAlgorithm algorithm built
    else do
      -- C++ looks at what is there before it reads it.  A node with a
      -- translator on it is not a regular file; the daemon does not start it.
      look <- Plain.lookAt built
      let nonexecutableRegular = case look of
            Plain.PlainNode status ->
              Plain.plainRegularFile status && Plain.plainMode status .&. 0o100 == 0
            _ -> False
      unless nonexecutableRegular $
        reject ("output path `" ++ C.unpack path ++ "' should be a non-executable regular file")
      hashFile algorithm built
  when (hashDigest hash /= expected) $ do
    let printHash = case algorithm of
          MD5 -> encodeBase16
          _ -> encodeBase32
    traceHashMismatch trace path (outputHashAlgo output)
      (printHash expected) (printHash (hashDigest hash))
    reject ("hash mismatch for store item '" ++ C.unpack path ++ "'")
  where
    toUpperAscii character
      | character >= 'a' && character <= 'z' = toEnum (fromEnum character - 32)
      | otherwise = character

prepareReferenceGraphs :: Store -> RawFilePath -> Derivation -> IO ()
prepareReferenceGraphs store work drv =
  case Map.lookup "exportReferencesGraph" (environment drv) of
    Nothing -> pure ()
    Just fields -> do
      -- C++ startBuilder: the number of words before any of them is looked at.
      when (odd (length (C.words fields))) $ rejected
        ("odd number of tokens in `exportReferencesGraph': `" ++ C.unpack fields ++ "'")
      go (C.words fields)
      where
        rejected = throwIO . storeError
        inStore path = (storeDirectory store <> "/") `B.isPrefixOf` path
          && B.length path > B.length (storeDirectory store) + 1
        go (name:path:rest) = do
          -- C++ startBuilder: checkStoreName on the file name.
          either rejected pure (validateStoreName name)
          unless (inStore path) $ rejected
            ("`exportReferencesGraph' contains a non-store path `" ++ C.unpack path ++ "'")
          let root = topLevelStorePath store path
          valid <- isValidPath store root
          unless valid $ rejected
            ("`exportReferencesGraph' contains an invalid path `" ++ C.unpack root ++ "'")
          initial <- referenceClosure store root
          withOutputs <- foldM includeDerivationOutputs initial initial
          entries <- forM withOutputs $ \item -> do
            info <- queryPathInfo store item
            pure (item <> "\n\n" <> C.pack (show (length (infoReferences info))) <> "\n"
                  <> B.intercalate "\n" (infoReferences info)
                  <> if null (infoReferences info) then "" else "\n")
          B.writeFile (C.unpack (work <> "/" <> name)) (B.concat entries)
          go rest
        go _ = pure ()
        includeDerivationOutputs result item
          | not (".drv" `B.isSuffixOf` item) = pure result
          | otherwise = do
              bytes <- readPlainFile item
              parsed <- either (throwIO . storeError) pure (parseDerivation bytes)
              expanded <- mapM (referenceClosure store . outputPath) (Map.elems (outputs parsed))
              pure (Set.toAscList (Set.fromList (result ++ concat expanded)))

-- | C++ outputsSubstituted, for a derivation that is to be built: a goal for
-- every input derivation and a substitution goal for every source.
inputGoals :: Store -> Derivation -> IO [Dependency]
inputGoals store drv = do
  sources <- sourceDependencies store drv
  pure ([(input, selected, BuildJob) | (input, selected) <- Map.toList (inputDrvs drv)]
    ++ [(downloadJobId source, Set.empty, DownloadJob) | source <- sources])

-- | C++ outputsSubstituted schedules every direct input source, including a
-- source which is itself a symlink to another store item.  A valid path may
-- still have a missing reference, so include the whole known source closure.
sourceDependencies :: Store -> Derivation -> IO [ByteString]
sourceDependencies store drv = do
  let sources = Set.toList (inputSrcs drv)
  present <- mapM (isValidPath store) sources
  closures <- mapM (referenceClosure store) [path | (path, ok) <- zip sources present, ok]
  pure (Set.toList (Set.fromList (sources ++ concat closures)))

referenceClosure :: Store -> RawFilePath -> IO [RawFilePath]
referenceClosure store root = go Set.empty [root]
  where
    go seen [] = pure (Set.toAscList seen)
    go seen (path:rest)
      | Set.member path seen = go seen rest
      | otherwise = do
          references <- queryReferences store path
          go (Set.insert path seen) (rest ++ references)

-- | C++ checkRefs in registerOutputs (nix/libstore/build.cc).  The requisites
-- are the closures of the references other than the output itself, which is
-- not registered yet.
enforceReferencePolicy :: Store -> Derivation -> RawFilePath -> [RawFilePath] -> IO ()
enforceReferencePolicy store drv path references = do
  forM_ ["allowedReferences", "allowedRequisites", "disallowedReferences", "disallowedRequisites"] $ \attribute ->
    forM_ (Map.lookup attribute (environment drv)) $ \specification -> do
      let allowed = attribute `elem` ["allowedReferences", "allowedRequisites"]
          recursive = attribute `elem` ["allowedRequisites", "disallowedRequisites"]
      specified <- parseReferenceSpecifiers store drv id specification
      used <- if recursive
        then Set.fromList . concat <$> mapM (referenceClosure store) [r | r <- references, r /= path]
        else pure (Set.fromList references)
      forM_ (Set.toList used) $ \reference ->
        when (Set.member reference specified /= allowed) $
          reject ("output (`" ++ C.unpack path ++ "') is not allowed to refer to path `" ++ C.unpack reference ++ "'")

-- | C++ parseReferenceSpecifiers (nix/libstore/build.cc), and its copy in
-- checkGoonixReferences (nix/libstore/build-ca.cc): each token of the
-- attribute (split at tokenizeString's separators) is a store path by its
-- syntax (isStorePath: in the store directory, no slash after the item's
-- name), valid or not, or else the name of an output, which stands for what
-- FINAL gives for that output's path; anything else fails the build.
parseReferenceSpecifiers :: Store -> Derivation -> (ByteString -> ByteString) -> ByteString -> IO (Set.Set ByteString)
parseReferenceSpecifiers store drv final specification =
  foldM expand Set.empty (filter (not . B.null) (C.splitWith separator specification))
  where
    separator c = c == ' ' || c == '\t' || c == '\n' || c == '\r'
    expand specified token
      | either (const False) (const True) (storePath store token) = pure (Set.insert token specified)
      | Just out <- Map.lookup token (outputs drv) = pure (Set.insert (final (outputPath out)) specified)
      | otherwise = reject ("derivation contains an invalid reference specifier `" ++ C.unpack token ++ "'")


-- | Make OUTER, which other users cannot enter, and in it the directory "top"
-- with MODE, for what a builder gets; a builder can change that one, not
-- OUTER.  With GROUP, its members may search and list OUTER.  Returns the
-- inner directory.
makeClosedDirectory :: RawFilePath -> Maybe Word32 -> FileMode -> IO RawFilePath
makeClosedDirectory outer group mode = do
  Dir.createDirectory outer 0o700
  let inner = outer <> "/top"
  Dir.createDirectory inner mode
  forM_ group $ \gid -> do
    Files.setOwnerAndGroup outer (-1) (fromIntegral gid)
    Files.setFileMode outer 0o750
  pure inner

-- | The build directory, below one closed to other users; C++ startBuilder has
-- this for the sandbox, where the builder sees the inner one under a fixed
-- name and the outer one is the daemon's alone.  Without the sandbox the
-- builder reaches its directory by its whole name, so the build group may
-- search the outer one, and list it, as getcwd does on the Hurd; C++ has no
-- outer directory there.  Returns the outer and the inner one.
makeBuildDirectory :: Store -> Bool -> Maybe BuildUser -> IO (RawFilePath, RawFilePath)
makeBuildDirectory store sandboxed buildUser = do
  let parent = storeStateDirectory store <> "/build"
  mkdirParents parent
  pid <- getProcessID
  stamp <- getPOSIXTime
  serial <- atomicModifyIORef' buildDirectoryCounter (\n -> (n + 1, n))
  let outer = parent <> "/goonix-build-" <> C.pack (show pid) <> "-" <> C.pack (show (floor stamp :: Integer)) <> "-" <> C.pack (show serial)
  deleteTree outer
  work <- makeClosedDirectory outer (if sandboxed then Nothing else buildUserGid <$> buildUser) 0o700
  pure (outer, work)

{-# NOINLINE buildDirectoryCounter #-}
buildDirectoryCounter :: IORef Word
buildDirectoryCounter = unsafePerformIO (newIORef 0)

removeBuildDirectory :: RawFilePath -> IO ()
removeBuildDirectory = deleteTree

-- | C++ deleteTmpDir with --keep-failed, once the builder's processes are
-- gone.  No set-user-id, set-group-id or write-by-others bit stays in WORK,
-- which becomes readable, and the client's when that is a user other than
-- root and the daemon may give it away.  In the sandbox WORK then takes
-- OUTER's name; one that stays root's stays behind OUTER, closed.  Without the
-- sandbox it stays where the builder made it, so that the names the build
-- wrote down still hold, and OUTER is opened.
keepBuildDirectory :: (ByteString -> IO ()) -> Bool -> Maybe (Word32, Word32) -> Maybe BuildUser -> RawFilePath -> RawFilePath -> IO ()
keepBuildDirectory notice sandboxed client buildUser outer work = do
  -- On the Hurd even lstat starts a translator the builder put there.
  kind <- nodeKind work
  when (kind /= 0) $ do
    let builder = buildUserUid <$> buildUser
    -- C++ deleteTmpDir's words, which the manual quotes.  A client that is
    -- gone does not get them; the directory is kept all the same.
    notice ("note: keeping build directory `" <> (if sandboxed then outer else work) <> "'\n")
      `catch` \(_ :: SomeException) -> pure ()
    secureKeptTree work builder
    Files.setFileMode work 0o755
    case client of
      Just (uid, gid) | uid /= 0 -> do
        self <- getEffectiveUserID
        let owner = fromIntegral uid
            group = if gid == 0 then -1 else fromIntegral gid
        given <- try (giveKeptTree work builder owner group)
        case given of
          Left (exception :: IOException) ->
            logLine ("guix-daemon: cannot change the owner of `" <> work <> "': " <> C.pack (show exception))
          Right () -> pure ()
        when sandboxed $ do
          -- Moving a directory takes write access to it: C++ takes it back
          -- for a moment when the daemon is not root.
          let ours = self /= 0 && either (const False) (const True) given
              pivot = outer <> ".pivot"
          when ours $ Files.setOwnerAndGroup work self (-1)
          Files.rename outer pivot
          Files.rename (pivot <> "/top") outer
          when ours $ Files.setOwnerAndGroup outer owner group
          Dir.removeDirectory pivot
      _ -> pure ()
    unless sandboxed $ Files.setFileMode outer 0o755

