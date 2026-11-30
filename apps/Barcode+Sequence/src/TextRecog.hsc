{-# LANGUAGE TemplateHaskell #-}
{-# LANGUAGE QuasiQuotes #-}
{-# LANGUAGE ForeignFunctionInterface #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE DataKinds #-}
{-# LANGUAGE BlockArguments #-}
{-# LANGUAGE TypeFamilies #-}

module TextRecog (PPOCR(..), prepareOcr, predictOcr, predictChineseOcr, textRecog2, deskew, procSerialNum) where

import Foreign.C.Types
import Foreign.C.String
import Foreign.Ptr (nullPtr)
import Foreign.Marshal.Alloc (free)
import Data.Word
import Data.Char
import Data.List (isPrefixOf)
import Data.Maybe (fromMaybe)
import qualified Data.ByteString as BS
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import qualified Language.C.Inline as C
import qualified Language.C.Inline.Cpp as C
import Text.RawString.QQ
import OpenCV
import OpenCV.Internal
import OpenCV.Internal.C.Inline (openCvCtx)
import OpenCV.Internal.C.Types
import OpenCV.Internal.Core.Types.Mat
import OpenCV.Internal.Exception (cvExcept, unsafeWrapException, handleCvException)
import OpenCV.TypeLevel
import System.Environment (lookupEnv)
import System.IO (hPutStrLn, stderr)
import Control.Monad
import OcrTiming (timeOcrRequestWithAngleCls, timeGpuChineseOcrRequest)
import Control.Monad.Trans.Except (Except)
import Control.Concurrent.STM
import qualified Control.Exception as E

C.context openCvCtx
C.include "opencv2/opencv.hpp"
C.include "zmq.hpp"
C.include "<cstring>"
C.include "<cstdlib>"
C.include "<vector>"
C.include "<stdexcept>"
C.using "namespace cv"

C.verbatim [r|
// Contexts can be shared by threads; each request owns its own REQ socket.
static char* requestPaddleOcr(const cv::Mat& image, const char* endpoint, const char* profile, bool forceGpu) {
  std::string response;
  try {
    std::vector<unsigned char> png;
    if (image.empty() || !cv::imencode(".png", image, png)) {
      throw std::runtime_error("could not encode the OCR image as PNG");
    }

    static zmq::context_t context(1);
    zmq::socket_t socket(context, zmq::socket_type::req);
    socket.set(zmq::sockopt::linger, 0);
    socket.set(zmq::sockopt::immediate, 1);
    socket.set(zmq::sockopt::sndtimeo, 5000);
    // The reply deadline includes time waiting behind other clients' inference.
    int replyTimeoutMs = 120000;
    if (const char* setting = std::getenv("PADDLEOCR_TIMEOUT_MS")) {
      char* end = nullptr;
      long parsed = std::strtol(setting, &end, 10);
      if (*setting && *end == '\0' && parsed > 0 && parsed <= 3600000)
        replyTimeoutMs = static_cast<int>(parsed);
    }
    socket.set(zmq::sockopt::rcvtimeo, replyTimeoutMs);
    socket.connect(endpoint);

    bool useAngleCls = false;
    if (const char* setting = std::getenv("PADDLEOCR_USE_ANGLE_CLS")) {
      if (std::strcmp(setting, "1") == 0 || std::strcmp(setting, "true") == 0)
        useAngleCls = true;
      else if (std::strcmp(setting, "0") != 0 && std::strcmp(setting, "false") != 0)
        throw std::runtime_error("PADDLEOCR_USE_ANGLE_CLS must be 0, 1, false or true");
    }
    if (std::strcmp(profile, "legacy_en") != 0 && std::strcmp(profile, "chinese") != 0)
      throw std::runtime_error("Unsupported OCR profile");
    if (std::strcmp(profile, "chinese") == 0) useAngleCls = false;
    std::string header = std::string("{\"op\":\"recognize\",\"encoding\":\"png\",\"profile\":\"") + profile +
      "\",\"use_angle_cls\":" + (useAngleCls ? "true}" : "false}");
    const char* dispatch = forceGpu ? "gpu" : std::getenv("PADDLEOCR_DISPATCH");
    if (!dispatch) dispatch = "cpu";
    if (std::strcmp(dispatch, "cpu") != 0 && std::strcmp(dispatch, "gpu") != 0 &&
        std::strcmp(dispatch, "auto") != 0)
      throw std::runtime_error("PADDLEOCR_DISPATCH must be cpu, gpu or auto");
    header.pop_back();
    header += std::string(",\"dispatch\":\"") + dispatch + "\"}";
    if (!socket.send(zmq::buffer(header), zmq::send_flags::sndmore) ||
        !socket.send(zmq::buffer(png), zmq::send_flags::none)) {
      throw std::runtime_error("timed out sending to the PaddleOCR service");
    }
    zmq::message_t reply;
    if (!socket.recv(reply, zmq::recv_flags::none)) {
      throw std::runtime_error("timed out waiting for the PaddleOCR service");
    }
    response.assign(static_cast<const char*>(reply.data()), reply.size());
  } catch (const std::exception& error) {
    response = std::string("ERROR: ") + error.what();
  }

  char* result = static_cast<char*>(std::malloc(response.size() + 1));
  if (result) std::memcpy(result, response.c_str(), response.size() + 1);
  return result;
}
|]

data PPOCR = PPOCR { ppoEndpoint :: String }


prepareOcr :: IO PPOCR
prepareOcr = PPOCR . fromMaybe "tcp://127.0.0.1:5555" <$> lookupEnv "PADDLEOCR_ENDPOINT"


-- Use the shared service through the endpoint prepared at startup.
predictOcr :: (Mat ('S ['D, 'D]) ('S 3) ('S Word8)) -> PPOCR -> IO String
predictOcr img ocr = predictOcrUsing "legacy_en" False img ocr

-- Packaging text uses the same PP-OCRv6 medium Chinese profile as the
-- engraving comparator and explicitly requests the serial GPU worker.
predictChineseOcr :: (Mat ('S ['D, 'D]) ('S 3) ('S Word8)) -> PPOCR -> IO String
predictChineseOcr = predictOcrUsing "chinese" True

predictOcrUsing :: String -> Bool -> (Mat ('S ['D, 'D]) ('S 3) ('S Word8)) -> PPOCR -> IO String
predictOcrUsing profile forceGpu img ocr = (if forceGpu then timeGpuChineseOcrRequest else timeOcrRequestWithAngleCls) $ do
  let endpoint = ppoEndpoint ocr
      forceGpuInt = if forceGpu then 1 else 0
  -- A safe FFI call lets other Haskell threads run while ZeroMQ waits.
  let request = withPtr img $ \imgPtr -> withCString endpoint $ \endpointPtr -> withCString profile $ \profilePtr ->
        [C.block| char* {
          return requestPaddleOcr(*$(Mat * imgPtr), $(char* endpointPtr), $(char* profilePtr), $(int forceGpuInt));
        }|]
  E.bracket request free $ \result -> do
    when (result == nullPtr) $
      ioError (userError "PaddleOCR service returned no response buffer")
    bytes <- BS.packCString result
    text <- either E.throwIO pure (TE.decodeUtf8' bytes)
    let response = T.unpack text
    if "ERROR:" `isPrefixOf` response
      then ioError (userError response)
      else pure response

C.verbatim [r|
static cv::Mat sequenceDeskew(const cv::Mat& image) {
  cv::Mat gray;
  cv::cvtColor(image, gray, cv::COLOR_BGR2GRAY);
  cv::Moments moments = cv::moments(gray);
  if (std::abs(moments.mu02) < 1e-2) return image.clone();
  float skew = moments.mu11 / moments.mu02;
  cv::Mat transform = (cv::Mat_<float>(2, 3) << 1, skew, -10 * skew, 0, 1, 0);
  cv::Mat output;
  cv::warpAffine(image, output, transform, image.size(),
                 cv::WARP_INVERSE_MAP | cv::INTER_LINEAR);
  return output;
}
|]

deskew :: (Mat ('S ['D, 'D]) ('S 3) ('S Word8)) -> Except CvException (Mat ('S ['D, 'D]) ('S 3) ('S Word8))
deskew img = unsafeWrapException $ do
  matOut <- newEmptyMat
  handleCvException (pure $ unsafeCoerceMat matOut) $
    withPtr img $ \imgPtr ->
    withPtr matOut $ \matOutPtr ->
      [cvExcept| {
         *$(Mat *matOutPtr) = sequenceDeskew(*$(Mat * imgPtr));
      }|]

  

-- Compatibility entry point for the existing Sequence image pipeline.
textRecog2 :: Mat ('S ['D, 'D]) ('S 3) ('S Word8) -> IO String
textRecog2 image = prepareOcr >>= predictOcr image

-- Each worker uses its own REQ socket for every request. Service failures are
-- reported, never converted into a serial number, and do not kill the worker.
procSerialNum :: TChan (Mat ('S ['D, 'D]) ('S 3) ('S Word8)) -> TChan String -> IO ()
procSerialNum submit receive = do
  ocr <- prepareOcr
  forever $ do
    image <- atomically $ readTChan submit
    E.catch (do
      raw <- predictOcr image ocr
      putStrLn ("serial number " ++ raw)
      atomically $ writeTChan receive (filter (\c -> isNumber c || isAlpha c) raw)
      ) reportFailure
  where
    reportFailure :: E.SomeException -> IO ()
    reportFailure failure =
      case E.fromException failure :: Maybe E.AsyncException of
        Just _ -> E.throwIO failure
        Nothing -> hPutStrLn stderr ("PaddleOCR request failed: " ++ E.displayException failure)
