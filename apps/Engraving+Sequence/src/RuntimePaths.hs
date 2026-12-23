module RuntimePaths (getRuntimeDirectory, withRuntimeConfigFile, persistRuntimeProfile) where

import Control.Exception (bracketOnError)
import qualified Data.ByteString as B
import Data.Maybe (fromMaybe)
import System.Directory
import System.Environment (lookupEnv)
import System.IO (Handle, IOMode, withFile, openBinaryTempFile, hClose, hSetEncoding, utf8)

-- The installed launcher supplies a private directory for each user's session.
-- Keep the original location when running directly through Stack.
getRuntimeDirectory :: IO FilePath
getRuntimeDirectory = fromMaybe "/dev/shm/sequence3" <$> lookupEnv "SEQUENCE_RUNTIME_DIR"

withRuntimeConfigFile :: FilePath -> IOMode -> (Handle -> IO a) -> IO a
withRuntimeConfigFile name mode action = do
  directory <- getRuntimeDirectory
  withFile (directory ++ "/" ++ name) mode $ \handle -> do
    hSetEncoding handle utf8
    action handle

-- Save immediately, not only on normal GUI exit: a reboot must not lose the
-- serial filter and silently restore a different inspection rule.
persistRuntimeProfile :: Int -> IO ()
persistRuntimeProfile profile
  | profile < 1 || profile > 3 = ioError (userError "Invalid configuration profile")
  | otherwise = do
      runtime <- getRuntimeDirectory
      home <- getHomeDirectory
      let directory = home ++ "/ocrconfigs/sequence3"
          name = "config" ++ show profile ++ ".scm"
      createDirectoryIfMissing True directory
      bytes <- B.readFile (runtime ++ "/" ++ name)
      bracketOnError (openBinaryTempFile directory (name ++ ".tmp"))
        (\(path, handle) -> hClose handle >> removeFile path)
        (\(path, handle) -> do
          B.hPut handle bytes
          hClose handle
          renameFile path (directory ++ "/" ++ name))
