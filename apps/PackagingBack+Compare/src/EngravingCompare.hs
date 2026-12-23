{-# LANGUAGE OverloadedStrings #-}
module EngravingCompare where

import Control.Concurrent.Async (Async, async, poll)
import qualified Control.Exception as E
import Control.Monad (filterM)
import Data.Char (isSpace)
import Data.IORef
import Data.List (isInfixOf)
import qualified Data.Text as T
import GHC.Clock (getMonotonicTimeNSec)
import Data.Word (Word64)
import System.Environment (lookupEnv)
import System.IO (hPutStrLn, stderr)
import Text.Read (readMaybe)

-- Preserve Chinese, Latin case, digits and punctuation. OCR layout whitespace
-- and the two common colon widths do not change the intended engraving.
normalizeEngraving :: String -> String
normalizeEngraving = map colon . filter (not . isSpace)
  where colon '：' = ':'
        colon c = c

data ComparisonResult = ComparisonResult
  { expectedText :: String
  , recognizedText :: String
  , comparisonPassed :: Bool
  , comparisonDetail :: String
  } deriving (Eq, Show, Read)

compareEngraving :: String -> Either String String -> ComparisonResult
compareEngraving expected recognized
  | null (normalizeEngraving expected) = result "" False "未设置预设文字"
  | otherwise = case recognized of
      Left failure -> result "" False ("PaddleOCR: " ++ failure)
      Right raw
        | null (normalizeEngraving raw) -> result raw False "未识别到包装盒背面文字"
        | normalizeEngraving expected `isInfixOf` normalizeEngraving raw -> result raw True "识别包装盒背面文字包含预设文字"
        | otherwise -> result raw False "识别包装盒背面文字未包含预设文字"
  where result raw passed detail = ComparisonResult expected raw passed detail

inspectEngravingWith :: IO String -> String -> IO ComparisonResult
inspectEngravingWith recognize expected
  | null (normalizeEngraving expected) = pure (compareEngraving expected (Right ""))
  | otherwise = do
      outcome <- tryComparisonInput recognize
      pure (compareEngraving expected outcome)

-- ROI construction/cloning also runs after the trigger has been claimed.
-- Convert a synchronous capture exception into a queued NG, not a lost edge.
tryComparisonInput :: IO a -> IO (Either String a)
tryComparisonInput action = E.catch (Right <$> action) $ \failure ->
  case E.fromException failure :: Maybe E.SomeAsyncException of
    Just _ -> E.throwIO (failure :: E.SomeException)
    Nothing -> pure (Left (E.displayException failure))

formatComparison :: ComparisonResult -> String
formatComparison result = (if comparisonPassed result then "OK " else "NG ") ++
  comparisonDetail result ++ " 预设=" ++ schemeString (expectedText result) ++
  " 识别=" ++ schemeString (recognizedText result) ++ "\n"

-- A database error must never consume a completed inspection before the PLC
-- receives a verdict. Persist before OK as usual; on failure stop the line
-- with NG and make the storage problem visible instead of losing the cycle.
persistComparisonWith :: (ComparisonResult -> IO ()) -> ComparisonResult -> IO ComparisonResult
persistComparisonWith persist result = E.catch (persist result >> pure result) $ \failure ->
  case E.fromException failure :: Maybe E.SomeAsyncException of
    Just _ -> E.throwIO (failure :: E.SomeException)
    Nothing -> do
      let failed = result { comparisonPassed = False
            , comparisonDetail = "生产日志写入失败，禁止OK：" ++ E.displayException failure }
      hPutStrLn stderr ("[EngravingCompare] " ++ formatComparison failed)
      pure failed

-- Encode literal Unicode for husk-scheme instead of Haskell's numeric escapes.
schemeString :: String -> String
schemeString value = '"' : concatMap escape value ++ "\""
  where escape '"' = "\\\""
        escape '\\' = "\\\\"
        escape '\n' = "\\n"
        escape '\r' = "\\r"
        escape '\t' = "\\t"
        escape c = [c]

data ComparisonRuntime = ComparisonRuntime
  { comparisonPreset :: IORef T.Text
  , comparisonSettings :: IORef (Maybe (T.Text, Int))
  , comparisonRevision :: IORef Integer
  , comparisonPending :: IORef (Maybe PendingComparison)
  , comparisonEvaluation :: IORef (Maybe PendingComparison)
  -- Timed-out safe FFI calls may still be returning from native code. Keep
  -- ownership until they finish; never block the UI cancelling them or launch
  -- unbounded replacements. New PLC requests fail closed while they drain.
  , comparisonDraining :: IORef [Async ComparisonResult]
  , comparisonNextId :: IORef Integer
  , comparisonTriggerHeld :: IORef Bool
  , comparisonTriggerHighSince :: IORef (Maybe Word64)
  , comparisonTriggerWaitWarned :: IORef Bool
  , comparisonLastResult :: IORef (Maybe ComparisonResult)
  , comparisonLastResultId :: IORef Integer
  , comparisonIndicatorUntil :: IORef Word64
  , comparisonPlotCapacity :: Int
  , comparisonPlotResults :: IORef [TriggerCycle]
  }

data TriggerCycle = TriggerCycle
  { triggerEdges :: [(Word64, Bool)]
  , triggerVerdict :: Maybe Bool
  }
  deriving (Eq, Show, Read)

data PendingComparison = PendingComparison
  { pendingRevision :: Integer, pendingProduction :: Bool
  , pendingExpected :: String, pendingId :: Integer
  , pendingStarted :: Word64, pendingTimeoutMs :: Int
  , pendingTask :: Async ComparisonResult
  }

data CompletedInspection = InspectionCompleted Bool ComparisonResult | InspectionDiscarded Bool ComparisonResult
  deriving (Eq, Show)

newComparisonRuntime :: IO ComparisonRuntime
newComparisonRuntime = do
  preset <- newIORef "客服电话：96008"
  settings <- newIORef Nothing
  revision <- newIORef 0
  pending <- newIORef Nothing
  evaluation <- newIORef Nothing
  draining <- newIORef []
  nextId <- newIORef 0
  triggerHeld <- newIORef False
  triggerHighSince <- newIORef Nothing
  triggerWaitWarned <- newIORef False
  lastResult <- newIORef Nothing
  lastResultId <- newIORef 0
  indicatorUntil <- newIORef 0
  configured <- lookupEnv "PACKAGING_BACK_COMPARE_PLOT_CAPACITY"
  let capacity = case configured >>= readMaybe of
        Just value | value >= 5 && value <= 100 -> value
        _ -> 10
  plotResults <- newIORef []
  hPutStrLn stderr ("[EngravingCompare] production waveform ring buffer capacity=" ++ show capacity)
  pure $ ComparisonRuntime preset settings revision pending evaluation draining nextId triggerHeld
    triggerHighSince triggerWaitWarned lastResult lastResultId indicatorUntil capacity plotResults

-- Store one PLC high/low waveform per production cycle. Configured capacity is
-- the number of recent trigger cycles, not the number of rendered samples.
recordTriggerTransition :: ComparisonRuntime -> Word64 -> Bool -> IO ()
recordTriggerTransition runtime now current =
  atomicModifyIORef' (comparisonPlotResults runtime) $ \cycles ->
    if current then
      let updated = cycles ++ [TriggerCycle [(now, True)] Nothing]
      in (drop (max 0 (length updated - comparisonPlotCapacity runtime)) updated, ())
    else case reverse cycles of
      [] -> (cycles, ())
      lastCycle:older ->
        let closed = lastCycle { triggerEdges = triggerEdges lastCycle ++ [(now, False)] }
        in (reverse (closed:older), ())

recordProductionPlotResult :: ComparisonRuntime -> Bool -> IO ()
recordProductionPlotResult runtime passed = atomicModifyIORef' (comparisonPlotResults runtime) $ \cycles ->
  case reverse cycles of
    [] -> (cycles, ())
    current:older -> case triggerVerdict current of
      Just _ -> (cycles, ())
      Nothing -> (reverse (current {triggerVerdict = Just passed}:older), ())

comparisonBusy :: ComparisonRuntime -> IO Bool
comparisonBusy runtime = do
  production <- readIORef (comparisonPending runtime)
  evaluation <- readIORef (comparisonEvaluation runtime)
  pure (present production || present evaluation)
  where present = maybe False (const True)

-- Changing profiles/preset invalidates a pending result without blocking the UI.
syncComparisonSettings :: ComparisonRuntime -> Int -> IO ()
syncComparisonSettings runtime profile = do
  current <- readIORef (comparisonPreset runtime)
  previous <- readIORef (comparisonSettings runtime)
  if previous == Just (current, profile) then pure () else do
    writeIORef (comparisonSettings runtime) (Just (current, profile))
    modifyIORef' (comparisonRevision runtime) (+1)
    writeIORef (comparisonLastResult runtime) Nothing

triggerRising :: ComparisonRuntime -> Bool -> IO Bool
triggerRising runtime triggered = do
  previous <- atomicModifyIORef' (comparisonTriggerHeld runtime) $ \previous -> (triggered, previous)
  if previous == triggered then pure () else do
    now <- getMonotonicTimeNSec
    recordTriggerTransition runtime now triggered
    writeIORef (comparisonTriggerHighSince runtime) (if triggered then Just now else Nothing)
    writeIORef (comparisonTriggerWaitWarned runtime) False
    hPutStrLn stderr ("[EngravingCompare] PLC trigger " ++ if triggered then "HIGH" else "LOW (rearmed)")
  pure (triggered && not previous)

-- A live preview with no pending OCR can mean that the PLC reset was never
-- observed. Diagnose this separately from an OCR timeout; never invent a low
-- edge, which would allow a held 77 to inspect the same product repeatedly.
warnWaitingForTriggerResetAt :: ComparisonRuntime -> Word64 -> IO Bool
warnWaitingForTriggerResetAt runtime now = do
  since <- readIORef (comparisonTriggerHighSince runtime)
  warned <- readIORef (comparisonTriggerWaitWarned runtime)
  pending <- readIORef (comparisonPending runtime)
  case (since, pending) of
    (Just started, Nothing) | not warned && now >= started && now - started >= 2000000000 -> do
      writeIORef (comparisonTriggerWaitWarned runtime) True
      hPutStrLn stderr "[EngravingCompare] WARNING: PLC trigger is still HIGH with no production OCR pending; waiting for a successful LOW read before the next inspection. Check PLC register 10 reset timing and Modbus read errors. No additional verdict was generated."
      pure True
    _ -> pure False

queueComparison :: ComparisonRuntime -> Bool -> IO String -> IO Bool
queueComparison runtime production recognize = do
  setting <- lookupEnv "PACKAGING_BACK_COMPARE_INSPECTION_TIMEOUT_MS"
  let deadline = case setting >>= readMaybe of
        Just value | value > 0 && value <= 3600000 -> value
        _ -> 10000
  queueComparisonWithTimeout deadline runtime production recognize

-- A separate evaluation slot prevents a calibration request from silently
-- consuming a PLC edge. Both slots are bounded, and each captures its own ROI.
queueComparisonWithTimeout :: Int -> ComparisonRuntime -> Bool -> IO String -> IO Bool
queueComparisonWithTimeout deadline runtime production recognize = do
  let slot = if production then comparisonPending runtime else comparisonEvaluation runtime
  pending <- readIORef slot
  productionPending <- readIORef (comparisonPending runtime)
  case pending of
    Just _ -> pure False
    Nothing | not production && maybe False (const True) productionPending -> pure False
    Nothing -> do
      expected <- T.unpack <$> readIORef (comparisonPreset runtime)
      revision <- readIORef (comparisonRevision runtime)
      draining <- readIORef (comparisonDraining runtime) >>= filterM (fmap (maybe True (const False)) . poll)
      writeIORef (comparisonDraining runtime) draining
      requestId <- atomicModifyIORef' (comparisonNextId runtime) (\n -> (n+1,n+1))
      started <- getMonotonicTimeNSec
      let action = if null draining then recognize else ioError (userError "上一次OCR超时请求尚未退出，本次检测NG，请检查OCR连接")
      task <- async (inspectEngravingWith action expected)
      writeIORef slot (Just (PendingComparison revision production expected requestId started (max 1 deadline) task))
      hPutStrLn stderr ("[EngravingCompare] inspection=" ++ show requestId ++
        " queued production=" ++ show production ++ " timeout_ms=" ++ show deadline)
      pure True

pollComparison :: ComparisonRuntime -> IO (Maybe CompletedInspection)
pollComparison runtime = do
  now <- getMonotonicTimeNSec
  _ <- warnWaitingForTriggerResetAt runtime now
  production <- pollSlot (comparisonPending runtime)
  case production of
    Just _ -> pure production
    Nothing -> pollSlot (comparisonEvaluation runtime)
  where
   pollSlot slot = do
    pending <- readIORef slot
    now <- getMonotonicTimeNSec
    case pending of
      Nothing -> pure Nothing
      Just current -> do
        outcome <- poll (pendingTask current)
        let expired = now - pendingStarted current >= fromIntegral (pendingTimeoutMs current) * 1000000
        case outcome of
          Nothing | not expired -> pure Nothing
          _ -> do
            result <- case outcome of
              Just (Right value) -> pure value
              Just (Left failure) -> pure (compareEngraving (pendingExpected current) (Left (E.displayException failure)))
              Nothing -> do
                modifyIORef' (comparisonDraining runtime) (pendingTask current :)
                pure (compareEngraving (pendingExpected current) (Left
                  ("检测超时（" ++ show (pendingTimeoutMs current) ++ "ms），本次检测NG")))
            writeIORef slot Nothing
            currentRevision <- readIORef (comparisonRevision runtime)
            hPutStrLn stderr ("[EngravingCompare] inspection=" ++ show (pendingId current) ++
              " production=" ++ show (pendingProduction current) ++ " elapsed_ms=" ++
              show ((now - pendingStarted current) `div` 1000000) ++ " " ++ formatComparison result)
            -- An evaluation must not overwrite a production result in the
            -- dedicated status window when both complete in adjacent frames.
            lastId <- readIORef (comparisonLastResultId runtime)
            if pendingId current < lastId then pure () else do
              writeIORef (comparisonLastResult runtime) (Just result)
              writeIORef (comparisonLastResultId runtime) (pendingId current)
            pure (Just (if pendingRevision current /= currentRevision
              then InspectionDiscarded (pendingProduction current) result
              else InspectionCompleted (pendingProduction current) result))
