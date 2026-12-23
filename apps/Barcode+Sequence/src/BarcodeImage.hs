{-# LANGUAGE DataKinds #-}

module BarcodeImage (barcodeImage) where

import Control.Monad.Trans.Except (runExcept)
import Data.Word (Word8)
import Linear.V2 (V2(..))
import OpenCV

-- Keep the existing display-coordinate ROI and rotation, but crop before
-- copying pixels. RGB -> BGR -> RGB around a rotation cancels exactly.
barcodeImage :: Mat ('S ['D, 'D]) ('S 3) ('S Word8)
             -> Rect2i -> Double
             -> Either CvException (Mat ('S ['D, 'D]) ('S 3) ('S Word8))
barcodeImage source displayRect scale = runExcept $ do
    let HRect (V2 x y) (V2 width height) = fromRect displayRect
    cropped <- case miShape (matInfo source) of
        [sourceHeight, _] -> do
            original <- matSubRect source $ toRect $
                HRect (V2 x (sourceHeight - y - height)) (V2 width height)
            pure (matFlip original FlipVertically)
        _ -> matSubRect (matFlip source FlipVertically) displayRect
    resize (ResizeRel (pure scale)) InterLinear $
        matFlip (matTranspose cropped) FlipVertically
