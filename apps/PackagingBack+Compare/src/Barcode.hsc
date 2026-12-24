
{-# LANGUAGE TemplateHaskell #-}
{-# LANGUAGE QuasiQuotes #-}
{-# LANGUAGE ForeignFunctionInterface #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE DataKinds #-}
{-# language BlockArguments #-}

module Barcode where

import qualified ProductionDebug as PD
import Language.Haskell.TH.Syntax (addDependentFile)

import Data.Word
import Data.Char
import Foreign.C.Types
import Foreign.C.String
import qualified Language.C.Inline as C
import qualified Language.C.Inline.Unsafe as CU
import qualified Language.C.Inline.Cpp as C
import qualified Data.ByteString as B

import OpenCV
import OpenCV.Core.Types
import OpenCV.Internal
import OpenCV.Internal.C.Inline ( openCvCtx )
import OpenCV.Internal.C.Types
import OpenCV.Internal.Core.ArrayOps
import OpenCV.Internal.Core.Types ( withArrayPtr, Scalar )
import OpenCV.Internal.Core.Types.Mat
import OpenCV.Internal.Exception ( cvExcept, cvExceptU, unsafeWrapException, handleCvException )
import OpenCV.TypeLevel

import Control.Monad
import Control.Concurrent
import Control.Concurrent.STM
import Language.Scheme.Types
import qualified Data.Text as T
import Text.RawString.QQ

C.context openCvCtx

C.include "<cstdlib>"

C.include "modbus.h"
C.include "iostream"

$(addDependentFile "../../dependencies/modbuspp/modbus.h" >> pure [])



C.verbatim [r|
   static int modbusSetting(const char* name, int fallback, int maximum) {
     const char* value = std::getenv(name);
     if (!value || !*value) return fallback;
     char* end = nullptr;
     long parsed = std::strtol(value, &end, 10);
     return (*end == '\0' && parsed > 0 && parsed <= maximum) ? parsed : fallback;
   }
   static modbus* mb = nullptr;
|]


modbusInit :: IO ()
modbusInit = if PD.debugMode then putStrLn "[调试] Modbus模拟模式：不连接控制器，使用触发modbus按钮" else do
 [C.block| void {
   if (!mb) mb = new modbus(std::getenv("PACKAGING_BACK_COMPARE_MODBUS_HOST") ?
     std::getenv("PACKAGING_BACK_COMPARE_MODBUS_HOST") : "192.168.0.68",
     modbusSetting("PACKAGING_BACK_COMPARE_MODBUS_PORT", 4998, 65535));
   // set slave id
   mb->modbus_set_slave_id(modbusSetting("PACKAGING_BACK_COMPARE_MODBUS_SLAVE", 3, 247));
   // connect with the server
   mb->modbus_connect();
 }|]


modbusOk :: IO ()
modbusOk = if PD.debugMode then do
  putStrLn "[调试] 模拟PLC输出 OK（未写入控制器）"
  PD.finishDebugTrigger
 else do
 [C.block| void {
   const int result = mb->modbus_write_register(14, 99);
   if (result == 0 && !mb->err)
     std::cerr << "[Modbus] OK output acknowledged: holding register 14 = 99\n";
   else
     std::cerr << "[Modbus] ERROR writing OK output: holding register 14 = 99; result="
               << result << "; " << mb->error_msg << "\n";
 }|]


modbusNg :: IO ()
modbusNg = if PD.debugMode then do
  putStrLn "[调试] 模拟PLC输出 NG（未写入控制器）"
  PD.finishDebugTrigger
 else do
 [C.block| void {
   const int result = mb->modbus_write_register(12, 88);
   if (result == 0 && !mb->err)
     std::cerr << "[Modbus] NG output acknowledged: holding register 12 = 88\n";
   else
     std::cerr << "[Modbus] ERROR writing NG output: holding register 12 = 88; result="
               << result << "; " << mb->error_msg << "\n";
 }|]


modbusTrigger :: IO String
modbusTrigger = if PD.debugMode then do
  triggered <- PD.consumeDebugTrigger
  pure (if triggered then "ok" else "ng")
 else do
  [C.block| char* {
    uint16_t read_holding_regs[16];
    read_holding_regs[0] = 0;
    // A failed read cannot prove that the PLC cleared its level-trigger.
    // Keep the previous successful level to avoid a duplicate verdict when
    // communications recover while the same product is still presented.
    static bool lastSuccessfulTrigger = false;
    static bool readFailed = false;
    const int status = mb->modbus_read_holding_registers(10, 1, read_holding_regs);
    if (status == 0) {
      if (readFailed) std::cerr << "[Modbus] trigger read recovered\n";
      readFailed = false;
      lastSuccessfulTrigger = read_holding_regs[0] == 77;
    } else {
      if (!readFailed) std::cerr << "[Modbus] ERROR reading trigger; preserving last level; result="
                               << status << "; " << mb->error_msg << "\n";
      readFailed = true;
    }
    static std::string nop;
    nop = lastSuccessfulTrigger ? "ok" : "ng";
    return (char*)nop.c_str();

  }|] >>= peekCAString

-- The production chart needs to distinguish a measured LOW/HIGH from a
-- failed Modbus read. Keep its edge history unchanged on communication errors.
modbusTriggerSample :: IO (Maybe Bool)
modbusTriggerSample = if PD.debugMode then Just <$> PD.consumeDebugTrigger else do
  [C.block| int {
    uint16_t registers[1] = {0};
    static bool lastSuccessfulTrigger = false;
    static bool readFailed = false;
    const int status = mb->modbus_read_holding_registers(10, 1, registers);
    if (status != 0) {
      if (!readFailed) std::cerr << "[Modbus] ERROR reading trigger; waveform retains last measured level; result="
                               << status << "; " << mb->error_msg << "\n";
      readFailed = true;
      return -1;
    }
    if (readFailed) std::cerr << "[Modbus] trigger read recovered\n";
    readFailed = false;
    lastSuccessfulTrigger = registers[0] == 77;
    return lastSuccessfulTrigger ? 1 : 0;
  }|] >>= \sample -> pure $ case sample of
    -1 -> Nothing
    0 -> Just False
    _ -> Just True
