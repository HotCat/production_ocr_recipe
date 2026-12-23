#!/bin/sh
set -eu
repo_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
test_dir=$(mktemp -d /tmp/ocr-mindvision-speed.XXXXXX)
trap 'rm -rf -- "$test_dir"' EXIT HUP INT TERM
${CXX:-c++} -std=c++14 -Wall -Wextra \
  -I"$repo_dir/dependencies/husk-scheme/hs-src/Device/Camera/Mindvision" \
  "$repo_dir/shared/camera-tests/MindvisionFrameSpeedSpec.cpp" \
  -o "$test_dir/frame-speed"
"$test_dir/frame-speed"
