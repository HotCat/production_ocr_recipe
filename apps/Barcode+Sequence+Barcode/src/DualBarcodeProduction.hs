-- One trigger owns two barcode regions, optional packaging text, and one final
-- production completion. Barcode completion alone cannot authorize an OK or
-- advance the sequence. Manual calibration never supplies production results.
module DualBarcodeProduction where

import BarcodeGuard
import DualBarcode (BarcodePairResult(..), decideBarcodePair)
import qualified PackagingTextVerification as PK
import Control.Concurrent.Async (Async, async, concurrently, poll)
import qualified Control.Exception as E
import Control.Monad (when)
import Data.IORef

data ProductionInspection = ProductionInspection
  { productionRequestId :: Integer
  , productionBarcodePair :: BarcodePairResult
  , productionPackagingEnabled :: Bool
  , productionPackagingRevision :: Integer
  , productionPackagingPreset :: String
  , productionPackagingResult :: Maybe PK.PackagingTextResult
  } deriving (Eq, Show, Read)

data DualBarcodeProductionRuntime = DualBarcodeProductionRuntime
  { productionPending :: IORef (Maybe (Async ProductionInspection))
  , productionTriggerLatched :: IORef Bool
  , barcodeRangeSelectionOpen :: IORef Bool
  , productionNextId :: IORef Integer
  -- Render the packaging inspector before the packaging barcode header, then
  -- consume its buttons in the product callback after both barcode ROIs exist.
  , productionPackagingActions :: IORef (Bool, Bool)
  }

newDualBarcodeProductionRuntime :: IO DualBarcodeProductionRuntime
newDualBarcodeProductionRuntime = DualBarcodeProductionRuntime <$> newIORef Nothing
  <*> newIORef False <*> newIORef False <*> newIORef 0 <*> newIORef (False, False)

-- Range selection needs live product-barcode text before the widget receives
-- focus as well as during selection. Idle production frames never decode.
decodeBarcodeSelection :: DualBarcodeProductionRuntime -> IO String -> IO (Maybe String)
decodeBarcodeSelection runtime decode = do
  selecting <- readIORef (barcodeRangeSelectionOpen runtime)
  if not selecting then pure Nothing else do
    value <- decode
    pure $ if null value || value == "ng" then Nothing else Just value

productionInspectionBusy :: DualBarcodeProductionRuntime -> IO Bool
productionInspectionBusy runtime = maybe False (const True) <$> readIORef (productionPending runtime)

resetProductionLatch :: DualBarcodeProductionRuntime -> IO ()
resetProductionLatch runtime = writeIORef (productionTriggerLatched runtime) False

-- Claim a Modbus high level exactly once, independently of any per-frame
-- barcode result. A confirmed low level is the only production re-arm signal.
claimProductionTrigger :: DualBarcodeProductionRuntime -> Bool -> IO Bool
claimProductionTrigger runtime triggered
  | not triggered = resetProductionLatch runtime >> pure False
  | otherwise = atomicModifyIORef' (productionTriggerLatched runtime) $ \latched ->
      if latched then (True, False) else (True, True)

tryInspection :: IO a -> IO (Either String a)
tryInspection action = E.catch (Right <$> action) $ \failure ->
  case E.fromException failure :: Maybe E.SomeAsyncException of
    Just _ -> E.throwIO (failure :: E.SomeException)
    Nothing -> pure (Left (E.displayException failure))

-- The barcode pair and packaging OCR may finish in either order. Publish once
-- only after both finish. Disabling the packaging guard skips its action.
inspectProductionWith :: Integer -> Bool -> Bool -> Bool -> Integer -> String
                      -> IO BarcodePairResult -> IO String -> IO ProductionInspection
inspectProductionWith requestId productGuard packagingGuard packagingEnabled revision preset inspect recognize = do
  (barcode, packaging) <- concurrently
    (do outcome <- tryInspection inspect
        let failure reason = BarcodePairResult
              (BarcodeResult productGuard BarcodeReadError "" "" reason)
              (BarcodeResult packagingGuard BarcodeReadError "" "" reason)
        pure $ either failure id outcome)
    (if packagingEnabled
       then Just . PK.comparePackagingText preset <$> tryInspection recognize
       else pure Nothing)
  pure (ProductionInspection requestId barcode packagingEnabled revision preset packaging)

-- The caller claims the PLC level before capturing images. This worker only
-- launches that claimed inspection; it does not infer a trigger from labels.
queueProductionInspection :: DualBarcodeProductionRuntime
                         -> Bool -> Bool -> Bool -> Integer -> String
                         -> IO BarcodePairResult -> IO String -> IO Bool
queueProductionInspection runtime productGuard packagingGuard packagingEnabled revision preset inspect recognize = do
  busy <- productionInspectionBusy runtime
  if busy then pure False else do
    requestId <- atomicModifyIORef' (productionNextId runtime) (\n -> (n+1,n+1))
    job <- async (inspectProductionWith requestId productGuard packagingGuard packagingEnabled revision preset inspect recognize)
    writeIORef (productionPending runtime) (Just job)
    pure True

pollProductionInspection :: DualBarcodeProductionRuntime -> IO (Maybe ProductionInspection)
pollProductionInspection runtime = do
  task <- readIORef (productionPending runtime)
  case task of
    Nothing -> pure Nothing
    Just job -> do
      outcome <- poll job
      case outcome of
        Nothing -> pure Nothing
        Just response -> do
          writeIORef (productionPending runtime) Nothing
          -- Worker exceptions normally become NG inside inspectProductionWith.
          -- Preserve asynchronous cancellation instead of publishing a fake OK.
          either E.throwIO (pure . Just) response

packagingProductionFailure :: Bool -> Integer -> ProductionInspection -> String
packagingProductionFailure enabled revision inspection
  | enabled /= productionPackagingEnabled inspection ||
    (enabled && revision /= productionPackagingRevision inspection) =
      "包装盒文字比对设置在生产检测过程中改变，请重新触发"
  | not (productionPackagingEnabled inspection) = ""
  | otherwise = case productionPackagingResult inspection of
      Nothing -> "包装盒文字比对未完成"
      Just result | not (PK.packagingTextPassed result) -> PK.packagingTextReason result
      _ -> ""

decideCombinedProduction :: Bool -> Bool -> Bool -> Integer -> Maybe (String, Int, Int)
                         -> ProductionInspection -> ProductionDecision
decideCombinedProduction productGuard packagingGuard enabled revision expected inspection =
  let barcodeDecision = decideBarcodePair productGuard packagingGuard expected (productionBarcodePair inspection)
      failure = packagingProductionFailure enabled revision inspection
  in if null failure then barcodeDecision else ProductionRejected $
       (case barcodeDecision of
          ProductionRejected reason -> reason ++ "；"
          SequenceMismatched -> "顺号不连续；"
          _ -> "") ++ "包装盒文字校验失败：" ++ failure

formatPackagingProduction :: ProductionInspection -> String
formatPackagingProduction inspection
  | not (productionPackagingEnabled inspection) = "[包装盒文字比对关闭] 已跳过；仅检查双条码及顺号\n"
  | otherwise = case productionPackagingResult inspection of
      Nothing -> "[包装盒文字比对开启] NG 未完成\n"
      Just result -> "[包装盒文字比对开启] " ++
        (if PK.packagingTextPassed result then "OK " else "NG ") ++ PK.packagingTextReason result ++
        " 预设=" ++ PK.packagingExpectedText result ++ " 识别=" ++ PK.packagingRecognizedText result ++ "\n"
