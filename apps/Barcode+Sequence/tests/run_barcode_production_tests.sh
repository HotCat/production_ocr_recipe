#!/bin/sh
# The actual production scheduler/decision used by the UI, without hardware.
set -eu
app_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
repo_dir=$(CDPATH= cd -- "$app_dir/../.." && pwd)
cd "$app_dir"
export STACK_YAML="$app_dir/stack.yaml"
if [ -f stack.local.yaml ]; then export STACK_YAML="$app_dir/stack.local.yaml"; fi
test_dir=$(mktemp -d /tmp/barcode-production-tests.XXXXXX)
trap 'rm -rf -- "$test_dir"' EXIT HUP INT TERM
stack --extra-lib-dirs "$repo_dir/build/native/fpp" --extra-lib-dirs "$repo_dir/build/native/reconstruct" ghc -- \
  -threaded -package dear-imgui -package text -package directory -package filepath \
  -package async -package Yampa -i../../shared/production-log -isrc \
  -outputdir "$test_dir" tests/BarcodeProductionSpec.hs -o "$test_dir/production-tests"
"$test_dir/production-tests"
stack --extra-lib-dirs "$repo_dir/build/native/fpp" --extra-lib-dirs "$repo_dir/build/native/reconstruct" ghc -- \
  -threaded -package dear-imgui -package text -package directory -package filepath \
  -package async -i../../shared/production-log -outputdir "$test_dir/shared" \
  ../../shared/production-log/tests/PackagingTextVerificationSpec.hs -o "$test_dir/packaging-tests"
"$test_dir/packaging-tests"
