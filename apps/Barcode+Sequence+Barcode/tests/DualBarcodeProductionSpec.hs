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
  calls <- newIORef (0 :: Int)
  let trigger enabled recognize = do
        requested <- PD.requestDebugTrigger
        assert "debug trigger accepted" requested
        pulse <- PD.consumeDebugTrigger
        assert "simulated Modbus trigger reaches production" pulse
        queued <- queueProductionInspection runtime True pulse "AB-0012" False False enabled 1 preset
          (pure barcode) (modifyIORef' calls (+1) >> recognize)
        assert "one combined inspection queued" queued
      finish = PD.finishDebugTrigger >> PD.consumeDebugTrigger >> pure ()

  packageStarted <- newEmptyMVar
  releasePackage <- newEmptyMVar
  trigger True (putMVar packageStarted () >> takeMVar releasePackage >> pure "wrong text")
  within (takeMVar packageStarted)
  early <- pollProductionInspection runtime
  assert "barcode cannot publish OK before packaging completes" (early == Nothing)
  rejectedBusy <- queueProductionInspection runtime True True "AB-0012" False False True 1 preset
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

  -- Real PLC latching shares the exact same queue as simulated pulses.
  latch <- newDualBarcodeProductionRuntime
  accepted <- queueProductionInspection latch False True "AB-0012" False False True 1 preset (pure barcode) (pure preset)
  assert "real PLC trigger accepted" accepted
  _ <- waitResult latch
  repeated <- queueProductionInspection latch False True "AB-0012" False False True 1 preset (pure barcode) (pure preset)
  assert "held PLC register cannot repeat OCR" (not repeated)
  dropout <- queueProductionInspection latch False True "ng" False False True 1 preset (pure barcode) (pure preset)
  changed <- queueProductionInspection latch False True "AB-0013" False False True 1 preset (pure barcode) (pure preset)
  assert "decode dropout while trigger stays high cannot rearm" (not dropout)
  assert "changed label while trigger stays high cannot queue second verdict" (not changed)
  _ <- queueProductionInspection latch False False "AB-0012" False False True 1 preset (pure barcode) (pure preset)
  rearmed <- queueProductionInspection latch False True "AB-0012" False False True 1 preset (pure barcode) (pure preset)
  assert "release rearms identical-label PLC inspection" rearmed
  _ <- waitResult latch
  putStrLn "PASS: simulated Modbus schedules both barcodes and packaging text; combined verdict waits for packaging and rejects mismatch/errors"
  putStrLn "PASS: disabled OCR skipped; current product owns its settings/result; busy, repeated and held triggers are safe"
