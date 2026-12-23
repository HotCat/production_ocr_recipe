#!/bin/sh
# Read-only native probe; register addresses are zero-based Modbus wire offsets.
set -eu
repo_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
if [ "$#" -ne 1 ] || [ "$1" != --self-test ]; then
  if [ "$#" -ne 7 ]; then
    echo 'Usage: scripts/poll-modbus-trigger.sh HOST PORT SLAVE REGISTER EXPECTED SAMPLES INTERVAL_MS' >&2
    echo '       scripts/poll-modbus-trigger.sh --self-test' >&2
    exit 2
  fi
fi
test_dir=$(mktemp -d /tmp/ocr-modbus-read.XXXXXX)
trap 'rm -rf -- "$test_dir"' EXIT HUP INT TERM
${CXX:-c++} -std=c++14 -O2 -Wall -Wextra -pthread \
  -I"$repo_dir/dependencies/modbuspp" \
  "$repo_dir/shared/production-log/tests/ModbusReadOnlyProbe.cpp" -o "$test_dir/probe"
if [ "$1" = --self-test ]; then
  python3 "$repo_dir/shared/production-log/tests/check_modbus_read_only.py" "$test_dir/probe"
else
  # Bound connection/read stalls as well as normal polling. Timeout exits 124.
  timeout --signal=TERM --kill-after=2s 45s "$test_dir/probe" "$@"
fi
