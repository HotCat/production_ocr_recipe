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
  runtime <- newBarcodeEngravingProductionRuntime
  previewCalls <- newIORef (0 :: Int)
  let preview = modifyIORef' previewCalls (+1) >> pure code
  forM_ [1..120] $ \_ -> do
    decoded <- decodeBarcodeSelection runtime preview
    assert "ordinary production frames have no preview barcode" (decoded == Nothing)
  assert "idle production frames never call the decoder" . (== 0) =<< readIORef previewCalls
  writeIORef (barcodeRangeSelectionOpen runtime) True
  forM_ [1..5] $ \_ -> do
    decoded <- decodeBarcodeSelection runtime preview
    assert "open range-selection session receives each frame's barcode" (decoded == Just code)
  assert "range selection decodes continuously" . (== 5) =<< readIORef previewCalls
  forM_ ["ng", ""] $ \missing ->
    assert "missing selection barcode clears the preview" . (== Nothing) =<<
      decodeBarcodeSelection runtime (pure missing)
  writeIORef (barcodeRangeSelectionOpen runtime) False
  _ <- decodeBarcodeSelection runtime (fail "closed range session must not decode")
  let doneDebug = do
        PD.finishDebugTrigger
        level <- PD.consumeDebugTrigger
        _ <- claimProductionTrigger runtime level
        pure ()
  releasePackage <- newEmptyMVar
  packageEntered <- newEmptyMVar
  assert "simulated trigger accepted" =<< PD.requestDebugTrigger
  pulse <- PD.consumeDebugTrigger
  assert "simulated trigger reaches production" pulse
  claimed <- claimProductionTrigger runtime pulse
  assert "simulated Modbus trigger is claimed independent of barcode content" claimed
  queued <- queueProductionInspection runtime settings True 1 preset (pure barcode)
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
  queueProductionInspection runtime settings True 1 preset (pure barcode) (pure preset) >>=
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
        claimed <- claimProductionTrigger runtime triggered
        assert "next simulated Modbus trigger is claimed" claimed
        assert "next cycle queues" =<< queueProductionInspection runtime cfg enabled 1 preset inspectCode recognizePackage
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
  _ <- queueProductionInspection runtime settings False 1 preset (pure barcode) (fail "disabled")
  _ <- waitBarcode runtime
  _ <- stepProductionInspection runtime 20 (pure (pure "wrong text"))
  attempt <- readIORef (productionPending runtime) >>= maybe (fail "missing retry") pure
  maybe (fail "missing job") (within . wait) (activeEngravingJob attempt)
  _ <- stepProductionInspection runtime 20.2 primary
  retry <- finish runtime 20.3 primary
  assert "fresh-frame retry may pass before deadline" (decide False retry == Nothing)
  _ <- queueProductionInspection runtime settings True 1 preset (pure barcode) (pure preset)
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

  -- Modbus level latching is independent of per-frame label decode results.
  latch <- newBarcodeEngravingProductionRuntime
  assert "first PLC high sample is claimed" =<< claimProductionTrigger latch True
  assert "PLC trigger queues without a fresh barcode label" =<< queueProductionInspection latch settings False 1 preset (pure barcode) (fail "disabled")
  _ <- finish latch 40 primary
  claimProductionTrigger latch True >>= assert "held PLC level cannot retrigger after barcode dropout or label changes" . not
  _ <- claimProductionTrigger latch False
  assert "confirmed PLC low rearms next inspection" =<< claimProductionTrigger latch True
  assert "rearmed PLC trigger queues regardless of per-frame label" =<< queueProductionInspection latch settings False 1 preset (pure barcode) (fail "disabled")
  _ <- finish latch 41 primary

  -- Failed triggered frames complete once as NG; a held trigger must not run
  -- the barcode decoder on later frames or start engraving after a barcode NG.
  triggeredCalls <- newIORef (0 :: Int)
  forM_ [pure (validateBarcode False "ng" (Right "")),
         pure (validateBarcode False "" (Right "")),
         ioError (userError "条码识别区域无效"),
         ioError (userError "decoder failed")] $ \scan -> do
    failedRuntime <- newBarcodeEngravingProductionRuntime
    let inspectCode = modifyIORef' triggeredCalls (+1) >> scan
        trigger level = do
          claimed <- claimProductionTrigger failedRuntime level
          when claimed $ do
            queued <- queueProductionInspection failedRuntime settings False 1 preset inspectCode
              (fail "disabled package OCR must not run")
            assert "PLC claim queues inspection without a preview label" queued
          pure claimed
    before <- readIORef triggeredCalls
    forM_ [1..20] $ \_ -> trigger False >>= assert "idle PLC never queues barcode work" . not
    assert "idle polling does not decode" . (== before) =<< readIORef triggeredCalls
    assert "PLC high accepts failed image without a pre-decode" =<< trigger True
    failed <- finish failedRuntime 42 (fail "barcode NG must skip engraving")
    assert "failed triggered barcode produces NG" (maybe False (const True) (decide False failed))
    assert "one trigger performs one barcode inspection" . (== before + 1) =<< readIORef triggeredCalls
    assert "failed inspection completes only once" . (== Nothing) =<<
      stepProductionInspection failedRuntime 43 (fail "no engraving after completion")
    forM_ [1..20] $ \_ -> trigger True >>= assert "held PLC after NG never retries decode" . not
    assert "held trigger adds no decoder calls" . (== before + 1) =<< readIORef triggeredCalls
    _ <- trigger False
    assert "PLC low rearms another failed-frame inspection" =<< trigger True
    _ <- finish failedRuntime 44 (fail "barcode NG must skip engraving")
    assert "new cycle adds exactly one inspection" . (== before + 2) =<< readIORef triggeredCalls

  manual <- PK.newPackagingTextRuntime
  _ <- PK.queuePackagingText manual False preset (pure preset)
  _ <- PK.waitPackagingText manual
  fresh <- inspect settings True (pure barcode) (pure "this product is wrong") primary
  assert "prior successful evaluation cannot authorize current product" (maybe False (const True) (decide True fresh))
  putStrLn "PASS: barcode/sequence before engraving, bank tail lengths, timed retries and current-frame ownership"
  putStrLn "PASS: combined verdict waits for enabled GPU check; mismatch/errors, settings changes and stale results reject"
  putStrLn "PASS: Modbus/held/rearmed triggers independent of per-frame labels, disabled skip, busy rejection and frozen log data"
  putStrLn "PASS: live barcode decoding only during range selection; triggered missing/invalid frames produce one NG without retries"
