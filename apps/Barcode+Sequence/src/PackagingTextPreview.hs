{-# LANGUAGE DataKinds #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE BlockArguments #-}

-- The same calibration surface as Engraving+Compare: expanding the header
-- opens a movable/resizable camera preview. Its position and size select an
-- independent ROI, leaving the barcode and sequence previews untouched.
module PackagingTextPreview (renderPackagingTextPreview, packagingTextCrop) where

import Control.Exception (bracket_)
import Control.Monad (when)
import Control.Monad.Trans.Except (runExcept)
import Data.IORef
import Data.Text (Text)
import Data.Word (Word8)
import DearImGui
import Foreign hiding (void)
import Graphics.GL
import Linear.V2 (V2(..))
import OpenCV hiding (Font)
import OpenCV.Internal.Core.Types.Mat
import OpenCV.TypeLevel
import qualified PackagingTextVerification as PK

-- Keep the crop identical to the engraving comparator: ratio controls the
-- source region represented by the preview; scale only resizes OCR input.
packagingTextCrop :: PK.PackagingTextRuntime
                  -> Mat ('S ['D, 'D]) ('S 3) ('S Word8)
                  -> IO (Either String (Mat ('S ['D, 'D]) ('S 3) ('S Word8)))
packagingTextCrop runtime src = do
  x <- readIORef (PK.packageRoiX runtime)
  y <- readIORef (PK.packageRoiY runtime)
  w <- readIORef (PK.packageRoiWidth runtime)
  h <- readIORef (PK.packageRoiHeight runtime)
  ratio <- readIORef (PK.packageRatio runtime)
  scale <- readIORef (PK.packageScale runtime)
  ox <- readIORef (PK.packageOffsetX runtime)
  oy <- readIORef (PK.packageOffsetY runtime)
  let values = [x,y,w,h,ratio,scale,ox,oy]
  if any (\v -> isNaN v || isInfinite v) values || ratio < 1 || scale < 1 ||
     round (w / ratio) <= (0 :: Int) || round (h / ratio) <= (0 :: Int)
    then pure (Left "刻字识别区域无效，请重新选择")
    else pure $ either (const (Left "刻字识别区域无效，请重新选择")) Right $ runExcept $
      cvtColor rgb bgr (matFlip src FlipVertically) >>=
      (`matSubRect` toRect (HRect (V2 (round x + round ox) (round y + round oy))
                                 (V2 (round (w / ratio)) (round (h / ratio))))) >>=
      cvtColor bgr rgb >>= resize (ResizeRel (pure (realToFrac scale))) InterLinear

renderPackagingTextPreview :: PK.PackagingTextRuntime -> GLuint -> Font
                           -> Mat ('S ['D, 'D]) ('S 3) ('S Word8)
                           -> IO (Bool, Bool)
renderPackagingTextPreview runtime texId font src = bracket_ (pushFont font) popFont $ do
  -- Older numeric-only configurations have a zero-size ROI. Give the visual
  -- selector a usable initial window without enabling production verification.
  w <- readIORef (PK.packageRoiWidth runtime)
  h <- readIORef (PK.packageRoiHeight runtime)
  when (w <= 0 || h <= 0) $ do
    writeIORef (PK.packageRoiX runtime) 300
    writeIORef (PK.packageRoiY runtime) 150
    writeIORef (PK.packageRoiWidth runtime) 300
    writeIORef (PK.packageRoiHeight runtime) 160
  opened <- collapsingHeader "包装盒文字比对"
  if not opened then pure (False, False) else do
    (evaluate, once) <- withID ("packaging text" :: Text) $ do
      changed <- checkbox "启用包装盒文字比对" (PK.packageEnabled runtime)
      -- A checked guard must survive a restart even if the operator has not
      -- saved the ROI/preset yet. Production still defaults off on first use.
      when changed $ PK.persistPackagingTextSettings runtime
      _ <- dragFloat "ratio" (PK.packageRatio runtime) 0.1 1.0 4.0
      sameLine
      helpMarker "调整包装盒预览窗口的放大倍数，当图像比较小的时候，调整图像大小，便于人工观察"
      _ <- dragFloat "scale" (PK.packageScale runtime) 0.1 1.0 10.0
      sameLine
      helpMarker "刻字图像输入OCR识别程序前的放大倍数，如果刻字间距太密导致识别率低，可以调整这个放大倍数"
      ox <- readIORef (PK.packageOffsetX runtime)
      oy <- readIORef (PK.packageOffsetY runtime)
      offset <- newIORef (ox, oy)
      _ <- dragFloat2 "offSet" offset 1.0 0.0 500.0
      (newOx,newOy) <- readIORef offset
      writeIORef (PK.packageOffsetX runtime) newOx
      writeIORef (PK.packageOffsetY runtime) newOy
      sameLine
      helpMarker "包装盒预览窗口的位置偏移，当刻字坐标太靠近屏幕下边沿或者右边沿，预览窗口显示不全的时候，配合预览窗口放大倍数进行调整"
      _ <- inputText "预设文字" (PK.packagePreset runtime) 4096
      sameLine
      helpMarker "识别文字中包含完整预设文字即通过，允许前后有其他文字。保留中文、英文大小写、数字及标点；忽略空白，中英文冒号等价。不进行顺号检查。保存参数可记忆当前文字。"
      evaluate <- button "评估"
      sameLine
      helpMarker "比对选中区域的刻字与预设文字并显示结果；评估不写PLC，不改变生产计数。点击检测一次或PLC触发进行生产检测。"
      sameLine
      once <- button "检测一次"
      pure (evaluate, once)

    x <- readIORef (PK.packageRoiX runtime)
    y <- readIORef (PK.packageRoiY runtime)
    w <- readIORef (PK.packageRoiWidth runtime)
    h <- readIORef (PK.packageRoiHeight runtime)
    pos <- newIORef (ImVec2 x y)
    size <- newIORef (ImVec2 w h)
    setNextWindowPos pos ImGuiCond_Once Nothing
    setNextWindowSize size ImGuiCond_Once
    bracket_ (begin3 "包装盒预览") end $ do
      let src' = matFlip src FlipVertically
      glBindTexture GL_TEXTURE_2D texId
      -- RGB rows may not be multiples of four bytes on all cameras.
      alloca $ \alignment -> do
        glGetIntegerv GL_UNPACK_ALIGNMENT alignment
        oldAlignment <- peek alignment
        glPixelStorei GL_UNPACK_ALIGNMENT 1
        withMatData src' $ \_ ptr -> do
          let [imageH,imageW] = miShape (matInfo src')
          glTexImage2D GL_TEXTURE_2D 0 GL_RGB imageW imageH 0 GL_RGB GL_UNSIGNED_BYTE (castPtr ptr)
        glPixelStorei GL_UNPACK_ALIGNMENT oldAlignment

      -- Like the original preview, moving/resizing the window calibrates the
      -- ROI. Show exactly the pixels that packagingTextCrop sends to OCR,
      -- including at ratio > 1 (the original used inconsistent UV extents).
      ImVec2 px py <- getWindowPos
      ImVec2 windowW windowH <- getWindowSize
      writeIORef (PK.packageRoiX runtime) px
      writeIORef (PK.packageRoiY runtime) py
      writeIORef (PK.packageRoiWidth runtime) windowW
      writeIORef (PK.packageRoiHeight runtime) windowH
      ratio <- readIORef (PK.packageRatio runtime)
      ox <- readIORef (PK.packageOffsetX runtime)
      oy <- readIORef (PK.packageOffsetY runtime)
      let [imageH,imageW] = miShape (matInfo src)
          fw = fromIntegral imageW
          fh = fromIntegral imageH
          cropX = fromIntegral (round px + round ox :: Int)
          cropY = fromIntegral (round py + round oy :: Int)
          cropW = fromIntegral (round (windowW / ratio) :: Int)
          cropH = fromIntegral (round (windowH / ratio) :: Int)
      with (ImVec2 windowW windowH) \sizePtr ->
        with (ImVec2 (cropX / fw) (cropY / fh)) \uv0 ->
          with (ImVec2 ((cropX + cropW) / fw) ((cropY + cropH) / fh)) \uv1 ->
            with (ImVec4 1 1 1 1) \tint ->
              with (ImVec4 1 1 1 0.5) \background ->
                image (intPtrToPtr (fromIntegral texId)) sizePtr uv0 uv1 tint background
    pure (evaluate, once)
