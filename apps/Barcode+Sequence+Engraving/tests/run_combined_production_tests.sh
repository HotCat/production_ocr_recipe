#!/bin/sh
# The actual production scheduler/decision used by the UI, without hardware.
set -eu
app_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
repo_dir=$(CDPATH= cd -- "$app_dir/../.." && pwd)
cd "$app_dir"
export STACK_YAML="$app_dir/stack.yaml"
if [ -f stack.local.yaml ]; then export STACK_YAML="$app_dir/stack.local.yaml"; fi
test_dir=$(mktemp -d /tmp/barcode-engraving-production-tests.XXXXXX)
stack --extra-lib-dirs "$repo_dir/build/native/fpp" --extra-lib-dirs "$repo_dir/build/native/reconstruct" ghc -- \
  -threaded -package dear-imgui -package text -package directory -package filepath \
  -package async -package Yampa -i../../shared/production-log -isrc \
  -outputdir "$test_dir" tests/BarcodeEngravingProductionSpec.hs -o "$test_dir/production-tests"
"$test_dir/production-tests"
