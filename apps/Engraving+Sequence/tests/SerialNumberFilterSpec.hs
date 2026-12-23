{-# LANGUAGE OverloadedStrings #-}
module Main where

import SerialNumberFilter
import RuntimePaths
import Control.Exception (bracket, bracket_)
import Control.Monad (forM_, unless)
import Control.Monad.Trans.Except (runExceptT)
import qualified Data.ByteString as B
import Data.IORef
import qualified Data.Map.Strict as Map
import qualified Data.Text as T
import qualified Language.Scheme.Core as Scheme
import Language.Scheme.Types (LispVal(..), CtrlHub(..))
import qualified Language.Scheme.Variables as Variables
import System.Directory
import System.Environment
import System.IO

assert name passed = unless passed (fail name)

main :: IO ()
main = do
  let settings = defaultSerialNumberFilter
      serial = "HS13268000872605"
  forM_ [serial, "DN号:" ++ serial, serial ++ "watwwwhsbankcomcn",
         "DN号：" ++ serial ++ " www.hsbank.com.cn 2026",
         "H S 1326 8000872605", serial ++ "\n" ++ serial] $ \raw ->
    assert ("extract exact serial from " ++ raw) (extractSerialNumber settings raw == Right serial)
  forM_ ["", "DN号:13268000872605", "hs13268000872605", "HX13268000872605",
         "HS1326800087260", "HS1326800087260watwwwhsbankcomcn",
         "HS132680008726O5", "HS13268000-872605", "HS132680008726050",
         "HS１３２６８０００８７２６０５", serial ++ "/HS13268000872606"] $ \raw ->
    assert ("reject invalid or ambiguous serial " ++ raw) (either (const True) (const False) (extractSerialNumber settings raw))
  forM_ [SerialNumberFilter "" 16, SerialNumberFilter "HS:" 16,
         SerialNumberFilter "H S" 16, SerialNumberFilter "HS" 2,
         SerialNumberFilter "HS" 0, SerialNumberFilter "HS" 129] $ \invalid ->
    assert "invalid settings fail closed" (either (const True) (const False) (extractSerialNumber invalid serial))
  assert "other prefixes and total lengths work" $
    extractSerialNumber (SerialNumberFilter "DN" 8) "编号DN123456website" == Right "DN123456"
  putStrLn "PASS: strict prefix/case/body/total length, website trimming, whitespace, ambiguity and invalid settings"
  testPersistence

testPersistence :: IO ()
testPersistence = bracket temporary removeDirectoryRecursive $ \directory ->
  withSetting "HOME" directory $ withSetting "SEQUENCE_RUNTIME_DIR" (directory ++ "/ram") $ do
    createDirectory (directory ++ "/ram")
    let settings = SerialNumberFilter "DN" 12
    withRuntimeConfigFile "config2.scm" WriteMode $ \handle ->
      hPutStr handle ("(begin\n" ++ serialNumberFilterProfile settings ++ ")")
    persistRuntimeProfile 2
    -- Simulate a new process after RAM state disappears, using fresh refs and
    -- the actual Scheme property loader, not a replacement parser.
    removeFile (directory ++ "/ram/config2.scm")
    let saved = directory ++ "/ocrconfigs/sequence3/config2.scm"
    bytes <- B.readFile saved
    assert "Save Parameters commits a permanent profile immediately" (not (B.null bytes))
    prefix <- newIORef (T.pack (serialPrefix defaultSerialNumberFilter))
    size <- newIORef (serialLength defaultSerialNumberFilter)
    refs <- newIORef (Map.fromList [("serial-number-prefix", TextHub1 prefix), ("serial-number-total-length", CombHub1 size)])
    env <- Scheme.r5rsEnv
    _ <- runExceptT $ Variables.defineVar env "all-controls-references" (AllConfigs refs)
    result <- Scheme.evalString env =<< readFile saved
    restored <- SerialNumberFilter <$> (T.unpack <$> readIORef prefix) <*> readIORef size
    assert ("next startup restores prefix and total length: " ++ result) (restored == settings)
    assert "restored settings drive the same extraction" $
      extractSerialNumber restored "DN1234567890website" == Right "DN1234567890"
    putStrLn "PASS: immediate per-profile disk save and new-process Scheme restore of prefix and length"
  where
    temporary = do
      (path, handle) <- openTempFile "/tmp" "engraving-serial-filter."
      hClose handle
      removeFile path
      createDirectory path
      pure path
    withSetting key value action = do
      previous <- lookupEnv key
      bracket_ (setEnv key value) (maybe (unsetEnv key) (setEnv key) previous) action
