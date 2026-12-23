-- One accepted trigger owns barcode, engraving, packaging text and one verdict.
-- The barcode/sequence gate precedes engraving; packaging runs alongside it.
-- All workers own camera snapshots and cannot publish an intermediate OK.
module BarcodeEngravingProduction where

import BarcodeGuard
import Control.Concurrent.Async (Async, async, poll)
import qualified Control.Exception as E
import Control.Monad (when)
import Data.Char (isAlpha, isNumber)
import Data.IORef
import Data.List (intercalate)
import qualified Data.Text as T
import qualified PackagingTextVerification as PK

data ProductionSettings = ProductionSettings
  { productionExpected :: (String, Int, Int)
  , productionReverse :: Bool
  , productionGuard :: Bool
  , productionBankIndex :: Int
  , productionBankName :: String
  , productionSerialLength :: Int
  } deriving (Eq, Show, Read)

data EngravingResult = EngravingResult
  { engravingRaw :: String
  , engravingSerial :: String
  , engravingPassed :: Bool
  , engravingFailure :: String
  } deriving (Eq, Show, Read)

-- Preserve the bank recipe: compare the last N alphanumeric characters from
-- engraving OCR to the entire decoded barcode, with case/leading zeros intact.
compareEngravingText :: Int -> String -> Either String String -> EngravingResult
compareEngravingText serialLength decoded outcome = case outcome of
  Left failure -> EngravingResult "" "" False ("刻字PaddleOCR识别失败：" ++ failure)
  Right raw ->
    let serial = T.unpack $ T.takeEnd serialLength $ T.filter (\c -> isNumber c || isAlpha c) $ T.pack raw
        matched = serialLength > 0 && not (null decoded) && decoded /= "ng" && serial == decoded
    in EngravingResult raw serial matched $
      if matched then "" else if null serial then "未识别到刻字文字" else "刻字与条码不一致"

data ProductionInspection = ProductionInspection
  { productionRequestId :: Integer
  , productionSettings :: ProductionSettings
  , productionBarcode :: BarcodeResult
  , productionEngraving :: Maybe EngravingResult
  , productionPackagingEnabled :: Bool
  , productionPackagingRevision :: Integer
  , productionPackagingPreset :: String
  , productionPackagingResult :: Maybe PK.PackagingTextResult
  } deriving (Eq, Show, Read)

data ActiveInspection = ActiveInspection
  { activeId :: Integer
  , activeSettings :: ProductionSettings
  , activeBarcodeJob :: Async BarcodeResult
  , activeBarcodeResult :: Maybe BarcodeResult
  , activeEngravingStarted :: Maybe Double
  , activeEngravingJob :: Maybe (Async (Either String String))
  , activeEngravingResult :: Maybe EngravingResult
  , activePackagingEnabled :: Bool
  , activePackagingRevision :: Integer
  , activePackagingPreset :: String
  , activePackagingJob :: Maybe (Async PK.PackagingTextResult)
  , activePackagingResult :: Maybe PK.PackagingTextResult
  }

data BarcodeEngravingProductionRuntime = BarcodeEngravingProductionRuntime
  { productionPending :: IORef (Maybe ActiveInspection)
  , productionNextId :: IORef Integer
  , productionTriggerLatched :: IORef Bool
  , barcodeRangeSelectionOpen :: IORef Bool
  -- The first callback renders packaging then engraving controls. The barcode
  -- callback consumes the buttons and current frame's engraving capture action.
  , productionPackagingActions :: IORef (Bool, Bool)
  , productionEngravingCapture :: IORef (Maybe (IO (IO String)))
  }

newBarcodeEngravingProductionRuntime :: IO BarcodeEngravingProductionRuntime
newBarcodeEngravingProductionRuntime = BarcodeEngravingProductionRuntime <$> newIORef Nothing
  <*> newIORef 0 <*> newIORef False <*> newIORef False <*> newIORef (False, False) <*> newIORef Nothing

