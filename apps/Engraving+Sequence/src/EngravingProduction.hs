-- A PLC/manual trigger owns one timed engraving scan and optional packaging
-- check. Neither a previous calibration nor an early engraving pass can publish
-- a production verdict. All OCR runs outside the camera/UI thread.
module EngravingProduction where

import Control.Concurrent.Async (Async, async, poll)
import qualified Control.Exception as E
import Data.IORef
import Data.List (intercalate)
import qualified PackagingTextVerification as PK
import SerialNumberFilter

data SequenceTarget = SequenceTarget
  { targetNumber :: String
  , targetStart :: Int
  , targetEnd :: Int
  , targetReverse :: Bool
  , targetFilter :: SerialNumberFilter
  } deriving (Eq, Show, Read)

data EngravingResult = EngravingResult
  { engravingRaw :: String
  , engravingSerial :: String
  , engravingPassed :: Bool
  , engravingFailure :: String
  } deriving (Eq, Show, Read)

compareEngravingText :: SequenceTarget -> Either String String -> EngravingResult
compareEngravingText target outcome = case outcome of
  Left failure -> EngravingResult "" "" False ("PaddleOCR识别失败：" ++ failure)
  Right raw -> case extractSerialNumber (targetFilter target) raw of
    Left failure -> EngravingResult raw "" False failure
    Right serial ->
      let digits = serial
          value = take (abs (targetEnd target - targetStart target)) $
            drop (min (targetStart target) (targetEnd target)) digits
          validRange = min (targetStart target) (targetEnd target) >= length (serialPrefix (targetFilter target)) &&
            max (targetStart target) (targetEnd target) <= length serial
          matched = validRange && not (null (targetNumber target)) && value == targetNumber target
      in EngravingResult raw digits matched $
        if matched then "" else if not validRange then "顺号区域必须位于过滤后的序列号数字部分，请重新选择" else "刻字顺号不连续"

data ProductionInspection = ProductionInspection
  { productionRequestId :: Integer
  , productionTarget :: SequenceTarget
  , productionEngraving :: EngravingResult
  , productionPackagingEnabled :: Bool
  , productionPackagingRevision :: Integer
  , productionPackagingPreset :: String
  , productionPackagingResult :: Maybe PK.PackagingTextResult
  } deriving (Eq, Show, Read)

data ActiveInspection = ActiveInspection
  { activeId :: Integer
  , activeTarget :: SequenceTarget
  , activeReadyAt :: Double
  , activeFirstAttempt :: Maybe Double
  , activeEngravingJob :: Maybe (Async (Either String String))
  , activeEngravingResult :: Maybe EngravingResult
  , activePackagingEnabled :: Bool
  , activePackagingRevision :: Integer
  , activePackagingPreset :: String
  , activePackagingJob :: Maybe (Async PK.PackagingTextResult)
  , activePackagingResult :: Maybe PK.PackagingTextResult
  }

data EngravingProductionRuntime = EngravingProductionRuntime
  { productionPending :: IORef (Maybe ActiveInspection)
  , productionNextId :: IORef Integer
  , productionTriggerHeld :: IORef Bool
  , productionFilterSeen :: IORef (Maybe SerialNumberFilter)
  }

newEngravingProductionRuntime :: IO EngravingProductionRuntime
newEngravingProductionRuntime = EngravingProductionRuntime <$> newIORef Nothing
  <*> newIORef 0 <*> newIORef False <*> newIORef Nothing

productionInspectionBusy :: EngravingProductionRuntime -> IO Bool
productionInspectionBusy runtime = maybe False (const True) <$> readIORef (productionPending runtime)

productionTriggerRising :: EngravingProductionRuntime -> Bool -> IO Bool
productionTriggerRising runtime triggered = atomicModifyIORef' (productionTriggerHeld runtime) $
  \previous -> (triggered, triggered && not previous)

tryInspection :: IO a -> IO (Either String a)
tryInspection action = E.catch (Right <$> action) $ \failure ->
  case E.fromException failure :: Maybe E.SomeAsyncException of
    Just _ -> E.throwIO (failure :: E.SomeException)
    Nothing -> pure (Left (E.displayException failure))

-- Capture copies camera memory on the UI thread before handing the owned
-- snapshot to an OCR worker. Capture failures become NG; cancellation propagates.
startRecognition :: IO (IO String) -> IO (Async (Either String String))
startRecognition capture = do
  snapshot <- tryInspection capture
  async $ either (pure . Left) tryInspection snapshot

queueProductionInspection :: EngravingProductionRuntime -> Double -> SequenceTarget
                          -> Double -> Bool -> Integer -> String -> IO (IO String) -> IO Bool
