{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}
module Main where

import BarcodeGuard
import DualBarcode (BarcodePairResult(..), inspectBarcodeRegionsWith)
import DualBarcodeProduction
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
  let product = validateBarcode False "AB-0012" (Right "")
      barcode = BarcodePairResult product product
      expected = Just ("0012",3,7)
      preset = "客服电话：96008"
      decide enabled = decideCombinedProduction False False enabled 1 expected
  runtime <- newDualBarcodeProductionRuntime
  previewCalls <- newIORef (0 :: Int)
  let preview = modifyIORef' previewCalls (+1) >> pure "AB-0012"
  forM_ [1..120] $ \_ -> do
    decoded <- decodeBarcodeSelection runtime preview
    assert "idle frames have no preview barcode" (decoded == Nothing)
  assert "idle production never calls the product decoder" . (== 0) =<< readIORef previewCalls
  writeIORef (barcodeRangeSelectionOpen runtime) True
  forM_ [1..5] $ \_ -> do
    decoded <- decodeBarcodeSelection runtime preview
    assert "range-selection session receives each frame's product barcode" (decoded == Just "AB-0012")
  assert "range selection decodes continuously" . (== 5) =<< readIORef previewCalls
  forM_ ["ng", ""] $ \missing ->
    assert "missing selection barcode clears the preview" . (== Nothing) =<<
      decodeBarcodeSelection runtime (pure missing)
  writeIORef (barcodeRangeSelectionOpen runtime) False
  _ <- decodeBarcodeSelection runtime (fail "closed selection must not decode")
  calls <- newIORef (0 :: Int)
  let trigger enabled recognize = do
        requested <- PD.requestDebugTrigger
        assert "debug trigger accepted" requested
        pulse <- PD.consumeDebugTrigger
        assert "simulated Modbus trigger reaches production" pulse
        claimed <- claimProductionTrigger runtime pulse
        assert "simulated Modbus trigger is claimed independent of barcode content" claimed
        queued <- queueProductionInspection runtime False False enabled 1 preset
          (pure barcode) (modifyIORef' calls (+1) >> recognize)
        assert "one combined inspection queued" queued
      finish = do
        PD.finishDebugTrigger
        level <- PD.consumeDebugTrigger
        _ <- claimProductionTrigger runtime level
        pure ()

  packageStarted <- newEmptyMVar
  releasePackage <- newEmptyMVar
  trigger True (putMVar packageStarted () >> takeMVar releasePackage >> pure "wrong text")
  within (takeMVar packageStarted)
  early <- pollProductionInspection runtime
  assert "barcode cannot publish OK before packaging completes" (early == Nothing)
  repeatedBusyTrigger <- claimProductionTrigger runtime True
  assert "held trigger cannot be claimed again while inspection is busy" (not repeatedBusyTrigger)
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
    decideCombinedProduction False False False 2 expected disabled == SequenceMatched
  assert "disabled guard skips inference" . (== before) =<< readIORef calls
  assert "disabled state explicitly logged" ("比对关闭" `isInfixOf` formatPackagingProduction disabled)
  assert "enabling during cycle fails closed" $ case decide True disabled of
    ProductionRejected _ -> True
    _ -> False
  assert "disabling during cycle cannot bypass mismatch" $ case decide False mismatch of
    ProductionRejected _ -> True
    _ -> False
  assert "ROI/preset edits invalidate current production" $ case decideCombinedProduction False False True 2 expected matched of
    ProductionRejected _ -> True
    _ -> False
  finish

  -- A packaging-text pass cannot bypass either printed guard, exact barcode
  -- equality, or sequence continuity. These use the actual two-ROI inspector.
  forM_ [(False,False),(True,False),(False,True),(True,True)] $ \(pg,bg) -> do
    guardCalls <- newIORef []
    let inspect guard (code,printed) = do
          modifyIORef' guardCalls (++ [guard])
          pure (validateBarcode guard code (Right printed))
    goodPair <- inspectBarcodeRegionsWith inspect pg bg
      (Right ("AB-0012","label AB-0012")) (Right ("AB-0012","AB-0012 extra"))
    complete <- inspectProductionWith 99 pg bg True 1 preset (pure goodPair) (pure preset)
    assert "both independent printed guards preserved" $
      decideCombinedProduction pg bg True 1 expected complete == SequenceMatched
    assert "each region uses its own guard" . (== [pg,bg]) =<< readIORef guardCalls
    badPair <- inspectBarcodeRegionsWith inspect pg bg
      (Right ("AB-0012","wrong")) (Right ("AB-0012","wrong"))
    bad <- inspectProductionWith 100 pg bg True 1 preset (pure badPair) (pure preset)
    assert "enabled printed guards still reject with packaging text OK" $
      if pg || bg then case decideCombinedProduction pg bg True 1 expected bad of
        ProductionRejected _ -> True
        _ -> False
      else decideCombinedProduction pg bg True 1 expected bad == SequenceMatched

  forM_ ["prefix-AB-0012", "AB-0012 ", "ab-0012", "AB-0013"] $ \other -> do
    let unequalPair = BarcodePairResult product (validateBarcode False other (Right ""))
    unequal <- inspectProductionWith 101 False False True 1 preset (pure unequalPair) (pure preset)
    assert "full decoded barcodes compare verbatim even if text matches" $
      case decide True unequal of
        ProductionRejected reason -> "不完全一致" `isInfixOf` reason
        _ -> False
  next <- inspectProductionWith 102 False False True 1 preset (pure barcode) (pure preset)
  assert "packaging text pass does not bypass sequence" $
    decideCombinedProduction False False True 1 (Just ("0013",3,7)) next == SequenceMismatched
  errorPair <- inspectBarcodeRegionsWith (\_ (_ :: ()) -> fail "unreachable") False False
    (Left "产品ROI无效") (Left "包装ROI无效")
  invalid <- inspectProductionWith 103 False False False 1 preset (pure errorPair) (fail "disabled")
  assert "invalid barcode ROIs are NG with packaging text disabled" $ case decide False invalid of
    ProductionRejected _ -> True
    _ -> False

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

  -- PLC verdict triggering is independent of the per-frame barcode label.
  latch <- newDualBarcodeProductionRuntime
  claimed <- claimProductionTrigger latch True
  accepted <- if claimed then queueProductionInspection latch False False True 1 preset (pure barcode) (pure preset) else pure False
  assert "real PLC trigger accepted" accepted
  _ <- waitResult latch
  repeated <- claimProductionTrigger latch True
  assert "held PLC register cannot repeat OCR" (not repeated)
  stillHigh <- claimProductionTrigger latch True
  assert "re-arm does not depend on per-frame barcode dropouts or label changes" (not stillHigh)
  _ <- claimProductionTrigger latch False
  rearmed <- claimProductionTrigger latch True
  assert "confirmed low trigger rearms the next inspection" rearmed
  queuedAgain <- queueProductionInspection latch False False True 1 preset (pure barcode) (pure preset)
  assert "re-armed trigger can schedule its verdict" queuedAgain
  _ <- waitResult latch
  -- Neither region is inspected until a PLC trigger is claimed. Each trigger
  -- inspects the current pair once, even when one barcode is missing or invalid.
  let missing = validateBarcode False "ng" (Right "")
      invalidRegion = BarcodeResult False BarcodeReadError "" "" "条码区域无效"
      cases = [(missing, product), (product, missing), (missing, missing),
               (invalidRegion, product), (product, invalidRegion)]
  forM_ cases $ \(productResult, packageResult) -> do
    failedRuntime <- newDualBarcodeProductionRuntime
    regionCalls <- newIORef ([] :: [String])
    let inspectRegion _ (name, result) = do
          modifyIORef' regionCalls (++ [name])
          pure result
        inspectPair = inspectBarcodeRegionsWith inspectRegion False False
          (Right ("product", productResult)) (Right ("packaging", packageResult))
        trigger level = do
          claimed <- claimProductionTrigger failedRuntime level
          when claimed $ do
            queued <- queueProductionInspection failedRuntime False False False 1 preset inspectPair
              (fail "disabled packaging text must not run")
            assert "trigger queues current pair without preview labels" queued
          pure claimed
    forM_ [1..20] $ \_ -> trigger False >>= assert "idle PLC never queues pair inspection" . not
    assert "neither barcode decoder runs during idle polling" . null =<< readIORef regionCalls
    assert "PLC accepts current failed pair without pre-decoding" =<< trigger True
    failed <- waitResult failedRuntime
    assert "missing or invalid barcode in either region produces NG" $ case decide False failed of
      ProductionRejected _ -> True
      _ -> False
    assert "one trigger inspects both regions once" . (== ["product","packaging"]) =<< readIORef regionCalls
    assert "failed pair completion delivered once" . (== Nothing) =<< pollProductionInspection failedRuntime
    forM_ [1..20] $ \_ -> trigger True >>= assert "held trigger after NG never retries later frames" . not
    assert "held trigger adds no region inspections" . (== ["product","packaging"]) =<< readIORef regionCalls
    _ <- trigger False
    assert "confirmed low rearms next failed-pair inspection" =<< trigger True
    _ <- waitResult failedRuntime
    assert "next PLC cycle inspects both regions exactly once again" .
      (== ["product","packaging","product","packaging"]) =<< readIORef regionCalls

  putStrLn "PASS: simulated Modbus schedules both barcodes and packaging text; combined verdict waits for packaging and rejects mismatch/errors"
  putStrLn "PASS: disabled OCR skipped; current product owns its settings/result; busy, repeated and held triggers are safe"
  putStrLn "PASS: range-selection-only live decode; PLC inspects both regions once, including missing/invalid barcodes, with no held-trigger retries"
