#!/bin/sh
# Loopback only. No production camera, PLC connection or output writes.
set -eu
repo_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
test_dir=$(mktemp -d /tmp/ocr-modbus-transport.XXXXXX)
trap 'rm -rf -- "$test_dir"' EXIT HUP INT TERM
${CXX:-c++} -std=c++11 -O2 -Wall -Wextra -pthread \
  -I"$repo_dir/dependencies/modbuspp" \
  "$repo_dir/shared/production-log/tests/ModbusTransportProbe.cpp" -o "$test_dir/probe"
python3 "$repo_dir/shared/production-log/tests/check_modbus_transport.py" "$test_dir/probe"