-- Range selection needs a live barcode even before its input widget receives
-- focus. Track the whole open session; idle production frames never decode.
decodeBarcodeSelection :: BarcodeEngravingProductionRuntime -> IO String -> IO (Maybe String)
decodeBarcodeSelection runtime decode = do
  selecting <- readIORef (barcodeRangeSelectionOpen runtime)
  if not selecting then pure Nothing else do
    value <- decode
    pure $ if null value || value == "ng" then Nothing else Just value

productionInspectionBusy :: BarcodeEngravingProductionRuntime -> IO Bool
productionInspectionBusy runtime = maybe False (const True) <$> readIORef (productionPending runtime)

resetProductionLatch :: BarcodeEngravingProductionRuntime -> IO ()
resetProductionLatch runtime = writeIORef (productionTriggerLatched runtime) False

-- The PLC level, not barcode label changes, defines production-cycle edges.
-- Claim a high sample once and re-arm only after observing the low level.
claimProductionTrigger :: BarcodeEngravingProductionRuntime -> Bool -> IO Bool
claimProductionTrigger runtime triggered
  | not triggered = resetProductionLatch runtime >> pure False
  | otherwise = atomicModifyIORef' (productionTriggerLatched runtime) $ \latched ->
      if latched then (True, False) else (True, True)

storeEngravingCapture :: BarcodeEngravingProductionRuntime -> IO (IO String) -> IO ()
storeEngravingCapture runtime = writeIORef (productionEngravingCapture runtime) . Just

takeEngravingCapture :: BarcodeEngravingProductionRuntime -> IO (IO (IO String))
takeEngravingCapture runtime = atomicModifyIORef' (productionEngravingCapture runtime) $ \capture ->
  (Nothing, maybe (ioError (userError "当前帧未提供刻字识别区域")) id capture)

tryInspection :: IO a -> IO (Either String a)
tryInspection action = E.catch (Right <$> action) $ \failure ->
  case E.fromException failure :: Maybe E.SomeAsyncException of
    Just _ -> E.throwIO (failure :: E.SomeException)
    Nothing -> pure (Left (E.displayException failure))

queueProductionInspection :: BarcodeEngravingProductionRuntime
                          -> ProductionSettings -> Bool -> Integer -> String
                          -> IO BarcodeResult -> IO String -> IO Bool
queueProductionInspection runtime settings enabled revision preset inspect recognize = do
  busy <- productionInspectionBusy runtime
  if busy then pure False else do
      token <- atomicModifyIORef' (productionNextId runtime) $ \n -> (n+1,n+1)
      barcodeJob <- async $ do
        result <- tryInspection inspect
        pure $ either (BarcodeResult (productionGuard settings) BarcodeReadError "" "") id result
      packageJob <- if enabled
        then Just <$> async (PK.comparePackagingText preset <$> tryInspection recognize)
        else pure Nothing
      writeIORef (productionPending runtime) $ Just $ ActiveInspection token settings barcodeJob Nothing
        Nothing Nothing Nothing enabled revision preset packageJob Nothing
      pure True

-- Capture camera memory on the UI thread and run recognition on its own worker.
-- Each retry uses the current frame. Preserve the existing 0.5 s engraving
-- retry window; allow an in-flight request to finish beyond its deadline.
stepProductionInspection :: BarcodeEngravingProductionRuntime -> Double -> IO (IO String)
                         -> IO (Maybe ProductionInspection)
