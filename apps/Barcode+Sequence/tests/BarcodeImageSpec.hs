{-# LANGUAGE DataKinds #-}

module Main where

import BarcodeImage
import Control.Monad (forM_, unless)
import Control.Monad.Trans.Except (runExcept)
import qualified Data.ByteString as BS
import Data.Word (Word8)
import Linear.V2 (V2(..))
import OpenCV
import System.Environment (getArgs)

type Image = Mat ('S ['D, 'D]) ('S 3) ('S Word8)

original :: Image -> Rect2i -> Double -> Either CvException Image
original source rect scale = runExcept $
    cvtColor rgb bgr (matFlip source FlipVertically) >>=
    (`matSubRect` rect) >>=
    (pure . (`matFlip` FlipVertically) . matTranspose) >>=
    cvtColor bgr rgb >>=
    resize (ResizeRel (pure scale)) InterLinear

main :: IO ()
main = do
    [path] <- getArgs
    encoded <- BS.readFile path
    source <- either (fail . show) pure (runExcept (coerceMat (imdecode ImreadColor encoded))) :: IO Image
    let rects = [(0,0,1280,1024), (0,0,1,1), (1279,1023,1,1),
                 (323,135,453,346), (401,206,453,346), (10,20,301,405),
                 (-1,0,10,10), (0,-1,10,10), (1279,1023,2,2),
                 (0,1024,20,20), (0,0,-1,20)]
    forM_ rects $ \(x,y,w,h) -> forM_ [1,1.5,2.3] $ \scale -> do
        let rect = toRect (HRect (V2 x y) (V2 w h))
        case (original source rect scale, barcodeImage source rect scale) of
            (Left _, Left _) -> pure ()
            (Right old, Right new) -> do
                a <- exceptErrorIO (imencode (OutputPng defaultPngParams) old)
                b <- exceptErrorIO (imencode (OutputPng defaultPngParams) new)
                unless (a == b) $ fail ("Barcode crop pixels differ: " ++ show (x,y,w,h,scale))
            _ -> fail ("Barcode crop validity differs: " ++ show (x,y,w,h,scale))
    -- Cropping must also work with a strided source rather than only a whole Mat.
    strided <- exceptErrorIO (matSubRect source (toRect (HRect (V2 17 23) (V2 1000 900))))
    let rect = toRect (HRect (V2 10 20) (V2 301 405))
    a <- either (fail . show) pure (original strided rect 1.3 >>= imencode (OutputPng defaultPngParams))
    b <- either (fail . show) pure (barcodeImage strided rect 1.3 >>= imencode (OutputPng defaultPngParams))
    unless (a == b) $ fail "Strided source pixels differ"
    putStrLn "PASS: 34 full/edge/interior/invalid/strided ROI cases preserve exact pixels, orientation, scaling and rejection"
