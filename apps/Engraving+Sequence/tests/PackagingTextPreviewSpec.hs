{-# LANGUAGE DataKinds #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE QuasiQuotes #-}
{-# LANGUAGE TemplateHaskell #-}

-- Render the actual inspector without opening a camera or writing any PLC
-- register. Also exercise the exact crop sent to the production OCR client.
module Main where

import Control.Exception (bracket_)
import Control.Monad (unless, void)
import qualified Data.ByteString as B
import qualified Data.ByteString.Char8 as BC
import Data.IORef
import Data.Word
import DearImGui
import qualified DearImGui.FontAtlas as Fonts
import DearImGui.GLFW
import DearImGui.GLFW.OpenGL
import DearImGui.OpenGL3
import Foreign hiding (void)
import Foreign.C.Types (CFloat(..), CInt(..))
import qualified Graphics.UI.GLFW as GLFW
import Graphics.GL
import qualified Language.C.Inline as C
import qualified Language.C.Inline.Cpp as Cpp
import qualified OpenCV as CV
import OpenCV.Internal.Core.Types.Mat
import OpenCV.TypeLevel
import PackagingTextPreview
import qualified PackagingTextVerification as PK
import System.Environment
import System.FilePath ((</>), takeDirectory)
import TextRecog (prepareOcr, predictChineseOcr)

C.context Cpp.cppCtx
C.include "imgui.h"
C.include "imgui_internal.h"

assert :: String -> Bool -> IO ()
assert label passed = unless passed (fail label)

main :: IO ()
main = do
  args <- getArgs
  let imagePath = head args
  unsetEnv "OCR_PACKAGING_TEXT_CONFIG"
  input <- B.readFile imagePath
  let source = unsafeCoerceMat (CV.imdecode CV.ImreadColor input) :: CV.Mat ('S ['D, 'D]) ('S 3) ('S Word8)
  runtime <- PK.newPackagingTextRuntime
  writeIORef (PK.packageRoiX runtime) 20
  writeIORef (PK.packageRoiY runtime) 30
  writeIORef (PK.packageRoiWidth runtime) 320
  writeIORef (PK.packageRoiHeight runtime) 180
  writeIORef (PK.packageRatio runtime) 2
  writeIORef (PK.packageOffsetX runtime) 7
  writeIORef (PK.packageOffsetY runtime) 11
  cropped <- packagingTextCrop runtime source >>= either fail pure
  assert "ratio selects source pixels instead of scaling OCR input" (miShape (matInfo cropped) == [90,160])
  firstPixel <- withMatData cropped $ \_ ptr -> peekArray 3 (castPtr ptr :: Ptr Word8)
  assert "crop uses camera vertical orientation, position and offset" (firstPixel == [80, fromIntegral ((599-41) `mod` 251), 27])
  writeIORef (PK.packageScale runtime) 2
  scaled <- packagingTextCrop runtime source >>= either fail pure
  assert "scale only enlarges OCR input" (miShape (matInfo scaled) == [180,320])
  writeIORef (PK.packageRoiX runtime) 10000
  invalid <- packagingTextCrop runtime source
  assert "invalid selection returns an NG error" (either (const True) (const False) invalid)
  putStrLn "PASS: camera orientation, ROI position, offset, ratio, OCR scale and invalid ROI"

  ok <- GLFW.init
  assert "GLFW initializes" ok
  GLFW.windowHint (GLFW.WindowHint'ContextVersionMajor 3)
  GLFW.windowHint (GLFW.WindowHint'ContextVersionMinor 3)
  GLFW.windowHint (GLFW.WindowHint'OpenGLProfile GLFW.OpenGLProfile'Core)
  GLFW.windowHint (GLFW.WindowHint'Visible False)
  Just window <- GLFW.createWindow 900 650 "Packaging text preview regression test" Nothing Nothing
  GLFW.makeContextCurrent (Just window)
  context <- createContext
  [C.block| void { ImGui::GetIO().IniFilename = nullptr; } |]
  void (glfwInitForOpenGL window False)
  void openGL3Init
  [font] <- Fonts.rebuild [Fonts.FromTTF "font/msyhl.ttc" 18 Nothing Fonts.ChineseFull]
  texture <- alloca $ \ptr -> glGenTextures 1 ptr >> peek ptr
  glBindTexture GL_TEXTURE_2D texture
  glTexParameteri GL_TEXTURE_2D GL_TEXTURE_MIN_FILTER GL_LINEAR
  glTexParameteri GL_TEXTURE_2D GL_TEXTURE_MAG_FILTER GL_LINEAR
  writeIORef (PK.packageRoiX runtime) 500
  writeIORef (PK.packageRoiY runtime) 80
  writeIORef (PK.packageRoiWidth runtime) 300
  writeIORef (PK.packageRoiHeight runtime) 160
  writeIORef (PK.packageScale runtime) 1
  writeIORef (PK.packageRatio runtime) 1
  writeIORef (PK.packageOffsetX runtime) 0
  writeIORef (PK.packageOffsetY runtime) 0
  mouse <- newIORef ((-100), (-100), False)
  let frame expanded = do
        openGL3NewFrame
        glfwNewFrame
        (mx,my,down) <- readIORef mouse
        let mouseX = realToFrac mx :: CFloat
            mouseY = realToFrac my :: CFloat
            mouseDown = if down then 1 else 0 :: CInt
        [C.block| void {
          ImGui::GetIO().MousePos = ImVec2($(float mouseX), $(float mouseY));
          ImGui::GetIO().MouseDown[0] = $(int mouseDown) != 0;
        } |]
        newFrame
        position <- newIORef (ImVec2 10 10)
        size <- newIORef (ImVec2 450 500)
        setNextWindowPos position ImGuiCond_Always Nothing
        setNextWindowSize size ImGuiCond_Always
        actions <- bracket_ (pushFont font) popFont $
          bracket_ (begin3 "参数设置") end $ do
            setNextItemOpen expanded
            renderPackagingTextPreview runtime texture font source
        render
        glClearColor 0.15 0.15 0.15 1
        glClear GL_COLOR_BUFFER_BIT
        openGL3RenderDrawData =<< getDrawData
        pure actions
      previewActive = (/= 0) <$> [C.exp| int {
        (ImGui::FindWindowByName("包装盒预览") && ImGui::FindWindowByName("包装盒预览")->Active) ? 1 : 0
      } |]
  _ <- frame False
  previewActive >>= assert "collapsed header does not open preview" . not
  _ <- frame True
  _ <- frame True
  previewActive >>= assert "expanding 包装盒文字比对 opens 包装盒预览"
  -- Save the actual OpenGL framebuffer for visual inspection of the Chinese
  -- labels and independent preview (no screenshots of the operator's desktop).
  (fbW,fbH) <- GLFW.getFramebufferSize window
  pixels <- allocaBytes (fbW * fbH * 3) $ \ptr -> do
    glReadPixels 0 0 (fromIntegral fbW) (fromIntegral fbH) GL_RGB GL_UNSIGNED_BYTE ptr
    B.packCStringLen (castPtr ptr, fbW * fbH * 3)
  let rows = reverse [B.take (fbW * 3) (B.drop (row * fbW * 3) pixels) | row <- [0..fbH-1]]
  B.writeFile (takeDirectory imagePath </> "inspector.ppm") $
    BC.pack ("P6\n" ++ show fbW ++ " " ++ show fbH ++ "\n255\n") <> B.concat rows
  -- Drive ImGui's own input (not the desktop mouse) through each button in
  -- this fixed test layout. Calibration must work while the guard is off.
  writeIORef mouse (35,223,False)
  _ <- frame True
  writeIORef mouse (35,223,True)
  _ <- frame True
  writeIORef mouse (35,223,False)
  evaluated <- frame True
  assert "评估 submits only an evaluation even while disabled" (evaluated == (True,False))
  writeIORef mouse (110,223,False)
  _ <- frame True
  writeIORef mouse (110,223,True)
  _ <- frame True
  writeIORef mouse (110,223,False)
  produced <- frame True
  assert "检测一次 is a distinct production action" (produced == (False,True))
  writeIORef mouse (-100,-100,False)
  [C.block| void {
    ImGuiWindow* window = ImGui::FindWindowByName("包装盒预览");
    ImGui::SetWindowPos(window, ImVec2(410, 110), ImGuiCond_Always);
    ImGui::SetWindowSize(window, ImVec2(270, 190), ImGuiCond_Always);
  } |]
  _ <- frame True
  x <- readIORef (PK.packageRoiX runtime)
  y <- readIORef (PK.packageRoiY runtime)
  w <- readIORef (PK.packageRoiWidth runtime)
  h <- readIORef (PK.packageRoiHeight runtime)
  assert "moving and resizing preview calibrates independent ROI" ([x,y,w,h] == [410,110,270,190])
  _ <- frame False
  previewActive >>= assert "collapsing header hides preview" . not
  putStrLn "PASS: collapsed/expanded Chinese inspector, preview opening/closing and movable/resizable ROI"
  openGL3Shutdown
  glfwShutdown
  destroyContext context
  GLFW.destroyWindow window
  GLFW.terminate

  -- Optional end-to-end request uses the same forced GPU/Chinese client as
  -- the production app, irrespective of the primary barcode OCR dispatch.
  case drop 1 args of
    [ocrImagePath] -> do
      bytes <- B.readFile ocrImagePath
      let ocrImage = unsafeCoerceMat (CV.imdecode CV.ImreadColor bytes)
      client <- prepareOcr
      recognized <- predictChineseOcr ocrImage client
      let result = PK.comparePackagingText "客服电话：96008" (Right recognized)
      assert ("GPU text verification: " ++ show result) (PK.packagingTextPassed result)
      putStrLn ("PASS: PP-OCRv6 medium GPU text recognition: " ++ recognized)
    _ -> pure ()
