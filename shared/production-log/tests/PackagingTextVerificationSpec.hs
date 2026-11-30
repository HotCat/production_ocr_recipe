module Main where

import PackagingTextVerification
import Control.Concurrent (threadDelay)
import Data.IORef (writeIORef)

assert :: String -> Bool -> IO ()
assert name condition = if condition then pure () else error ("FAIL: " ++ name)

main :: IO ()
main = do
  assert "substring with surrounding text" $
    packagingTextPassed (comparePackagingText "客服电话：96008" (Right "外包装 客服电话: 96008 请核验"))
  assert "case and punctuation remain significant" $
    not (packagingTextPassed (comparePackagingText "FEITIAN" (Right "feitian")))
  assert "empty preset fails closed" $
    not (packagingTextPassed (comparePackagingText "  " (Right "包装文字")))
  assert "OCR error is an NG reason" $
    packagingTextReason (comparePackagingText "ABC" (Left "service offline")) == "PaddleOCR: service offline"
  runtime <- newPackagingTextRuntime
  writeIORef (packageEnabled runtime) True
  syncPackagingTextSettings runtime True "ABC"
  _ <- queuePackagingText runtime False "ABC" (pure "ABC")
  _ <- waitPackagingText runtime
  (_, manualOutcome) <- awaitPackagingText runtime
  assert "manual result cannot authorize production" $ case manualOutcome of
    Left _ -> True
    Right _ -> False
  _ <- queuePackagingText runtime True "ABC" (pure "prefix ABC suffix")
  _ <- waitPackagingText runtime
  (_, productionOutcome) <- awaitPackagingText runtime
  assert "fresh production result can authorize verdict" $ case productionOutcome of
    Right result -> packagingTextPassed result
    Left _ -> False
  (_, repeatedProductionOutcome) <- awaitPackagingText runtime
  assert "same production result remains available for multi-stage verdict" $ case repeatedProductionOutcome of
    Right result -> packagingTextPassed result
    Left _ -> False
  _ <- queuePackagingText runtime True "ABC" (threadDelay 100000 >> pure "ABC")
  queuedWhileBusy <- queuePackagingText runtime True "ABC" (pure "ABC")
  (_, busyOutcome) <- awaitPackagingText runtime
  assert "new product cannot reuse a busy previous result" $
    not queuedWhileBusy && case busyOutcome of Left _ -> True; Right _ -> False
  _ <- waitPackagingText runtime
  _ <- queuePackagingText runtime True "ABC" (threadDelay 100000 >> pure "ABC")
  writeIORef (packageRoiX runtime) 12
  syncPackagingTextSettings runtime True "ABC"
  changedSettings <- waitPackagingText runtime
  assert "ROI edits invalidate an in-flight production result" $ case changedSettings of
    Just (PackagingTextDiscarded True _) -> True
    _ -> False
  (_, changedOutcome) <- awaitPackagingText runtime
  assert "discarded ROI result fails closed" $ case changedOutcome of
    Left _ -> True
    Right _ -> False
  pure ()