queueProductionInspection runtime now target lag enabled revision preset capturePackaging = do
  busy <- productionInspectionBusy runtime
  if busy then pure False else do
    token <- atomicModifyIORef' (productionNextId runtime) $ \n -> (n+1,n+1)
    packageJob <- if enabled then do
      snapshot <- tryInspection capturePackaging
      Just <$> async (PK.comparePackagingText preset <$> either (pure . Left) tryInspection snapshot)
      else pure Nothing
    let delay = if isNaN lag || isInfinite lag then 0 else max 0 lag
    writeIORef (productionPending runtime) $ Just $ ActiveInspection token target (now + delay)
      Nothing Nothing Nothing enabled revision preset packageJob Nothing
    pure True

-- Preserve the motion-sense-lag and 0.5 s retry window for a well-formed but
-- unexpected sequence number. Invalid serial format fails on its first reply.
stepProductionInspection :: EngravingProductionRuntime -> Double -> IO (IO String)
                         -> IO (Maybe ProductionInspection)
stepProductionInspection runtime now captureEngraving = do
  pending <- readIORef (productionPending runtime)
  case pending of
    Nothing -> pure Nothing
    Just current -> do
      primary <- advanceEngraving current
      package <- advancePackaging primary
      case (activeEngravingResult package, activePackagingResult package) of
        (Just engraving, result) | null (engravingSerial engraving) ||
          not (activePackagingEnabled package) || maybe False (const True) result -> do
          writeIORef (productionPending runtime) Nothing
          pure $ Just $ ProductionInspection (activeId package) (activeTarget package) engraving
            (activePackagingEnabled package) (activePackagingRevision package) (activePackagingPreset package) result
        _ -> writeIORef (productionPending runtime) (Just package) >> pure Nothing
  where
    start current = do
      job <- startRecognition captureEngraving
      pure current { activeEngravingJob = Just job
                   , activeFirstAttempt = Just (maybe now id (activeFirstAttempt current)) }
    advanceEngraving current = case activeEngravingResult current of
      Just _ -> pure current
      Nothing -> case activeEngravingJob current of
        Nothing | now >= activeReadyAt current -> start current
                | otherwise -> pure current
        Just job -> do
          ready <- poll job
          case ready of
            Nothing -> pure current
            Just (Left failure) -> E.throwIO failure
            Just (Right outcome) -> do
              let result = compareEngravingText (activeTarget current) outcome
                  elapsed = now - maybe now id (activeFirstAttempt current)
              let formatInvalid = either (const False)
                    (either (const True) (const False) . extractSerialNumber (targetFilter (activeTarget current))) outcome
              if engravingPassed result || formatInvalid || either (const True) (const False) outcome || elapsed >= 0.5
                then pure current { activeEngravingJob = Nothing, activeEngravingResult = Just result }
                else start current { activeEngravingJob = Nothing }
    advancePackaging current = case activePackagingJob current of
      Nothing -> pure current
      Just job -> do
        ready <- poll job
        case ready of
          Nothing -> pure current
          Just (Left failure) -> E.throwIO failure
          Just (Right result) -> pure current { activePackagingJob = Nothing, activePackagingResult = Just result }

-- Compare the frozen target against the live target before advancing it. Edits
-- to the sequence or Reverse while OCR runs must not authorize a different item.
productionFailure :: Maybe SequenceTarget -> Bool -> Integer -> ProductionInspection -> Maybe String
productionFailure liveTarget enabled revision inspection =
  let engraving = productionEngraving inspection
      primary = if engravingPassed engraving then [] else [engravingFailure engraving]
      settings = if liveTarget == Just (productionTarget inspection) then []
                 else ["起始号、顺号区域、Reverse或序列号过滤设置在生产检测过程中改变，请重新触发"]
      packageFailure
        | enabled /= productionPackagingEnabled inspection ||
          (enabled && revision /= productionPackagingRevision inspection) =
            ["包装盒文字比对设置在生产检测过程中改变，请重新触发"]
        | not (productionPackagingEnabled inspection) = []
        | null (engravingSerial engraving) = [] -- Format/OCR failure already makes this cycle NG immediately.
        | otherwise = case productionPackagingResult inspection of
            Nothing -> ["包装盒文字比对未完成"]
            Just result | not (PK.packagingTextPassed result) ->
              ["包装盒文字校验失败：" ++ PK.packagingTextReason result]
            _ -> []
      failures = primary ++ settings ++ packageFailure
  in if null failures then Nothing else Just (intercalate "；" failures)

formatPackagingProduction :: ProductionInspection -> String
formatPackagingProduction inspection
  | not (productionPackagingEnabled inspection) = "[包装盒文字比对关闭] 已跳过；仅检查刻字及顺号\n"
  | otherwise = case productionPackagingResult inspection of
      Nothing | null (engravingSerial (productionEngraving inspection)) ->
        "[包装盒文字比对开启] 刻字格式或OCR已NG，未等待包装盒结果\n"
      Nothing -> "[包装盒文字比对开启] NG 未完成\n"
      Just result -> "[包装盒文字比对开启] " ++
        (if PK.packagingTextPassed result then "OK " else "NG ") ++ PK.packagingTextReason result ++
        " 预设=" ++ PK.packagingExpectedText result ++ " 识别=" ++ PK.packagingRecognizedText result ++ "\n"
