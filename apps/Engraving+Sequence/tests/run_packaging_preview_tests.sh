#!/bin/sh
# Actual ImGui rendering and OCR crop checks; no camera or PLC connection.
set -eu
app_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
repo_dir=$(CDPATH= cd -- "$app_dir/../.." && pwd)
cd "$app_dir"
case "${1:-}" in
  ''|--real) ;;
  *) echo 'Usage: tests/run_packaging_preview_tests.sh [--real]' >&2; exit 2 ;;
esac
test_dir=$(mktemp -d /tmp/packaging-preview-tests.XXXXXX)
export STACK_YAML="$app_dir/stack.yaml"
if [ -f stack.local.yaml ]; then export STACK_YAML="$app_dir/stack.local.yaml"; fi
export LD_LIBRARY_PATH="$repo_dir/build/native/opencv-lowcpu/lib:$repo_dir/build/native/fpp:$repo_dir/build/native/reconstruct${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
test_python=${BARCODE_TEST_PYTHON:-"$repo_dir/services/paddleocr_service/.venv/bin/python"}
"$test_python" - "$test_dir" <<'PY'
from pathlib import Path
import sys
import numpy as np
from PIL import Image, ImageDraw, ImageFont
target = Path(sys.argv[1])
y, x = np.mgrid[:600, :800]
Image.fromarray(np.stack([x % 251, y % 251, np.full_like(x, 80)], axis=-1).astype('uint8')).save(target / 'coordinates.png')
label = Image.new('RGB', (1000, 200), 'white')
font = ImageFont.truetype('font/msyhl.ttc', 64)
ImageDraw.Draw(label).text((30, 55), '客服电话：96008', fill='black', font=font)
label.save(target / 'chinese.png')
PY
generated_dir=$(stack path --dist-dir)/build/Camera/Camera-tmp
stack --extra-lib-dirs "$repo_dir/build/native/fpp" --extra-lib-dirs "$repo_dir/build/native/reconstruct" ghc -- \
  -threaded -package dear-imgui -package GLFW-b -package gl -package linear \
  -package husk-scheme -package raw-strings-qq \
  -package text -package directory -package filepath -package async -package opencv \
  -package inline-c -package inline-c-cpp -package bytestring -package transformers \
  -package clock -package stm -i../../shared/production-log -isrc -i"$generated_dir" \
  -I../../dependencies/dear-imgui/imgui -optcxx-std=c++11 -lzmq \
  -outputdir "$test_dir" tests/PackagingTextPreviewSpec.hs -o "$test_dir/preview-tests"
if [ "${1:-}" = --real ]; then
  "$test_dir/preview-tests" "$test_dir/coordinates.png" "$test_dir/chinese.png"
else
  "$test_dir/preview-tests" "$test_dir/coordinates.png"
fi
