#!/bin/sh
set -eu
repo_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
test_dir=$(mktemp -d /tmp/ocr-barcode-image.XXXXXX)
trap 'rm -rf -- "$test_dir"' EXIT HUP INT TERM
python3 - "$test_dir/source.ppm" <<'PY'
from pathlib import Path
import sys
# Distinct RGB channels and spatial variation expose flips/channel swaps.
pixels = bytes(v for y in range(1024) for x in range(1280)
               for v in ((x*17+y*3)%256, (x*7+y*19)%256, (x*23+y*11)%256))
Path(sys.argv[1]).write_bytes(b'P6\n1280 1024\n255\n'+pixels)
PY
cd "$repo_dir/apps/Barcode+Sequence"
export STACK_YAML="$PWD/stack.yaml"
if [ -f stack.local.yaml ]; then export STACK_YAML="$PWD/stack.local.yaml"; fi
stack ghc -- -package opencv -package linear -package bytestring -package transformers \
  -isrc -outputdir "$test_dir" tests/BarcodeImageSpec.hs -o "$test_dir/test"
export LD_LIBRARY_PATH="$repo_dir/build/native/opencv-lowcpu/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
"$test_dir/test" "$test_dir/source.ppm"
