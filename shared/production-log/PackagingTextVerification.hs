{-# LANGUAGE OverloadedStrings #-}

-- | Pure decision logic shared by the four production apps that need to
-- validate the printed packaging text independently of their main OCR path.
module PackagingTextVerification
  ( PackagingTextResult(..)
  , PackagingTextRuntime
  , PackagingTextCompletion(..)
  , newPackagingTextRuntime
  , globalPackagingTextRuntime
  , syncPackagingTextSettings
  , queuePackagingText
  , packagingTriggerRising
  , pollPackagingText
  , waitPackagingText
  , packageEnabled
  , packagePreset
  , packageRoiX
  , packageRoiY
  , packageRoiWidth
  , packageRoiHeight
  , packageRatio
  , packageScale
  , packageOffsetX
  , packageOffsetY
  , renderPackagingControls
  , persistPackagingTextSettings
  , packagingEnabledAndPreset
  , packagingTextBusy
  , packagingSettingsRevision
  , takePackagingTextResult
  , awaitPackagingText
  , normalizePackagingText
  , comparePackagingText
  ) where

import Control.Concurrent.Async (Async, async, poll, wait)
import qualified Control.Exception as E
import Control.Monad (when)
import Data.Char (isSpace)
import Data.IORef
import Data.List (isInfixOf)
import Text.Read (readMaybe)
import qualified Data.Text as T
import System.IO.Unsafe (unsafePerformIO)
import System.Directory (createDirectoryIfMissing, renameFile)
import System.Environment (lookupEnv)
import System.FilePath (takeDirectory)
import System.IO.Error (catchIOError)
import System.IO (writeFile)
import DearImGui

data PackagingTextResult = PackagingTextResult
  { packagingExpectedText :: String
  , packagingRecognizedText :: String
  , packagingTextPassed :: Bool
  , packagingTextReason :: String
  } deriving (Eq, Show, Read)

data PackagingTextRuntime = PackagingTextRuntime
  { packageEnabled :: IORef Bool
  , packagePreset :: IORef T.Text
  , packageRoiX :: IORef Float
  , packageRoiY :: IORef Float
  , packageRoiWidth :: IORef Float
  , packageRoiHeight :: IORef Float
  , packageRatio :: IORef Float
  , packageScale :: IORef Float
  , packageOffsetX :: IORef Float
  , packageOffsetY :: IORef Float
  , settings :: IORef (Maybe String)
  , packageTriggerHeld :: IORef Bool
  , revision :: IORef Integer
  , pending :: IORef (Maybe (Integer, Bool, Async PackagingTextResult))
  -- Keep whether a result came from a production trigger. Manual "评估" and
  -- "检测一次" results are useful to the operator but must never authorize a
  -- production OK.
  , latest :: IORef (Maybe (Bool, PackagingTextResult))
  -- A production trigger that arrives while OCR is occupied is a hard failure
  -- for that product; it must not inherit the previous request's result.
  , productionFailure :: IORef (Maybe String)
  }

-- Each production executable has one process-wide inspector instance. This
-- avoids changing the application's FRP signal tuples solely to share UI state.
{-# NOINLINE globalPackagingTextRuntime #-}
globalPackagingTextRuntime :: PackagingTextRuntime
globalPackagingTextRuntime = unsafePerformIO newPackagingTextRuntime

data PackagingTextCompletion
  = PackagingTextCompleted Bool PackagingTextResult
  | PackagingTextDiscarded Bool PackagingTextResult
  deriving (Eq, Show)

newPackagingTextRuntime :: IO PackagingTextRuntime
newPackagingTextRuntime = do
  let initial = (False, "客服电话：96008", (0,0,0,0), 1, 1, (0,0))
  config <- lookupEnv "OCR_PACKAGING_TEXT_CONFIG"
  saved <- case config of
    Nothing -> pure initial
    Just path -> do
      contents <- catchIOError (readFile path) (\_ -> pure "")
      pure (maybe initial id (readMaybe contents))
  let (enabled, expected, (x,y,w,h), ratio, scale, (ox,oy)) = saved
  PackagingTextRuntime <$> newIORef enabled <*> newIORef (T.pack expected)
    <*> newIORef x <*> newIORef y <*> newIORef w <*> newIORef h
    <*> newIORef ratio <*> newIORef scale <*> newIORef ox <*> newIORef oy
    <*> newIORef Nothing <*> newIORef False <*> newIORef 0 <*> newIORef Nothing <*> newIORef Nothing <*> newIORef Nothing

persistPackagingTextSettings :: PackagingTextRuntime -> IO ()
persistPackagingTextSettings runtime = do
  destination <- lookupEnv "OCR_PACKAGING_TEXT_CONFIG"
  case destination of
    Nothing -> pure ()
    Just path -> do
      enabled <- readIORef (packageEnabled runtime)
      expected <- T.unpack <$> readIORef (packagePreset runtime)
      x <- readIORef (packageRoiX runtime); y <- readIORef (packageRoiY runtime)
      w <- readIORef (packageRoiWidth runtime); h <- readIORef (packageRoiHeight runtime)
      ratio <- readIORef (packageRatio runtime); scale <- readIORef (packageScale runtime)
      ox <- readIORef (packageOffsetX runtime); oy <- readIORef (packageOffsetY runtime)
      let temporary = path ++ ".tmp"
      createDirectoryIfMissing True (takeDirectory path)
      writeFile temporary (show (enabled, expected, (x,y,w,h), ratio, scale, (ox,oy)))
      renameFile temporary path

packagingTriggerRising :: PackagingTextRuntime -> Bool -> IO Bool
packagingTriggerRising runtime triggered = atomicModifyIORef' (packageTriggerHeld runtime) $ \previous ->
  (triggered, triggered && not previous)

-- Common Chinese UI for the four apps. The ROI is entered in source-image
-- pixels; x/y plus offset select the crop, while ratio is its preview scale.
renderPackagingControls :: PackagingTextRuntime -> IO (Bool, Bool)
renderPackagingControls runtime = do
  open <- collapsingHeader "包装盒文字比对"
  if not open then pure (False, False) else do
    enabledChanged <- checkbox "启用包装盒文字比对" (packageEnabled runtime)
    text "默认关闭。开启后，包装盒文字必须包含预设文字才允许生产通过。"
    xChanged <- dragFloat "ROI x" (packageRoiX runtime) 1 0 10000
    sameLine
    yChanged <- dragFloat "ROI y" (packageRoiY runtime) 1 0 10000
    widthChanged <- dragFloat "ROI width" (packageRoiWidth runtime) 1 0 10000
    sameLine
    heightChanged <- dragFloat "ROI height" (packageRoiHeight runtime) 1 0 10000
    ratioChanged <- dragFloat "ratio" (packageRatio runtime) 0.1 0.1 4.0
    sameLine
    scaleChanged <- dragFloat "scale" (packageScale runtime) 0.1 0.1 10.0
    offsetXChanged <- dragFloat "offset x" (packageOffsetX runtime) 1 (-500) 500
    sameLine
    offsetYChanged <- dragFloat "offset y" (packageOffsetY runtime) 1 (-500) 500
    presetChanged <- inputText "预设文字" (packagePreset runtime) 4096
    text "识别结果可含额外文字；忽略空白，中英文冒号视作相同。"
    evaluate <- button "评估"
    once <- button "检测一次"
    when (or [enabledChanged,xChanged,yChanged,widthChanged,heightChanged,ratioChanged,
              scaleChanged,offsetXChanged,offsetYChanged,presetChanged]) $
      persistPackagingTextSettings runtime
    pure (evaluate, once)

-- Changing the checkbox or preset invalidates in-flight results, so a label
-- inspected under old settings cannot authorize a later production verdict.
syncPackagingTextSettings :: PackagingTextRuntime -> Bool -> String -> IO ()
syncPackagingTextSettings runtime enabled expected = do
  roiX <- readIORef (packageRoiX runtime)
  roiY <- readIORef (packageRoiY runtime)
  roiWidth <- readIORef (packageRoiWidth runtime)
  roiHeight <- readIORef (packageRoiHeight runtime)
  ratio <- readIORef (packageRatio runtime)
  scale <- readIORef (packageScale runtime)
  offsetX <- readIORef (packageOffsetX runtime)
  offsetY <- readIORef (packageOffsetY runtime)
  previous <- readIORef (settings runtime)
  -- Tie each completion to every value that affects the crop or match. A
  -- result from the previous ROI must not survive a geometry edit.
  let current = show (enabled, expected, roiX, roiY, roiWidth, roiHeight,
                      ratio, scale, offsetX, offsetY)
  when (previous /= Just current) $ do
    writeIORef (settings runtime) (Just current)
    modifyIORef' (revision runtime) (+ 1)
    writeIORef (latest runtime) Nothing

packagingEnabledAndPreset :: PackagingTextRuntime -> IO (Bool, String)
packagingEnabledAndPreset runtime = do
  enabled <- readIORef (packageEnabled runtime)
  expected <- T.unpack <$> readIORef (packagePreset runtime)
  pure (enabled, expected)

packagingTextBusy :: PackagingTextRuntime -> IO Bool
packagingTextBusy runtime = maybe False (const True) <$> readIORef (pending runtime)

packagingSettingsRevision :: PackagingTextRuntime -> IO Integer
packagingSettingsRevision = readIORef . revision

takePackagingTextResult :: PackagingTextRuntime -> IO (Maybe PackagingTextResult)
takePackagingTextResult runtime = atomicModifyIORef' (latest runtime) $ \value ->
  (Nothing, snd <$> value)

awaitPackagingText :: PackagingTextRuntime -> IO (Bool, Either String PackagingTextResult)
awaitPackagingText runtime = do
  (enabled, expected) <- packagingEnabledAndPreset runtime
  if not enabled then pure (False, Right (comparePackagingText expected (Right ""))) else do
    busyFailure <- readIORef (productionFailure runtime)
    case busyFailure of
      Just failure -> pure (True, Left failure)
      Nothing -> do
        task <- readIORef (pending runtime)
        case task of
          Just (_, False, _) -> pure (True, Left "包装盒文字比对仍在执行，当前生产请求未完成")
          Just (_, True, _) -> do
            completion <- waitPackagingText runtime
            case completion of
              Just (PackagingTextCompleted True result) -> pure (True, Right result)
              Just (PackagingTextDiscarded True _) -> pure (True, Left "包装盒文字比对设置在检测过程中改变")
              _ -> pure (True, Left "包装盒文字比对未完成")
          Nothing -> do
            existing <- readIORef (latest runtime)
            pure $ case existing of
              Just (True, result) -> (True, Right result)
              Just (False, _) -> (True, Left "包装盒文字比对结果来自手动检测，不能用于生产判定")
              Nothing -> (True, Left "包装盒文字比对未完成")

queuePackagingText :: PackagingTextRuntime -> Bool -> String -> IO String -> IO Bool
queuePackagingText runtime production expected recognize = do
  when production $ do
    writeIORef (latest runtime) Nothing
    writeIORef (productionFailure runtime) Nothing
  current <- readIORef (pending runtime)
  case current of
    Just _ -> do
      when production $ writeIORef (productionFailure runtime) (Just "包装盒文字比对忙碌，未能为当前产品启动新检测")
      pure False
    Nothing -> do
      currentRevision <- readIORef (revision runtime)
      task <- async $ do
        outcome <- E.catch (Right <$> recognize) $ \failure ->
          case E.fromException failure :: Maybe E.AsyncException of
            Just _ -> E.throwIO (failure :: E.SomeException)
            Nothing -> pure (Left (E.displayException failure))
        pure (comparePackagingText expected outcome)
      writeIORef (pending runtime) (Just (currentRevision, production, task))
      pure True

finishPackagingText :: PackagingTextRuntime -> Integer -> Bool -> PackagingTextResult -> IO PackagingTextCompletion
finishPackagingText runtime taskRevision production result = do
  writeIORef (pending runtime) Nothing
  currentRevision <- readIORef (revision runtime)
  if taskRevision /= currentRevision
    then pure (PackagingTextDiscarded production result)
    else writeIORef (latest runtime) (Just (production, result)) >> pure (PackagingTextCompleted production result)

pollPackagingText :: PackagingTextRuntime -> IO (Maybe PackagingTextCompletion)
pollPackagingText runtime = do
  task <- readIORef (pending runtime)
  case task of
    Nothing -> pure Nothing
    Just (taskRevision, production, job) -> do
      outcome <- poll job
      case outcome of
        Nothing -> pure Nothing
        Just (Right result) -> Just <$> finishPackagingText runtime taskRevision production result
        Just (Left failure) -> do
          current <- readIORef (settings runtime)
          expected <- T.unpack <$> readIORef (packagePreset runtime)
          Just <$> finishPackagingText runtime taskRevision production
            (comparePackagingText expected (Left (E.displayException failure)))

waitPackagingText :: PackagingTextRuntime -> IO (Maybe PackagingTextCompletion)
waitPackagingText runtime = do
  task <- readIORef (pending runtime)
  case task of
    Nothing -> pure Nothing
    Just (taskRevision, production, job) -> do
      outcome <- wait job
      case outcome of
        result -> Just <$> finishPackagingText runtime taskRevision production result

-- Match the engraving comparator's established rule: ignore whitespace,
-- treat full-width and ASCII colons alike, and allow surrounding OCR text.
normalizePackagingText :: String -> String
normalizePackagingText = map colon . filter (not . isSpace)
  where
    colon '：' = ':'
    colon character = character

comparePackagingText :: String -> Either String String -> PackagingTextResult
comparePackagingText expected recognized
  | null (normalizePackagingText expected) = result "" False "未设置预设文字"
  | otherwise = case recognized of
      Left failure -> result "" False ("PaddleOCR: " ++ failure)
      Right raw
        | null (normalizePackagingText raw) -> result raw False "未识别到包装盒文字"
        | normalizePackagingText expected `isInfixOf` normalizePackagingText raw ->
            result raw True "识别文字包含预设文字"
        | otherwise -> result raw False "识别文字未包含预设文字"
  where
    result raw passed reason = PackagingTextResult expected raw passed reason
