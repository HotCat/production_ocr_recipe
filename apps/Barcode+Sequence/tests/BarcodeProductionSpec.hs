{-# LANGUAGE OverloadedStrings #-}
module Main where

import BarcodeGuard
import BarcodeProduction
import qualified PackagingTextVerification as PK
import qualified ProductionDebug as PD
import Control.Concurrent
import Control.Monad
import Data.IORef
import Data.List (isInfixOf)
import System.Environment
import System.Timeout

assert name condition = unless condition (fail name)
within action = timeout 3000000 action >>= maybe (fail "production test timed out") pure
waitResult runtime = within loop where
  loop = pollProductionInspection runtime >>= maybe (threadDelay 1000 >> loop) pure

main :: IO ()
main = do
  setEnv "OCR_DEBUG_MODE" "1"
  unsetEnv "OCR_PACKAGING_TEXT_CONFIG"
  let barcode = validateBarcode False "AB-0012" (Right "")
      expected = Just ("0012",3,7)
      preset = "客服电话：96008"
      decide enabled = decideCombinedProduction False enabled 1 expected
  runtime <- newBarcodeProductionRuntime
  previewCalls <- newIORef (0 :: Int)
  let preview = modifyIORef' previewCalls (+1) >> pure "AB-0012"
  forM_ [1..120] $ \_ -> do
    selection <- decodeBarcodeSelection runtime preview
    assert "idle production frame has no live barcode" (selection == Nothing)
  assert "ordinary frames never invoke the preview decoder" . (== 0) =<< readIORef previewCalls
  writeIORef (barcodeRangeSelectionOpen runtime) True
  forM_ [1..5] $ \_ -> do
    selection <- decodeBarcodeSelection runtime preview
    assert "open range session receives the current barcode each frame" (selection == Just "AB-0012")
  assert "range selection continuously decodes" . (== 5) =<< readIORef previewCalls
  assert "missing selection barcode clears the displayed selection" . (== Nothing) =<<
    decodeBarcodeSelection runtime (pure "ng")
  writeIORef (barcodeRangeSelectionOpen runtime) False
  _ <- decodeBarcodeSelection runtime (fail "closed selection must never decode")
  calls <- newIORef (0 :: Int)
  let trigger enabled recognize = do
        requested <- PD.requestDebugTrigger
        assert "debug trigger accepted" requested
        pulse <- PD.consumeDebugTrigger
        assert "simulated Modbus trigger reaches production" pulse
        queued <- queueProductionInspection runtime True pulse False enabled 1 preset
          (pure barcode) (modifyIORef' calls (+1) >> recognize)
        assert "one combined inspection queued" queued
      finish = PD.finishDebugTrigger >> PD.consumeDebugTrigger >> pure ()

  packageStarted <- newEmptyMVar
  releasePackage <- newEmptyMVar
  trigger True (putMVar packageStarted () >> takeMVar releasePackage >> pure "wrong text")
  within (takeMVar packageStarted)
  early <- pollProductionInspection runtime
  assert "barcode cannot publish OK before packaging completes" (early == Nothing)
  rejectedBusy <- queueProductionInspection runtime True True False True 1 preset
    (pure barcode) (pure preset)
  assert "busy cycle cannot be replaced by a second trigger" (not rejectedBusy)
  putMVar releasePackage ()
  mismatch <- waitResult runtime
  assert "barcode pass and packaging mismatch is NG" $ case decide True mismatch of
    ProductionRejected reason -> "包装盒文字校验失败" `isInfixOf` reason
    _ -> False
  assert "enabled trigger actually schedules packaging OCR" . (== 1) =<< readIORef calls
  assert "packaging mismatch logged with enabled status" $
    "[包装盒文字比对开启] NG" `isInfixOf` formatPackagingProduction mismatch
  assert "result retains preset and detected text" $ case productionPackagingResult mismatch of
    Just result -> PK.packagingExpectedText result == preset && PK.packagingRecognizedText result == "wrong text"
    _ -> False
  finish

  trigger True (pure ("包装 " ++ preset ++ " 合格"))
  matched <- waitResult runtime
  assert "both checks passing produces OK" (decide True matched == SequenceMatched)
  assert "each identical-label pulse has its own result ID" (productionRequestId matched /= productionRequestId mismatch)
  assert "completion is delivered once" . (== Nothing) =<< pollProductionInspection runtime
  finish

  forM_ [pure "", ioError (userError "GPU service unavailable"), ioError (userError "包装盒ROI无效")] $ \recognize -> do
    trigger True recognize
    failed <- waitResult runtime
    assert "missing text, OCR failure and invalid ROI each reject" $ case decide True failed of
      ProductionRejected _ -> True
      _ -> False
    finish

  before <- readIORef calls
  trigger False (fail "disabled OCR must never run")
  disabled <- waitResult runtime
  assert "disabled guard retains barcode verdict" (decide False disabled == SequenceMatched)
  assert "editing disabled packaging ROI does not affect production" $
    decideCombinedProduction False False 2 expected disabled == SequenceMatched
  assert "disabled guard skips inference" . (== before) =<< readIORef calls
  assert "disabled state explicitly logged" ("比对关闭" `isInfixOf` formatPackagingProduction disabled)
  assert "enabling during cycle fails closed" $ case decide True disabled of
    ProductionRejected _ -> True
    _ -> False
  assert "disabling during cycle cannot bypass mismatch" $ case decide False mismatch of
    ProductionRejected _ -> True
    _ -> False
  assert "ROI/preset edits invalidate current production" $ case decideCombinedProduction False True 2 expected matched of
    ProductionRejected _ -> True
    _ -> False
  finish

  -- A successful manual evaluation must not stand in for this product's scan.
  evaluation <- PK.newPackagingTextRuntime
  _ <- PK.queuePackagingText evaluation False preset (pure preset)
  _ <- PK.waitPackagingText evaluation
  trigger True (pure "mismatch on current product")
  current <- waitResult runtime
  assert "prior successful evaluation cannot authorize production" $ case decide True current of
    ProductionRejected _ -> True
    _ -> False
  finish

  -- Real PLC latching shares the exact same queue as simulated pulses.
  latch <- newBarcodeProductionRuntime
  accepted <- queueProductionInspection latch False True False True 1 preset (pure barcode) (pure preset)
  assert "real PLC trigger accepted" accepted
  _ <- waitResult latch
  repeated <- queueProductionInspection latch False True False True 1 preset (pure barcode) (pure preset)
  assert "held PLC register cannot repeat OCR" (not repeated)
  repeatedAgain <- queueProductionInspection latch False True False True 1 preset
    (fail "held trigger must never decode another frame") (fail "held trigger must not repeat OCR")
  assert "held trigger never inspects another camera frame" (not repeatedAgain)
  _ <- queueProductionInspection latch False False False True 1 preset (pure barcode) (pure preset)
  rearmed <- queueProductionInspection latch False True False True 1 preset (pure barcode) (pure preset)
  assert "release rearms identical-label PLC inspection" rearmed
  _ <- waitResult latch

  -- No pre-decode is required to accept a trigger. A bad captured image still
  -- completes exactly once and remains latched instead of retrying future frames.
  triggeredCalls <- newIORef (0 :: Int)
  forM_ [pure (validateBarcode False "ng" (Right "")),
         pure (validateBarcode False "" (Right "")),
         ioError (userError "条码识别区域无效"),
         ioError (userError "decoder failed")] $ \scan -> do
    noPreview <- newBarcodeProductionRuntime
    let inspect = modifyIORef' triggeredCalls (+1) >> scan
    before <- readIORef triggeredCalls
    forM_ [1..20] $ \_ -> do
      idle <- queueProductionInspection noPreview False False False False 1 preset inspect (pure "")
      assert "no PLC trigger means no inspection" (not idle)
    assert "idle polling does not decode" . (== before) =<< readIORef triggeredCalls
    queued <- queueProductionInspection noPreview False True False False 1 preset inspect (pure "")
    assert "PLC triggers without any preview barcode" queued
    failed <- waitResult noPreview
    assert "invalid captured barcode completes as NG" $ case decide False failed of
      ProductionRejected _ -> True
      _ -> False
    assert "one trigger performs exactly one decode" . (== before + 1) =<< readIORef triggeredCalls
    forM_ [1..20] $ \_ -> do
      again <- queueProductionInspection noPreview False True False False 1 preset inspect (pure "")
      assert "NG remains latched while PLC stays high" (not again)
    assert "NG does not retry on later frames" . (== before + 1) =<< readIORef triggeredCalls
    _ <- queueProductionInspection noPreview False False False False 1 preset inspect (pure "")
    retry <- queueProductionInspection noPreview False True False False 1 preset inspect (pure "")
    assert "next PLC cycle may inspect again after NG" retry
    _ <- waitResult noPreview
    assert "next cycle adds only one decode" . (== before + 2) =<< readIORef triggeredCalls

  -- A low sample must rearm even when the current OCR is still pending.
  busyLatch <- newBarcodeProductionRuntime
  started <- newEmptyMVar
  release <- newEmptyMVar
  _ <- queueProductionInspection busyLatch False True False False 1 preset
    (putMVar started () >> takeMVar release >> pure barcode) (pure "")
  within (takeMVar started)
  _ <- productionTriggerReady busyLatch False False
  busyReady <- productionTriggerReady busyLatch False True
  assert "pending worker cannot be replaced after trigger release" (not busyReady)
  putMVar release ()
  _ <- waitResult busyLatch
  next <- queueProductionInspection busyLatch False True False False 1 preset (pure barcode) (pure "")
  assert "low sample during pending job rearms next cycle" next
  _ <- waitResult busyLatch
  putStrLn "PASS: simulated Modbus schedules both checks; combined verdict waits for packaging and rejects mismatch/errors"
  putStrLn "PASS: disabled OCR skipped; current product owns its settings/result; busy, repeated and held triggers are safe"
  putStrLn "PASS: only range-selection frames live-decode; PLC alone schedules one inspection, including missing/invalid barcodes"
