{-# LANGUAGE OverloadedStrings #-}
module Main where

import EngravingCompare
import TextRecog
import qualified OpenCV as CV
import OpenCV.Internal.Core.Types.Mat (unsafeCoerceMat)
import qualified Data.ByteString as BS
import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (poll)
import Control.Monad (unless)
import Data.IORef
import Data.List (isInfixOf)
import System.Environment (getArgs)
import System.Timeout (timeout)

check label ok = unless ok (fail label)
within action = timeout 5000000 action >>= maybe (fail "probe timed out") pure
waitResult runtime = within loop where
  loop = pollComparison runtime >>= maybe (threadDelay 1000 >> loop) pure

-- Exercise the GUI scheduler around the real safe C++ ZeroMQ call. A short
-- application deadline must finish before the native socket timeout/reply.
main = do
  [path] <- getArgs
  image <- unsafeCoerceMat . CV.imdecode CV.ImreadColor <$> BS.readFile path
  ocr <- prepareOcr
  runtime <- newComparisonRuntime
  syncComparisonSettings runtime 0
  _ <- queueComparisonWithTimeout 200 runtime True (predictOcr image ocr)
  result <- waitResult runtime
  check "delayed native request becomes one NG" $ case result of
    InspectionCompleted True value -> not (comparisonPassed value) && "检测超时" `isInfixOf` comparisonDetail value
    _ -> False
  draining <- readIORef (comparisonDraining runtime)
  check "native request still owned after deadline" (length draining == 1)
  within $ let loop = do
                 states <- mapM poll draining
                 unless (all (maybe False (const True)) states) (threadDelay 1000 >> loop)
           in loop
  check "late success is discarded" . (==Nothing) =<< pollComparison runtime
  _ <- queueComparisonWithTimeout 2000 runtime True (predictOcr image ocr)
  next <- waitResult runtime
  check "fresh request recovers on same runtime" $ case next of
    InspectionCompleted True value -> comparisonPassed value
    _ -> False
  putStrLn "PASS: safe native ZeroMQ timeout, late-success isolation and next-request recovery"
