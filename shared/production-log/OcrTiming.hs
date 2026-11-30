-- Request timing belongs in the client's stderr, captured by the launcher's
-- runtime log. The plain-text OCR service protocol remains unchanged.
module OcrTiming (timeOcrRequest, timeOcrRequestWithAngleCls, timeGpuChineseOcrRequest) where

import Control.Exception
import qualified Data.ByteString.Char8 as BS
import GHC.Clock (getMonotonicTimeNSec)
import System.Environment (lookupEnv)
import System.IO (hFlush, stderr)
import Text.Printf (printf)

-- Measure wall time, including PNG encoding, queue/network waits and inference.
-- Preserve the response and every exception, including worker cancellation.
timeOcrRequest :: IO String -> IO String
timeOcrRequest = timedRequest ""

-- The four legacy English clients label timings so an operator can compare
-- runs without confusing which JSON setting was active. Chinese is unchanged.
timeOcrRequestWithAngleCls :: IO String -> IO String
timeOcrRequestWithAngleCls action = do
  setting <- lookupEnv "PADDLEOCR_USE_ANGLE_CLS"
  let enabled = case setting of
        Just "1" -> "true"
        Just "true" -> "true"
        Nothing -> "false"
        Just "0" -> "false"
        Just "false" -> "false"
        _ -> "invalid"
  timedRequest (" use_angle_cls=" ++ enabled) action

timedRequest :: String -> IO String -> IO String
timedRequest = timedRequestOn Nothing

-- A secondary Chinese check explicitly requests GPU even if the app's primary
-- barcode OCR uses CPU. Report that actual request policy in the launcher log.
timeGpuChineseOcrRequest :: IO String -> IO String
timeGpuChineseOcrRequest = timedRequestOn (Just "gpu") " profile=chinese use_angle_cls=false"

timedRequestOn :: Maybe String -> String -> IO String -> IO String
timedRequestOn dispatchOverride options action = mask $ \restore -> do
  configuredDispatch <- lookupEnv "PADDLEOCR_DISPATCH"
  let dispatch = maybe (maybe "cpu" id configuredDispatch) id dispatchOverride
  start <- getMonotonicTimeNSec
  outcome <- try (restore action) :: IO (Either SomeException String)
  finish <- getMonotonicTimeNSec
  let elapsedMs = fromIntegral (finish - start) / 1e6 :: Double
      status = case outcome of
        Right "" -> "EMPTY"
        Right _ -> "OK"
        Left failure -> case fromException failure :: Maybe SomeAsyncException of
          Just _ -> "CANCELLED"
          Nothing -> "ERROR"
      message = printf "[PaddleOCR] status=%s request_ms=%.3f%s\n" status elapsedMs (options ++ " dispatch=" ++ dispatch)
  -- Write the whole ASCII line together. A logging IO error must not turn a
  -- successful recognition into NG or hide the original request exception.
  _ <- try (BS.hPut stderr (BS.pack message) >> hFlush stderr) :: IO (Either IOException ())
  either throwIO pure outcome
