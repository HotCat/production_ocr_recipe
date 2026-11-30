{-# LANGUAGE OverloadedStrings #-}
module Main where

import EngravingProduction
import qualified PackagingTextVerification as PK
import qualified ProductionDebug as PD
import Control.Concurrent
import Control.Concurrent.Async (wait)
import Control.Monad
import Data.IORef
import Data.List (isInfixOf)
import System.Environment
import System.Timeout

assert name passed = unless passed (fail name)
within action = timeout 3000000 action >>= maybe (fail "production test timed out") pure
finish runtime now capture = within loop where
  loop = stepProductionInspection runtime now capture >>= maybe (threadDelay 1000 >> loop) pure

main :: IO ()
main = do
  setEnv "OCR_DEBUG_MODE" "1"
  unsetEnv "OCR_PACKAGING_TEXT_CONFIG"
  let target = SequenceTarget "0012" 0 4 False
      preset = "客服电话：96008"
      engraving = pure (pure "SERIAL 0012")
      decide enabled = productionFailure (Just target) enabled 1
      doneDebug = PD.finishDebugTrigger >> PD.consumeDebugTrigger >> pure ()
  runtime <- newEngravingProductionRuntime
  packageStarted <- newEmptyMVar
  release <- newEmptyMVar
  PD.requestDebugTrigger >>= assert "debug pulse accepted"
  PD.consumeDebugTrigger >>= assert "debug pulse reaches production"
  productionTriggerRising runtime True >>= assert "first PLC edge"
  queued <- queueProductionInspection runtime 10 target 0.3 True 1 preset $
    pure (putMVar packageStarted () >> takeMVar release >> pure "wrong text")
  assert "combined cycle queued" queued
  within (takeMVar packageStarted)
  _ <- stepProductionInspection runtime 10.2 (fail "engraving must wait for lag")
  started <- stepProductionInspection runtime 10.31 engraving
  assert "no early verdict at scan start" (started == Nothing)
  active <- readIORef (productionPending runtime) >>= maybe (fail "missing cycle") pure
  maybe (fail "missing engraving job") (within . wait) (activeEngravingJob active)
  early <- stepProductionInspection runtime 10.4 engraving
  assert "engraving pass waits for delayed packaging" (early == Nothing)
  queueProductionInspection runtime 10.4 target 0 False 1 preset (fail "must not run") >>=
    assert "busy cycle cannot be replaced" . not
  putMVar release ()
  mismatch <- finish runtime 10.5 engraving
  assert "engraving pass and packaging mismatch is NG" $ case decide True mismatch of
    Just reason -> "包装盒文字校验失败" `isInfixOf` reason
    _ -> False
  assert "log freezes enabled status, preset and text" $ case productionPackagingResult mismatch of
    Just result -> productionPackagingEnabled mismatch && PK.packagingExpectedText result == preset &&
      PK.packagingRecognizedText result == "wrong text" && "开启] NG" `isInfixOf` formatPackagingProduction mismatch
    _ -> False
  assert "completion delivered once" . (== Nothing) =<< stepProductionInspection runtime 10.6 engraving
  productionTriggerRising runtime True >>= assert "held PLC cannot retrigger" . not
  _ <- productionTriggerRising runtime False
  productionTriggerRising runtime True >>= assert "release rearms PLC"
  doneDebug

  let inspect enabled capturePackage capturePrimary = do
        assert "next simulated trigger" =<< PD.requestDebugTrigger
        assert "next pulse consumed" =<< PD.consumeDebugTrigger
        queued <- queueProductionInspection runtime 20 target 0 enabled 1 preset capturePackage
        assert "next cycle queues" queued
        result <- finish runtime 21 capturePrimary
        doneDebug
        pure result
  matched <- inspect True (pure (pure "包装 客服电话: 96008 合格")) engraving
  assert "substring/whitespace/colon match passes both checks" (decide True matched == Nothing)
  assert "repeated identical label owns distinct completion" (productionRequestId matched /= productionRequestId mismatch)
  assert "result serialization retains complete cycle" ((read (show matched) :: ProductionInspection) == matched)
  forM_ [pure (pure ""), pure (ioError (userError "GPU unavailable")),
         ioError (userError "包装盒ROI无效")] $ \capture -> do
    failed <- inspect True capture engraving
    assert "empty text, service failure and invalid ROI fail closed" (maybe False (const True) (decide True failed))
  disabled <- inspect False (fail "disabled packaging must not capture or infer") engraving
  assert "disabled packaging skips capture and retains sequence pass" (decide False disabled == Nothing)
  assert "disabled status logged" ("比对关闭" `isInfixOf` formatPackagingProduction disabled)
  assert "disabled ROI edits do not invalidate cycle" (productionFailure (Just target) False 2 disabled == Nothing)
  assert "enabling during scan fails" (maybe False (const True) (decide True disabled))
  assert "disabling during scan cannot bypass mismatch" (maybe False (const True) (decide False mismatch))
  assert "preset/ROI edits during scan fail" (maybe False (const True) (productionFailure (Just target) True 2 matched))
  forM_ [Nothing, Just target {targetNumber="0013"}, Just target {targetStart=1},
         Just target {targetReverse=True}] $ \live ->
    assert "sequence cleared/edited or Reverse edited fails closed" $
      maybe False (const True) (productionFailure live True 1 matched)
  reversed <- queueProductionInspection runtime 30 target {targetStart=4,targetEnd=0,targetReverse=True}
    0 False 1 preset (fail "disabled")
  assert "reverse cycle queued" reversed
  reverseResult <- finish runtime 30 engraving
  assert "reversed selection preserves substring semantics" $
    productionFailure (Just target {targetStart=4,targetEnd=0,targetReverse=True}) False 1 reverseResult == Nothing

  -- Preserve the old timed window: a mismatch retries a fresh camera snapshot
  -- before the deadline. Passing a later frame can rescue the current cycle.
  _ <- queueProductionInspection runtime 40 target 0 False 1 preset (fail "disabled")
  badJobStarted <- newEmptyMVar
  _ <- stepProductionInspection runtime 40 (pure (putMVar badJobStarted () >> pure "SERIAL 0099"))
  within (takeMVar badJobStarted)
  first <- readIORef (productionPending runtime) >>= maybe (fail "missing retry") pure
  maybe (fail "missing job") (within . wait) (activeEngravingJob first)
  _ <- stepProductionInspection runtime 40.2 engraving
  retryResult <- finish runtime 40.3 engraving
  assert "fresh retry before deadline can pass" (decide False retryResult == Nothing)
  _ <- queueProductionInspection runtime 50 target 0 False 1 preset (fail "disabled")
  _ <- stepProductionInspection runtime 50 (pure (pure "SERIAL 0099"))
  lastJob <- readIORef (productionPending runtime) >>= maybe (fail "missing retry deadline") pure
  maybe (fail "missing job") (within . wait) (activeEngravingJob lastJob)
  expired <- finish runtime 50.6 (fail "no retry beyond window")
  assert "expired mismatch is NG" $ case decide False expired of
    Just reason -> "顺号不连续" `isInfixOf` reason
    _ -> False
  forM_ [ioError (userError "序列号ROI无效"), pure (ioError (userError "CPU OCR failed"))] $ \capture -> do
    failed <- inspect False (fail "disabled") capture
    assert "engraving capture/service failure is NG" $ case decide False failed of
      Just reason -> "识别失败" `isInfixOf` reason
      _ -> False

  -- Earlier manual success may never stand in for this product's packaging.
  manual <- PK.newPackagingTextRuntime
  _ <- PK.queuePackagingText manual False preset (pure preset)
  _ <- PK.waitPackagingText manual
  fresh <- inspect True (pure (pure "new product mismatch")) engraving
  assert "successful earlier evaluation cannot authorize current product" (maybe False (const True) (decide True fresh))
  putStrLn "PASS: timed engraving lag/retries, nonblocking combined completion, packaging mismatch/errors and disabled skip"
  putStrLn "PASS: simulated/held/rearmed triggers, current-cycle settings/logs, exact sequence range and Reverse changes"
