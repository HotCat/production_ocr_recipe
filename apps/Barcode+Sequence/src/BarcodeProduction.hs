-- One trigger owns both camera regions and one final production completion.
-- A barcode completion alone cannot authorize an OK or advance the sequence.
module BarcodeProduction where

import BarcodeGuard
import qualified PackagingTextVerification as PK
import Control.Concurrent.Async (Async, async, concurrently, poll)
import qualified Control.Exception as E
import Control.Monad (when)
import Data.IORef

data ProductionInspection = ProductionInspection
  { productionRequestId :: Integer
  , productionBarcode :: BarcodeResult
  , productionPackagingEnabled :: Bool
  , productionPackagingRevision :: Integer
  , productionPackagingPreset :: String
  , productionPackagingResult :: Maybe PK.PackagingTextResult
  } deriving (Eq, Show, Read)

data BarcodeProductionRuntime = BarcodeProductionRuntime
  { productionPending :: IORef (Maybe (Async ProductionInspection))
  , productionTriggerLatched :: IORef Bool
  , barcodeRangeSelectionOpen :: IORef Bool
  , productionNextId :: IORef Integer
  }

newBarcodeProductionRuntime :: IO BarcodeProductionRuntime
newBarcodeProductionRuntime = BarcodeProductionRuntime <$> newIORef Nothing
  <*> newIORef False <*> newIORef False <*> newIORef 0

productionInspectionBusy :: BarcodeProductionRuntime -> IO Bool
productionInspectionBusy runtime = maybe False (const True) <$> readIORef (productionPending runtime)

resetProductionLatch :: BarcodeProductionRuntime -> IO ()
resetProductionLatch runtime = writeIORef (productionTriggerLatched runtime) False

-- The input widget's focus flag is not the selection session: it starts false
-- before the operator clicks the widget. Track the entire open session instead.
-- Ordinary camera frames never run the decoder, even with no sequence set yet.
decodeBarcodeSelection :: BarcodeProductionRuntime -> IO String -> IO (Maybe String)
decodeBarcodeSelection runtime decode = do
  selecting <- readIORef (barcodeRangeSelectionOpen runtime)
  if not selecting then pure Nothing else do
    value <- decode
    pure $ if null value || value == "ng" then Nothing else Just value

-- Eligibility depends only on the PLC cycle and worker availability, never on
-- a live barcode. Reset on a successful low sample even while a job is busy.
productionTriggerReady :: BarcodeProductionRuntime -> Bool -> Bool -> IO Bool
productionTriggerReady runtime pulse triggered
  | not triggered = resetProductionLatch runtime >> pure False
  | otherwise = do
      latched <- readIORef (productionTriggerLatched runtime)
      busy <- productionInspectionBusy runtime
      pure (not busy && (pulse || not latched))

tryInspection :: IO a -> IO (Either String a)
tryInspection action = E.catch (Right <$> action) $ \failure ->
  case E.fromException failure :: Maybe E.SomeAsyncException of
    Just _ -> E.throwIO (failure :: E.SomeException)
    Nothing -> pure (Left (E.displayException failure))

-- Decode/OCR and packaging OCR may finish in either order. Publish the pair
-- only after both finish. Disabling the packaging guard skips its action.
inspectProductionWith :: Integer -> Bool -> Bool -> Integer -> String
                      -> IO BarcodeResult -> IO String -> IO ProductionInspection
inspectProductionWith requestId barcodeGuard packagingEnabled revision preset inspect recognize = do
  (barcode, packaging) <- concurrently
    (do outcome <- tryInspection inspect
        pure $ either (BarcodeResult barcodeGuard BarcodeReadError "" "") id outcome)
    (if packagingEnabled
       then Just . PK.comparePackagingText preset <$> tryInspection recognize
       else pure Nothing)
  pure (ProductionInspection requestId barcode packagingEnabled revision preset packaging)

-- Simulated triggers and 检测一次 are one-shot pulses. For a real PLC level,
-- latch the accepted trigger before decoding its captured image. No barcode,
-- an invalid ROI or a decoder failure must complete once as NG, not cause a
-- retry on a later camera frame. Only a low PLC sample rearms a real cycle.
queueProductionInspection :: BarcodeProductionRuntime -> Bool -> Bool
                         -> Bool -> Bool -> Integer -> String
                         -> IO BarcodeResult -> IO String -> IO Bool
queueProductionInspection runtime pulse triggered barcodeGuard packagingEnabled revision preset inspect recognize = do
  ready <- productionTriggerReady runtime pulse triggered
  if not ready then pure False else do
    writeIORef (productionTriggerLatched runtime) True
    requestId <- atomicModifyIORef' (productionNextId runtime) (\n -> (n+1,n+1))
    job <- async (inspectProductionWith requestId barcodeGuard packagingEnabled revision preset inspect recognize)
    writeIORef (productionPending runtime) (Just job)
    pure True

pollProductionInspection :: BarcodeProductionRuntime -> IO (Maybe ProductionInspection)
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

decideCombinedProduction :: Bool -> Bool -> Integer -> Maybe (String, Int, Int)
                         -> ProductionInspection -> ProductionDecision
decideCombinedProduction guard enabled revision expected inspection =
  let barcodeDecision = decideProduction guard expected (productionBarcode inspection)
      failure = packagingProductionFailure enabled revision inspection
  in if null failure then barcodeDecision else ProductionRejected $
       (case barcodeDecision of
          ProductionRejected reason -> reason ++ "；"
          SequenceMismatched -> "顺号不连续；"
          _ -> "") ++ "包装盒文字校验失败：" ++ failure

formatPackagingProduction :: ProductionInspection -> String
formatPackagingProduction inspection
  | not (productionPackagingEnabled inspection) = "[包装盒文字比对关闭] 已跳过；仅检查条码及顺号\n"
  | otherwise = case productionPackagingResult inspection of
      Nothing -> "[包装盒文字比对开启] NG 未完成\n"
      Just result -> "[包装盒文字比对开启] " ++
        (if PK.packagingTextPassed result then "OK " else "NG ") ++ PK.packagingTextReason result ++
        " 预设=" ++ PK.packagingExpectedText result ++ " 识别=" ++ PK.packagingRecognizedText result ++ "\n"
