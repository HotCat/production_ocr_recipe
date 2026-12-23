# 包装盒背面文字比对

`apps/PackagingBack+Compare` is an independent clone of `apps/Engraving+Compare`.
It retains the same camera/ROI controls, preset substring matching, evaluation,
production inspection, timeout/recovery, blinking verdict and Modbus waveform.
Chinese and English text use the shared PP-OCRv6 medium service with GPU dispatch.
Multiple clients can submit concurrently; requests queue through the existing
worker. Each request owns its own ZeroMQ socket and receives its own reply.

## Build and add to an existing launcher

Run from the repository root:

```sh
python3 scripts/configure-local.py --app 'PackagingBack+Compare' \
  --library-dir /path/to/your/installed/zmotion/library
scripts/build-app.sh 'PackagingBack+Compare'
python3 scripts/add-packaging-back-compare.py
```

Supply the same vendor library/include directories as the existing comparison
app. See [BUILDING.md](BUILDING.md). New launcher installations already include
this sixth app. The addition script backs up an existing launcher JSON, adds
only the missing entry/camera candidate, and preserves existing program settings.
Use `--config /path/to/site.json` for a non-default launcher configuration.
Repeated runs preserve the new station's customized settings too.

Restart the launcher, select **包装盒背面文字比对**, and set its camera and Modbus
endpoint in the inspector. The new station defaults to `MV-SUA131GC#0`; the
original defaults to `Hikvision`. Choose distinct physical camera devices.
Select/calibrate the new ROI, enter **预设文字**, use **评估**, then **保存参数**.
This station starts with separate source-default profiles; it does not read or
overwrite the original station's saved calibration or preset.

## Independent identities and files

| Item | Original comparison station | Back-of-box station |
| --- | --- | --- |
| Launcher ID / instance key | `Engraving+Compare` | `PackagingBack+Compare` |
| Camera setting | `ENGRAVING_COMPARE_CAMERA` | `PACKAGING_BACK_COMPARE_CAMERA` |
| Saved profiles / preset | `~/ocrconfigs/engraving-compare/` | `~/ocrconfigs/packaging-back-compare/` |
| RAM profiles | `/dev/shm/engraving-compare/` | `/dev/shm/packaging-back-compare/` |
| SQLite file | `Engraving+Compare.sqlite3` | `PackagingBack+Compare.sqlite3` |

SQLite files normally live in `~/.local/share/production-ocr/production-logs/`.
The new app records final OK/NG, full timestamps, the inspection's actual preset,
detected text, failure reason and debug flag. It uses the existing schema; no
manual log migration is required. Both stations intentionally share the clock
rollback guard database and serialized SQLite writer lock.

Select each station in the launcher for its dedicated **运行日志** or
**生产记录 / 日历**. Runtime logs/locks are separate files under
`~/.local/state/production-ocr-launcher/`, keyed by a hash of the station ID.
One instance of each station is allowed; closing one does not stop the other.
Each app has its own working directory and ImGui layout file.

The back-of-box station accepts `PACKAGING_BACK_COMPARE_CONFIG_DIR` and
`PACKAGING_BACK_COMPARE_RUNTIME_DIR` overrides. Keep these distinct from the
original station's directories. Optional per-station settings include
`PACKAGING_BACK_COMPARE_INSPECTION_TIMEOUT_MS` (default 10000) and the JSON-only
`production_plot_capacity` (5–100, default 10), which the launcher passes as
`PACKAGING_BACK_COMPARE_PLOT_CAPACITY`.

## PLC protocol

The new station has independent `PACKAGING_BACK_COMPARE_MODBUS_HOST`,
`PACKAGING_BACK_COMPARE_MODBUS_PORT` and `PACKAGING_BACK_COMPARE_MODBUS_SLAVE`
settings. Defaults remain `192.168.0.68:4998`, slave `3`.

- Read holding register `10`: value `77` is HIGH and starts an inspection on a rising edge.
- OK: write holding register `14` = `99`.
- NG: write holding register `12` = `88`.

These are the zero-based addresses sent on the Modbus wire. Both the production
waveform sampler and the compatibility trigger reader use register `10`. The
original `Engraving+Compare` station retains registers `0`, `4` and `2`.

Configure the endpoint for this inspection station according to the machine's
PLC program. A held trigger produces one cycle and must go LOW before a new
cycle. Evaluation does not write verdict outputs or production rows. The
production watchdog returns NG on an OCR timeout; late replies cannot replace
the next cycle's verdict.

### Read-only register diagnostic

The following probe uses the same C++ Modbus library as the applications. It
only sends function 03 (holding-register reads); it never writes an OK/NG or
clears a PLC register. Addresses are zero-based wire offsets, so register `10`
means decimal 10 (`0x000A`), not reference notation `40010`.

```sh
# Hardware-free tests: register 10/0 = 77, wrong values and illegal addresses.
scripts/poll-modbus-trigger.sh --self-test
# HOST PORT SLAVE REGISTER EXPECTED SAMPLES INTERVAL_MS
scripts/poll-modbus-trigger.sh 192.168.0.68 4998 3 10 77 20 500
```

Use this station's actual endpoint and slave ID. The probe prints timestamped
values and a summary, with exit 0 if it observes the expected value without read
errors, 1 if all reads succeed but none matches, 2 for argument/communication/PLC
errors, and 124 if the 45-second process limit expires. A successful local
test demonstrates that the client can read 77 from register 10; only a live
PLC test while its program sets that register can confirm the physical trigger.
This diagnostic does not change the application's configured register mapping.

## Validation

```sh
scripts/test-app.sh 'PackagingBack+Compare'
scripts/test-debug-modbus.sh
scripts/test-production-logs.sh
QT_QPA_PLATFORM=offscreen launcher/.venv/bin/python -m unittest discover -s launcher/tests -v
```

These checks use mock OCR/loopback PLC and isolated SQLite data. The camera ROI
and real PLC cycle still need acceptance testing on the new physical station.
The existing OCR service and original running station need no restart for the
new client to submit requests.

The full clock-recovery tests also check for manually running `Camera`
processes. Run those with production clients closed. During development here,
only that external process discovery was mocked in a temporary test wrapper,
allowing the running station to remain untouched; production recovery checks
were not changed.

Verified on the development PC: successful build; comparison/preset persistence
and OCR-watchdog tests; all six clients' loopback Modbus tests; separate launcher
locks/runtime logs; concurrent Haskell writes to both stations' SQLite files;
55 launcher tests passed plus 6 compiled-writer tests run separately (all 14
production-log integration tests passed). The two actual station binaries also
submitted simultaneous Chinese GPU requests and received their respective
correct replies, without opening cameras or connecting to production PLCs.