stepProductionInspection runtime now captureEngraving = do
  pending <- readIORef (productionPending runtime)
  case pending of
    Nothing -> pure Nothing
    Just current -> do
      barcode <- advanceBarcode current
      engraving <- advanceEngraving barcode
      package <- advancePackaging engraving
      let primaryDone = case activeBarcodeResult package of
            Nothing -> False
            Just result -> decideProduction (productionGuard (activeSettings package))
              (Just (productionExpected (activeSettings package))) result /= SequenceMatched ||
              maybe False (const True) (activeEngravingResult package)
          packageDone = not (activePackagingEnabled package) || maybe False (const True) (activePackagingResult package)
      case activeBarcodeResult package of
        Just result | primaryDone && packageDone -> do
          writeIORef (productionPending runtime) Nothing
          pure $ Just $ ProductionInspection (activeId package) (activeSettings package) result
            (activeEngravingResult package) (activePackagingEnabled package) (activePackagingRevision package)
            (activePackagingPreset package) (activePackagingResult package)
        _ -> writeIORef (productionPending runtime) (Just package) >> pure Nothing
  where
    advanceBarcode current = case activeBarcodeResult current of
      Just _ -> pure current
      Nothing -> do
        ready <- poll (activeBarcodeJob current)
        case ready of
          Nothing -> pure current
          Just (Left failure) -> E.throwIO failure
          Just (Right result) -> pure current { activeBarcodeResult = Just result }
    start current = do
      captured <- tryInspection captureEngraving
      job <- async $ either (pure . Left) tryInspection captured
      pure current { activeEngravingJob = Just job
                   , activeEngravingStarted = Just (maybe now id (activeEngravingStarted current)) }
    advanceEngraving current = case activeBarcodeResult current of
      Just barcode | decideProduction (productionGuard (activeSettings current))
                     (Just (productionExpected (activeSettings current))) barcode == SequenceMatched ->
        case activeEngravingResult current of
          Just _ -> pure current
          Nothing -> case activeEngravingJob current of
            Nothing -> start current
            Just job -> do
              ready <- poll job
              case ready of
                Nothing -> pure current
                Just (Left failure) -> E.throwIO failure
                Just (Right outcome) -> do
                  let result = compareEngravingText (productionSerialLength (activeSettings current)) (barcodeDecoded barcode) outcome
                      elapsed = now - maybe now id (activeEngravingStarted current)
                  if engravingPassed result || either (const True) (const False) outcome || elapsed >= 0.5
                    then pure current { activeEngravingJob = Nothing, activeEngravingResult = Just result }
                    else start current { activeEngravingJob = Nothing }
      _ -> pure current
    advancePackaging current = case activePackagingJob current of
      Nothing -> pure current
      Just job -> do
        ready <- poll job
        case ready of
          Nothing -> pure current
          Just (Left failure) -> E.throwIO failure
          Just (Right result) -> pure current { activePackagingJob = Nothing, activePackagingResult = Just result }

productionFailure :: Maybe ProductionSettings -> Bool -> Integer -> ProductionInspection -> Maybe String
productionFailure liveSettings enabled revision inspection =
  let settings = productionSettings inspection
      barcode = productionBarcode inspection
      primary = case decideProduction (productionGuard settings) (Just (productionExpected settings)) barcode of
        ProductionRejected reason -> ["条码校验失败：" ++ reason]
        SequenceMismatched -> ["条码顺号不连续"]
        SequenceUnconfigured -> ["未设置条码起始号及顺号区域"]
        SequenceMatched -> case productionEngraving inspection of
          Nothing -> ["刻字识别未完成"]
          Just result | not (engravingPassed result) -> [engravingFailure result]
          _ -> []
      changed = if liveSettings == Just settings then []
                else ["顺号、银行、Reverse或印字校验设置在生产检测过程中改变，请重新触发"]
      packageFailure
        | enabled /= productionPackagingEnabled inspection ||
          (enabled && revision /= productionPackagingRevision inspection) =
            ["包装盒文字比对设置在生产检测过程中改变，请重新触发"]
        | not (productionPackagingEnabled inspection) = []
        | otherwise = case productionPackagingResult inspection of
            Nothing -> ["包装盒文字比对未完成"]
            Just result | not (PK.packagingTextPassed result) ->
              ["包装盒文字校验失败：" ++ PK.packagingTextReason result]
            _ -> []
      failures = primary ++ changed ++ packageFailure
  in if null failures then Nothing else Just (intercalate "；" failures)

formatPackagingProduction :: ProductionInspection -> String
formatPackagingProduction inspection
  | not (productionPackagingEnabled inspection) = "[包装盒文字比对关闭] 已跳过；仅检查条码、顺号及刻字\n"
  | otherwise = case productionPackagingResult inspection of
      Nothing -> "[包装盒文字比对开启] NG 未完成\n"
      Just result -> "[包装盒文字比对开启] " ++
        (if PK.packagingTextPassed result then "OK " else "NG ") ++ PK.packagingTextReason result ++
        " 预设=" ++ PK.packagingExpectedText result ++ " 识别=" ++ PK.packagingRecognizedText result ++ "\n"
