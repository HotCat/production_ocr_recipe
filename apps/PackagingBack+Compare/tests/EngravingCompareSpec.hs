{-# LANGUAGE OverloadedStrings #-}
module Main where
import EngravingCompare
import RuntimePaths
import Control.Concurrent
import qualified Control.Concurrent.Async
import Control.Exception (throwIO, bracket, bracket_)
import Control.Monad
import Data.IORef
import Data.List (isInfixOf)
import Control.Monad.Trans.Except (runExceptT)
import qualified Language.Scheme.Variables as Variables
import qualified Data.Map.Strict as Map
import qualified Data.Text as T
import qualified Language.Scheme.Core as Scheme
import Language.Scheme.Types (LispVal(..), CtrlHub(..))
import System.Timeout
import System.Directory
import System.Environment (lookupEnv, setEnv, unsetEnv)
import System.IO (openTempFile, hClose, IOMode(..))
import qualified Data.ByteString as B
import qualified Data.Text.Encoding as TE
import System.IO (hPutStr)
import qualified System.IO


assert label passed = unless passed (fail label)
within action = timeout 3000000 action >>= maybe (fail "async test timed out") pure
waitResult runtime = within loop where
  loop = pollComparison runtime >>= maybe (threadDelay 1000 >> loop) pure
passes preset raw = comparisonPassed (compareEngraving preset (Right raw))

main = do
  testPersistence
  testProductionPlotRing
  forM_ ["客服电话：96008", "客 服 电话 : 96008\n", "客服电话:96008"] $ \raw ->
    assert "Chinese text retained; layout and colon width ignored" (passes "客服电话：96008" raw)
  assert "mixed Chinese, Latin and punctuation preserved" (passes "客服电话：96008 / ABC-01" "客服电话:96008/ABC-01")
  forM_ ["客服电话：96008额外", "前缀客服电话：96008", "前缀客 服 电话:96008\n后缀"] $ \raw ->
    assert ("preset may occur at start, end or middle: " ++ raw) (passes "客服电话：96008" raw)
  forM_ ["96008", "客服电活：96008", "客服电话：96009", "客服电话：额外96008", "", " \n"] $ \raw ->
    assert ("reject changed, interrupted or missing preset: " ++ raw) (not (passes "客服电话：96008" raw))
  assert "substring matching is directional" (not (passes "前缀客服电话：96008" "客服电话：96008"))
  assert "Latin case is significant" (not (passes "客户 ABC" "客户 abc"))
  assert "punctuation cannot disappear" (not (passes "客服电话：96008" "客服电话96008"))
  assert "empty preset cannot pass" (not (passes " \n" ""))
  assert "empty preset cannot pass nonempty recognition" (not (passes " \n" "客服电话：96008"))
  assert "same preset may pass repeatedly without increment" (all (passes "客服电话：96008") (replicate 5 "客服电话：96008"))
  failure <- inspectEngravingWith (throwIO (userError "offline")) "客服电话：96008"
  assert "OCR failure rejects" (not (comparisonPassed failure) && "offline" `isInfixOf` comparisonDetail failure)
  called <- newIORef False
  blank <- inspectEngravingWith (writeIORef called True >> pure "wrong") " "
  didCall <- readIORef called
  assert "unset preset skips OCR and rejects" (not didCall && not (comparisonPassed blank))
  putStrLn "PASS: multilingual preset substring comparison, surrounding text, case/punctuation, missing text and no sequence increment"

  -- Roundtrip through the actual Scheme control loader used by GUI profiles.
  env <- Scheme.r5rsEnv
  ref <- newIORef T.empty
  let unusual = "客服电话：96008 ABC \"quoted\" \\ path\n第二行\tEnd"
  refs <- newIORef (Map.singleton "engraving-expected-text" (TextHub1 ref))
  -- evalString supports defining a Scheme value through the interpreter API.
  _ <- Scheme.evalString env ("(define preset " ++ schemeString unusual ++ ")")
  quoted <- Scheme.evalString env "preset"
  assert "Scheme string emits Unicode instead of numeric escapes" ('客' `elem` schemeString unusual)
  -- Install AllConfigs exactly as in Main.
  _ <- runExceptT $ Variables.defineVar env "all-controls-references" (AllConfigs refs)
  _ <- Scheme.evalString env ("(load-system-property all-controls-references \"engraving-expected-text\" " ++ schemeString unusual ++ ")")
  saved <- readIORef ref
  assert ("saved UTF-8 preset roundtrip: " ++ quoted) (saved == T.pack unusual)
  putStrLn "PASS: saved Unicode/quotes/backslashes/newlines load through the real Scheme profile interface"

  runtime <- newComparisonRuntime
  syncComparisonSettings runtime 0
  first <- triggerRising runtime True
  held <- triggerRising runtime True
  _ <- triggerRising runtime False
  next <- triggerRising runtime True
  assert "held PLC trigger starts once; release rearms" (first && not held && next)
  started <- newEmptyMVar
  release <- newEmptyMVar
  let slow = putMVar started () >> takeMVar release >> pure "客服电话：96008"
  queued <- within (queueComparison runtime True slow)
  within (takeMVar started)
  duplicate <- queueComparison runtime True (pure "wrong")
  pending <- pollComparison runtime
  assert "nonblocking and one pending inspection" (queued && not duplicate && pending == Nothing)
  putMVar release ()
  completed <- waitResult runtime
  assert "production context and both texts retained" (completed == InspectionCompleted True (compareEngraving "客服电话：96008" (Right "客服电话：96008")))
  once <- pollComparison runtime
  assert "completion consumed once" (once == Nothing)
  _ <- queueComparison runtime False (pure "客服电话：96008")
  preview <- waitResult runtime
  assert "evaluation distinct from production" (case preview of InspectionCompleted False _ -> True; _ -> False)
  _ <- queueComparison runtime True slow
  within (takeMVar started)
  writeIORef (comparisonPreset runtime) "HELLO"
  syncComparisonSettings runtime 0
  writeIORef (comparisonPreset runtime) "客服电话：96008"
  syncComparisonSettings runtime 0
  putMVar release ()
  stale <- waitResult runtime
  assert "edit-and-revert invalidates old pending result" (stale == InspectionDiscarded True (compareEngraving "客服电话：96008" (Right "客服电话：96008")))
  _ <- queueComparison runtime True slow
  within (takeMVar started)
  syncComparisonSettings runtime 1
  putMVar release ()
  staleProfile <- waitResult runtime
  assert "profile switch invalidates pending result" (staleProfile == InspectionDiscarded True (compareEngraving "客服电话：96008" (Right "客服电话：96008")))
  _ <- queueComparison runtime True (pure "客服电话：96008")
  recovery <- waitResult runtime
  assert "next inspection recovers" (case recovery of InspectionCompleted True result -> comparisonPassed result; _ -> False)
  putStrLn "PASS: async lifecycle, bounded concurrency, trigger latch, single completion and settings invalidation"

  -- A blocked calibration request used to swallow the next PLC edge as busy.
  -- Production owns a separate frozen request and remains able to finish.
  overlap <- newComparisonRuntime
  syncComparisonSettings overlap 0
  evaluationStarted <- newEmptyMVar
  evaluationRelease <- newEmptyMVar
  _ <- queueComparison overlap False (putMVar evaluationStarted () >> takeMVar evaluationRelease >> pure "wrong preview")
  within (takeMVar evaluationStarted)
  assert "PLC accepted during calibration" =<< queueComparison overlap True (pure "客服电话：96008")
  evaluationRejected <- queueComparison overlap False (fail "must not run")
  assert "cannot replace pending evaluation" (not evaluationRejected)
  verdict <- waitResult overlap
  assert "production completes while evaluation is blocked" $ case verdict of
    InspectionCompleted True result -> comparisonPassed result
    _ -> False
  putMVar evaluationRelease ()
  _ <- waitResult overlap
  lastResult <- readIORef (comparisonLastResult overlap)
  assert "old evaluation cannot overwrite newer production display" (maybe False comparisonPassed lastResult)
  assert "no duplicate result" . (==Nothing) =<< pollComparison overlap

  watchdog <- newComparisonRuntime
  syncComparisonSettings watchdog 0
  blocked <- newEmptyMVar
  unblock <- newEmptyMVar
  workerExited <- newEmptyMVar
  _ <- queueComparisonWithTimeout 30 watchdog True
    (putMVar blocked () >> takeMVar unblock >> putMVar workerExited () >> pure "客服电话：96008")
  within (takeMVar blocked)
  timedOut <- waitResult watchdog
  assert "deadline becomes production NG with frozen preset" $ case timedOut of
    InspectionCompleted True result -> not (comparisonPassed result) &&
      expectedText result == "客服电话：96008" && "检测超时" `isInfixOf` comparisonDetail result
    _ -> False
  assert "timeout is consumed once" . (==Nothing) =<< pollComparison watchdog
  -- Returning a verdict must not wait for cancellation of a native call.
  attempted <- newIORef False
  replicateM_ 5 $ do
    _ <- queueComparison watchdog True (writeIORef attempted True >> pure "客服电话：96008")
    rejected <- waitResult watchdog
    assert "next PLC cycle gets NG while old native request drains" $ case rejected of
      InspectionCompleted True result -> not (comparisonPassed result) && "尚未退出" `isInfixOf` comparisonDetail result
      _ -> False
  assert "no runaway replacement OCR calls" . not =<< readIORef attempted
  outstanding <- readIORef (comparisonDraining watchdog)
  assert "only one outstanding timed-out request" (length outstanding == 1)
  putMVar unblock ()
  within (takeMVar workerExited)
  -- Wait for the Async completion, not just the worker's last IO action.
  within $ let drain = do
                 ready <- mapM Control.Concurrent.Async.poll outstanding
                 unless (all (maybe False (const True)) ready) (threadDelay 1000 >> drain)
           in drain
  assert "late success cannot overwrite timeout" . (==Nothing) =<< pollComparison watchdog
  _ <- queueComparison watchdog True (pure "客服电话：96008")
  afterTimeout <- waitResult watchdog
  assert "next cycle recovers without restart" $ case afterTimeout of
    InspectionCompleted True result -> comparisonPassed result
    _ -> False

  let passed = compareEngraving "客服电话：96008" (Right "客服电话：96008")
  storageFailure <- persistComparisonWith (\_ -> ioError (userError "database locked")) passed
  assert "storage error converts OK to NG and keeps original texts" $
    not (comparisonPassed storageFailure) && expectedText storageFailure == expectedText passed &&
    recognizedText storageFailure == recognizedText passed && "database locked" `isInfixOf` comparisonDetail storageFailure
  stored <- persistComparisonWith (\_ -> pure ()) passed
  assert "successful persistence preserves verdict" (stored == passed)
  capture <- tryComparisonInput (ioError (userError "snapshot failed") :: IO String)
  _ <- queueComparison watchdog True (either (ioError . userError) pure capture)
  failedCapture <- waitResult watchdog
  assert "snapshot exception after trigger still completes as NG" $ case failedCapture of
    InspectionCompleted True result -> not (comparisonPassed result) && "snapshot failed" `isInfixOf` comparisonDetail result
    _ -> False
  -- Reproduce the reported live-preview/old-result state: if no LOW is
  -- sampled between two PLC highs, there is no new OCR request. Warn without
  -- changing the latch or fabricating a second verdict for the same product.
  latch <- newComparisonRuntime
  _ <- triggerRising latch True
  Just highSince <- readIORef (comparisonTriggerHighSince latch)
  _ <- queueComparison latch True (pure "客服电话：96008")
  _ <- waitResult latch
  beforeWarning <- warnWaitingForTriggerResetAt latch (highSince + 1000000000)
  assert "ordinary brief high level does not warn" (not beforeWarning)
  warned <- warnWaitingForTriggerResetAt latch (highSince + 3000000000)
  assert "idle latched high diagnoses missing PLC reset" warned
  assert "warning is rate limited per held cycle" . not =<< warnWaitingForTriggerResetAt latch (highSince + 4000000000)
  assert "diagnostic cannot rearm a held trigger" . not =<< triggerRising latch True
  assert "missing low cannot queue a phantom result" . (==Nothing) =<< pollComparison latch
  _ <- triggerRising latch False
  assert "real low clears warning" . not =<< readIORef (comparisonTriggerWaitWarned latch)
  assert "next high rearms normally" =<< triggerRising latch True
  putStrLn "PASS: missing PLC reset reproduces idle/old-result state; warning never bypasses held-trigger protection"
  putStrLn "PASS: PLC during calibration, bounded watchdog, one NG per timeout, late-result isolation, recovery and storage fail-closed"

-- Exercise the actual Save Parameters disk path and the next startup's Scheme
-- loader with a fresh reference, including saving a non-default profile.
testPersistence = bracket temporaryDirectory removeDirectoryRecursive $ \directory -> do
  let runtime = directory ++ "/runtime"
      savedDirectory = directory ++ "/saved"
  createDirectory runtime
  withSetting "PACKAGING_BACK_COMPARE_RUNTIME_DIR" runtime $
    withSetting "PACKAGING_BACK_COMPARE_CONFIG_DIR" savedDirectory $ do
      fallback <- getStartupProfile
      assert "first startup selects profile 1" (fallback == 0)
      forM_ [(0, "客服电话：96008"), (1, "客户 ABC-12 \"quoted\" \\ path\n第二行"), (2, "客服电话：12345 XYZ")] $ \(profile, preset) -> do
        let file = "config" ++ show (profile + 1) ++ ".scm"
        withRuntimeConfigFile file WriteMode $ \handle ->
          hPutStr handle ("(begin (load-system-property all-controls-references \"engraving-expected-text\" " ++ schemeString preset ++ "))")
        persistRuntimeProfile profile
        bytes <- B.readFile (savedDirectory ++ "/" ++ file)
        assert "preset saved immediately as UTF-8 before GUI exit" (TE.encodeUtf8 (T.pack "客") `B.isInfixOf` bytes)
        -- Simulate loss of all RAM files and a new program startup.
        removeFile (runtime ++ "/" ++ file)
        restoredProfile <- getStartupProfile
        assert "startup selects the last saved profile" (restoredProfile == profile)
        copyFile (savedDirectory ++ "/" ++ file) (runtime ++ "/" ++ file)
        restored <- newIORef T.empty
        refs <- newIORef (Map.singleton "engraving-expected-text" (TextHub1 restored))
        env <- Scheme.r5rsEnv
        _ <- runExceptT $ Variables.defineVar env "all-controls-references" (AllConfigs refs)
        _ <- withRuntimeConfigFile file ReadMode $ \handle -> do
          contents <- System.IO.hGetContents handle
          Scheme.evalString env contents
        value <- readIORef restored
        assert "next startup restores saved preset using actual Scheme loader" (value == T.pack preset)
      B.writeFile (savedDirectory ++ "/startup-profile") (TE.encodeUtf8 "99")
      invalid <- getStartupProfile
      assert "invalid profile falls back to profile 1" (invalid == 0)
  putStrLn "PASS: immediate UTF-8 disk persistence and next-startup preset/profile restore after RAM files disappear"
  where
    temporaryDirectory = do
      (path, handle) <- openTempFile "/tmp" "engraving-preset-save."
      hClose handle
      removeFile path
      createDirectory path
      pure path
    withSetting name value action = do
      previous <- lookupEnv name
      bracket_ (setEnv name value) (maybe (unsetEnv name) (setEnv name) previous) action

testProductionPlotRing = do
  previous <- lookupEnv "PACKAGING_BACK_COMPARE_PLOT_CAPACITY"
  bracket_ (setEnv "PACKAGING_BACK_COMPARE_PLOT_CAPACITY" "5")
    (maybe (unsetEnv "PACKAGING_BACK_COMPARE_PLOT_CAPACITY") (setEnv "PACKAGING_BACK_COMPARE_PLOT_CAPACITY") previous) $ do
      runtime <- newComparisonRuntime
      assert "configured production waveform capacity applied" (comparisonPlotCapacity runtime == 5)
      forM_ [True,False,True,False,False,True,True] $ \passed -> do
        _ <- triggerRising runtime True
        recordProductionPlotResult runtime passed
        threadDelay 1000
        _ <- triggerRising runtime False
        pure ()
      cycles <- readIORef (comparisonPlotResults runtime)
      assert "ring buffer retains only newest configured PLC cycles" $
        length cycles == 5 && map triggerVerdict cycles == map Just [True,False,False,True,True]
      assert "each cycle stores measured high and low transitions" $
        all ((== [True,False]) . map snd . triggerEdges) cycles
      let firstRise = fst . head . triggerEdges $ head cycles
          firstFall = fst . last . triggerEdges $ head cycles
          secondRise = fst . head . triggerEdges $ cycles !! 1
      assert "trigger chart preserves real high width and low interval timing" $
        firstRise < firstFall && firstFall < secondRise
      recordProductionPlotResult runtime False
      cyclesAfterDuplicate <- readIORef (comparisonPlotResults runtime)
      assert "a second verdict cannot overwrite the same trigger cycle" $
        map triggerVerdict cyclesAfterDuplicate == map triggerVerdict cycles
