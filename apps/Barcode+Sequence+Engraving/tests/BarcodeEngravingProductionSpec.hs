{-# LANGUAGE OverloadedStrings #-}
module Main where

import BarcodeGuard
import BankRecipes
import BarcodeEngravingProduction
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
waitBarcode runtime = do
  current <- readIORef (productionPending runtime) >>= maybe (fail "missing cycle") pure
  within (wait (activeBarcodeJob current))

main :: IO ()
main = do
  setEnv "OCR_DEBUG_MODE" "1"
  unsetEnv "OCR_PACKAGING_TEXT_CONFIG"
  let code = "1234567890120012"
      barcode = validateBarcode False code (Right "")
      settings = ProductionSettings ("0012",12,16) False False 0 "平安银行" 16
      preset = "客服电话：96008"
      primary = pure (pure ("prefix " ++ code))
      decide enabled = productionFailure (Just settings) enabled 1
      doneDebug = PD.finishDebugTrigger >> PD.consumeDebugTrigger >> pure ()
  runtime <- newBarcodeEngravingProductionRuntime
  releasePackage <- newEmptyMVar
  packageEntered <- newEmptyMVar
  assert "simulated trigger accepted" =<< PD.requestDebugTrigger
  pulse <- PD.consumeDebugTrigger
  assert "simulated trigger reaches production" pulse
  queued <- queueProductionInspection runtime True pulse code settings True 1 preset (pure barcode)
    (putMVar packageEntered () >> takeMVar releasePackage >> pure "wrong text")
  assert "combined inspection queues" queued
  within (takeMVar packageEntered)
  _ <- waitBarcode runtime
  first <- stepProductionInspection runtime 0 primary
  assert "engraving stage cannot publish early" (first == Nothing)
  current <- readIORef (productionPending runtime) >>= maybe (fail "missing engraving") pure
  maybe (fail "engraving did not start after barcode gate") (within . wait) (activeEngravingJob current)
  early <- stepProductionInspection runtime 0.1 primary
  assert "barcode and engraving pass cannot bypass delayed packaging" (early == Nothing)
  queueProductionInspection runtime True True code settings True 1 preset (pure barcode) (pure preset) >>=
    assert "new trigger cannot replace active cycle" . not
  putMVar releasePackage ()
  mismatch <- finish runtime 0.2 primary
  assert "packaging mismatch rejects otherwise good product" $ case decide True mismatch of
    Just reason -> "包装盒文字校验失败" `isInfixOf` reason
    _ -> False
  assert "record freezes current barcode/bank/preset/text" $
    productionBarcode mismatch == barcode && productionSettings mismatch == settings &&
    productionPackagingEnabled mismatch && productionPackagingPreset mismatch == preset &&
    maybe False ((== "wrong text") . PK.packagingRecognizedText) (productionPackagingResult mismatch)
  assert "enabled NG console status" ("开启] NG" `isInfixOf` formatPackagingProduction mismatch)
  assert "completion delivered exactly once" . (== Nothing) =<< stepProductionInspection runtime 1 primary
  doneDebug

  let inspect cfg enabled inspectCode recognizePackage recognizeEngraving = do
        assert "next debug pulse accepted" =<< PD.requestDebugTrigger
        triggered <- PD.consumeDebugTrigger
        assert "next debug pulse consumed" triggered
        assert "next cycle queues" =<< queueProductionInspection runtime True triggered code cfg enabled 1 preset inspectCode recognizePackage
        result <- finish runtime 10 recognizeEngraving
        doneDebug
        pure result
  matched <- inspect settings True (pure barcode) (pure ("包装 客服电话: 96008 合格")) primary
  assert "all checks passing accepts" (decide True matched == Nothing)
  assert "same label pulses own distinct IDs" (productionRequestId matched /= productionRequestId mismatch)
  assert "serialized completion preserves data" ((read (show matched) :: ProductionInspection) == matched)
  forM_ [pure "", ioError (userError "GPU unavailable"), ioError (userError "包装ROI无效")] $ \recognize -> do
    failed <- inspect settings True (pure barcode) recognize primary
    assert "empty text, GPU failure and invalid package ROI reject" (maybe False (const True) (decide True failed))
  disabled <- inspect settings False (pure barcode) (fail "disabled package OCR must not run") primary
  assert "disabled packaging preserves existing verdict" (decide False disabled == Nothing)
  assert "disabled mode skips inference and logs it" $
    productionPackagingResult disabled == Nothing && "比对关闭" `isInfixOf` formatPackagingProduction disabled
  assert "disabled ROI edits do not affect production" (productionFailure (Just settings) False 2 disabled == Nothing)
  assert "enabling while running fails closed" (maybe False (const True) (decide True disabled))
  assert "disabling cannot bypass failed package result" (maybe False (const True) (decide False mismatch))
  assert "enabled preset/ROI edits fail closed" (maybe False (const True) (productionFailure (Just settings) True 2 matched))
  forM_ [Nothing, Just settings {productionGuard=True}, Just settings {productionReverse=True},
         Just settings {productionBankIndex=1}, Just settings {productionExpected=("0013",12,16)}] $ \live ->
    assert "sequence/guard/Reverse/bank edits cannot authorize another item" $
      maybe False (const True) (productionFailure live True 1 matched)

  -- Every configured bank (including future entries) supplies its own tail
  -- length; engraving compares with the complete barcode, preserving zeros.
  forM_ (zip [0..] bankRecipes ++ [(20,("测试银行",8))]) $ \(bank,(name,len)) -> do
    let value = replicate (len-4) '0' ++ "0012"
        cfg = ProductionSettings ("0012",len-4,len) False False bank name len
        result = validateBarcode False value (Right "")
    accepted <- inspect cfg True (pure result) (pure preset) (pure (pure ("prefix " ++ value)))
    assert "bank-specific engraved tail matches entire decoded code" $
      productionFailure (Just cfg) True 1 accepted == Nothing &&
      maybe False ((==value) . engravingSerial) (productionEngraving accepted)
    assert "case retained in serial matching" $
      not (engravingPassed (compareEngravingText len (replicate (len-1) '0' ++ "A")
        (Right (replicate (len-1) '0' ++ "a"))))
    assert "extra text after engraved serial is not silently ignored" $
      not (engravingPassed (compareEngravingText len value (Right (value ++ "X"))))

  -- Barcode print rejection/sequence failure precedes engraving, even with
  -- successful packaging OCR. A primary-stage failure never runs engraving.
  let guarded = settings {productionGuard=True}
  badPrint <- inspect guarded True (pure (validateBarcode True code (Right "wrong"))) (pure preset)
    (fail "failed barcode must skip engraving")
  assert "printed barcode guard still required" $ case productionFailure (Just guarded) True 1 badPrint of
    Just reason -> "条码校验失败" `isInfixOf` reason
    _ -> False
  badSequence <- inspect settings True (pure (validateBarcode False "1234567890120013" (Right ""))) (pure preset)
    (fail "failed sequence must skip engraving")
  assert "sequence mismatch is NG even when packaging passes" $ case decide True badSequence of
    Just reason -> "顺号不连续" `isInfixOf` reason
    _ -> False
  missing <- inspect settings False (ioError (userError "barcode service unavailable")) (fail "disabled")
    (fail "barcode error must skip engraving")
  assert "barcode exception is NG" (maybe False (const True) (decide False missing))
  forM_ [ioError (userError "刻字ROI无效"), pure (ioError (userError "engraving OCR unavailable"))] $ \capture -> do
    failed <- inspect settings True (pure barcode) (pure preset) capture
    assert "engraving ROI/service failure is NG" $ case decide True failed of
      Just reason -> "刻字PaddleOCR识别失败" `isInfixOf` reason
      _ -> False

  -- Before the retry deadline, retry a fresh frame. At expiration, reject.
  _ <- queueProductionInspection runtime True True code settings False 1 preset (pure barcode) (fail "disabled")
  _ <- waitBarcode runtime
  _ <- stepProductionInspection runtime 20 (pure (pure "wrong text"))
  attempt <- readIORef (productionPending runtime) >>= maybe (fail "missing retry") pure
  maybe (fail "missing job") (within . wait) (activeEngravingJob attempt)
  _ <- stepProductionInspection runtime 20.2 primary
  retry <- finish runtime 20.3 primary
  assert "fresh-frame retry may pass before deadline" (decide False retry == Nothing)
  _ <- queueProductionInspection runtime True True code settings True 1 preset (pure barcode) (pure preset)
  _ <- waitBarcode runtime
  _ <- stepProductionInspection runtime 30 (pure (pure "wrong text"))
  attempt2 <- readIORef (productionPending runtime) >>= maybe (fail "missing timeout") pure
  maybe (fail "missing job") (within . wait) (activeEngravingJob attempt2)
  expired <- finish runtime 30.6 (fail "no retry after window")
  assert "expired engraving mismatch is NG with packaging passing" $ case decide True expired of
    Just reason -> "刻字与条码不一致" `isInfixOf` reason
    _ -> False

  -- Consume each frame's capture; never reuse a prior frame when Scheme omits
  -- the serial callback. A worker gets the frozen snapshot, not mutable memory.
  captureRuntime <- newBarcodeEngravingProductionRuntime
  frame <- newIORef "frame one"
  storeEngravingCapture captureRuntime (do frozen <- readIORef frame; pure (pure frozen))
  capture <- takeEngravingCapture captureRuntime
  recognize <- capture
  writeIORef frame "frame two"
  assert "worker owns frozen frame" . (== "frame one") =<< recognize
  missingCapture <- takeEngravingCapture captureRuntime
  outcome <- tryInspection missingCapture
  assert "missing callback does not reuse stale ROI" $ case outcome of Left _ -> True; _ -> False

  -- Real held label latching and manual repeat share one scheduler.
  latch <- newBarcodeEngravingProductionRuntime
  assert "real label accepted" =<< queueProductionInspection latch False True code settings False 1 preset (pure barcode) (fail "disabled")
  _ <- finish latch 40 primary
  queueProductionInspection latch False True code settings False 1 preset (pure barcode) (fail "disabled") >>=
    assert "held label cannot repeat OCR" . not
  queueProductionInspection latch False True "ng" settings False 1 preset (pure barcode) (fail "disabled") >>=
    assert "decode dropout while trigger stays high cannot rearm" . not
  queueProductionInspection latch False True "different-label" settings False 1 preset (pure barcode) (fail "disabled") >>=
    assert "changed label while trigger stays high cannot queue second verdict" . not
  _ <- queueProductionInspection latch False False "ng" settings False 1 preset (pure barcode) (fail "disabled")
  assert "released trigger rearms same label" =<< queueProductionInspection latch False True code settings False 1 preset (pure barcode) (fail "disabled")
  _ <- finish latch 41 primary
  manual <- PK.newPackagingTextRuntime
  _ <- PK.queuePackagingText manual False preset (pure preset)
  _ <- PK.waitPackagingText manual
  fresh <- inspect settings True (pure barcode) (pure "this product is wrong") primary
  assert "prior successful evaluation cannot authorize current product" (maybe False (const True) (decide True fresh))
  putStrLn "PASS: barcode/sequence before engraving, bank tail lengths, timed retries and current-frame ownership"
  putStrLn "PASS: combined verdict waits for enabled GPU check; mismatch/errors, settings changes and stale results reject"
  putStrLn "PASS: simulated/held/rearmed triggers, disabled skip, busy rejection, unique IDs and frozen log data"
