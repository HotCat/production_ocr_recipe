{-# LANGUAGE CPP #-}
-- Compile against each actual Barcode module, without initializing a camera.
module Main where
import qualified Barcode as B
import qualified ProductionDebug as D
import Control.Concurrent
import Control.Monad
import Data.IORef
import System.Environment (getArgs, lookupEnv)
import System.Directory (doesFileExist)
#ifdef SEQUENCE_RECOVERY
import EngravingProduction (newEngravingProductionRuntime, productionTriggerRising)
#endif

check :: String -> Bool -> IO ()
check name condition = unless condition (fail name)
readTrigger :: IO Bool
#ifdef BARCODE_APP
readTrigger = B.modbusTriggered
#else
readTrigger = (== "ok") <$> B.modbusTrigger
#endif
main :: IO ()
main = do
  args <- getArgs
  case args of
    ["--reconnect"] -> recovery
    ["--shared-controller"] -> sharedController
    [] -> basic
    _ -> fail "unknown test mode"

sharedController :: IO ()
sharedController = do
  B.modbusInit
  gate <- lookupEnv "MODBUS_PROBE_START_FILE"
  let await path = doesFileExist path >>= \ready -> unless ready (threadDelay 1000 >> await path)
  maybe (threadDelay 100000) await gate
  replicateM_ 10 $ do
#ifdef COMPARISON_APP
    B.modbusTriggerSample >>= check "shared controller measured HIGH" . (== Just True)
#else
    readTrigger >>= check "shared controller HIGH"
#endif
    threadDelay 5000
  B.modbusOk
  B.modbusNg
  putStrLn "PASS: shared controller trigger/OK/NG"

recovery :: IO ()
#ifdef SEQUENCE_RECOVERY
recovery = do
  runtime <- newEngravingProductionRuntime
  B.modbusInit
  let sample name expected = do
        high <- readTrigger
        check (name ++ " level") (high == expected)
        productionTriggerRising runtime high
  sample "first HIGH" True >>= check "first rising edge"
  sample "EOF retains HIGH" True >>= check "EOF cannot rearm" . not
  threadDelay 1100000
  sample "reconnected HIGH" True >>= check "reconnection cannot duplicate verdict" . not
  sample "PLC exception retains HIGH" True >>= check "PLC exception cannot rearm" . not
  sample "successful LOW" False >>= check "LOW is not a production edge" . not
  sample "next HIGH" True >>= check "successful LOW rearms next cycle"
  putStrLn "PASS: EOF/reconnect/exception retain trigger latch; measured LOW rearms exactly once"
#else
recovery = fail "recovery probe requires SEQUENCE_RECOVERY"
#endif

basic :: IO ()
basic = do
  B.modbusInit
  if not D.debugMode then do
    D.requestDebugTrigger >>= check "production must reject simulated requests" . not
#ifdef COMPARISON_APP
    -- The GUI uses the measured waveform reader, not the legacy string reader.
    B.modbusTriggerSample >>= check "measured trigger HIGH" . (== Just True)
    B.modbusTriggerSample >>= check "failed sample remains unknown" . (== Nothing)
    B.modbusTriggerSample >>= check "measured trigger LOW" . (== Just False)
    B.modbusTriggerSample >>= check "failed low sample remains unknown" . (== Nothing)
#endif
    readTrigger >>= check "real trigger register 77"
    readTrigger >>= check "failed trigger read preserves high level"
    B.modbusOk
    B.modbusNg
    readTrigger >>= check "real trigger rearmed" . not
    readTrigger >>= check "failed trigger read preserves low level" . not
  else do
    readTrigger >>= check "idle is low" . not
    -- Simultaneous clicks must still latch exactly one request.
    responses <- replicateM 20 newEmptyMVar
    forM_ responses $ \response -> forkIO (D.requestDebugTrigger >>= putMVar response)
    results <- mapM takeMVar responses
    check "concurrent clicks admit one" (length (filter id results) == 1)
    readTrigger >>= check "queued pulse consumed"
    replicateM_ 4 (readTrigger >>= check "pulse is not held high" . not)
    D.requestDebugTrigger >>= check "running rejects another click" . not
    count <- newIORef (0 :: Int)
    replicateM_ 3 $ D.withDebugVerdict (modifyIORef' count (+1) >> B.modbusOk)
    readIORef count >>= check "scheduler verdict executes once" . (== 1)
    D.requestDebugTrigger >>= check "must sample low before rearming" . not
    readTrigger >>= check "rearm sample is low" . not
    D.withDebugVerdict (fail "completed state must not run again")
    D.requestDebugTrigger >>= check "next click accepted"
    readTrigger >>= check "second pulse consumed"
    B.modbusNg
    readTrigger >>= check "NG also rearms" . not
    D.debugCycleBusy >>= check "idle after NG" . not
  putStrLn "PASS: trigger, verdict and rearm"
