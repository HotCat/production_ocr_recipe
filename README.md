# Production OCR applications

Six Haskell/OpenCV production clients and their shared, locally modified source
dependencies. All camera SDKs, compiled programs/libraries, build caches, OCR
models, Python environments, production databases and old source backups are
excluded from Git.

| Application | Inspection | Camera environment variable |
| --- | --- | --- |
| `Barcode+Sequence` | Barcode continuity with optional printed-text guard | `SEQUENCE_OCR_CAMERA` |
| `Barcode+Sequence+Barcode` | Product/packaging barcodes match verbatim; independent print guards and product continuity | `DOUBLE_BARCODE_CAMERA` |
| `Barcode+Sequence+Engraving` | Barcode continuity/print guard plus engraved serial comparison | `BARCODE_ENGRAVING_CAMERA` |
| `Engraving+Sequence` | Engraved serial continuity with a configurable prefix/total-length filter | `SEQUENCE_CAMERA` |
| `Engraving+Compare` | Mixed Chinese/English text contains a saved preset; no sequence mechanism | `ENGRAVING_COMPARE_CAMERA` |
| `PackagingBack+Compare` | 包装盒背面文字比对; independent preset/ROI, camera and logs | `PACKAGING_BACK_COMPARE_CAMERA` |

The first five camera defaults are `Hikvision`; `PackagingBack+Compare` defaults
to `MV-SUA131GC#0` so it can use a different camera concurrently. `Hikvision`
selects the unique Hikvision/Hikrobot
USB3 or GigE device by manufacturer, ignoring third-party MVS entries. To select
one of multiple Hikvision cameras, use `Hikvision:SERIAL`. See
[docs/CAMERA_SELECTION.md](docs/CAMERA_SELECTION.md). Each application keeps its
existing production workflow and calibration namespace. `Engraving+Compare` includes immediate preset
persistence and restores the last saved profile on startup. Both comparison apps use preset substring matching,
ignore whitespace and treat `：`/`:` equally; case and other punctuation matter.

For the `Engraving+Sequence` prefix/length controls and consistent filtered
serial-range selection, see [the serial filter guide](docs/ENGRAVING_SERIAL_FILTER.md).

## Layout

```text
apps/                    Six independent Camera executables and their tests
assets/                  Shared fonts, textures and splash image
services/paddleocr_service/  One shared ZeroMQ/PaddleOCR service
dependencies/           Local source snapshots (no submodule checkout required)
  dear-imgui/            Haskell bindings + ImGui, ImGuizmo and ImPlot sources
  glm/                   GLM headers used by the bindings
  haskell-opencv/         Modified Haskell OpenCV binding
  husk-scheme/            Modified Scheme interpreter/device wrappers
  vision-native/         FFP/reconstruction/codec/projector source closure
  modbuspp/              Modified header-only Modbus/TCP library
scripts/                 Build, local SDK paths, launch, service setup and audit
```

The six Cabal packages are all named `Camera`, so build one application at a
time using its own Stack file. Each references the same libraries in
`dependencies/`; these are real source copies, including local modifications,
not references to the old workstation checkout.

## Build on Ubuntu 24.04 amd64

Install Stack/GHC tooling and the external native prerequisites in
[docs/BUILDING.md](docs/BUILDING.md), including the separately supplied camera and
motion SDKs. GHC 8.10.7 is selected by the pinned `lts-18.28` resolver; other
Hackage packages come from that resolver and each application's pinned extra
dependencies/lockfile.

```sh
git clone https://github.com/HotCat/production_ocr_recipe.git
cd production_ocr_recipe

# Supply external vendor paths if they are not already in the system search path.
# These generated files stay local and are ignored by Git.
python3 scripts/configure-local.py \
  --library-dir /path/to/zmotion/lib \
  --include-dir /path/to/mindvision/include

scripts/build-native.sh
scripts/build-app.sh 'Engraving+Compare'
# Or build all six clients:
scripts/build-all.sh
```

Executables are created in `apps/NAME/bin/Camera`. The native output is under
`build/native/{fpp,reconstruct}`. Both are ignored. Use
`BUILD_JOBS=1 scripts/build-native.sh` if compilation memory is limited.
CMake prefixes for externally installed packages can be supplied to
`build-native.sh`, for example `-DCMAKE_PREFIX_PATH=/opt/vision-libraries`.

The customized Husk exports 3D/projector/motion APIs and consequently still
links their native libraries. Their required source is included even though
the OCR workflows only use part of that API. See [dependencies/README.md](dependencies/README.md).

## Operator launcher

The PySide6 launcher provides a program list, a camera/Modbus parameter inspector,
status tracking and one managed instance per program.
For the independent **包装盒背面文字比对** station, including how to add its entry
to an existing launcher JSON, see [the station guide](docs/PACKAGING_BACK_COMPARE.md). Program availability is
managed entirely through its JSON configuration; the UI has no add/remove
controls. Parameters can be extended through configuration definitions.

```sh
scripts/install-launcher.sh
scripts/run-launcher.sh
```

The user configuration is `~/.config/production-ocr-launcher/config.json`.
See [launcher/README.md](launcher/README.md) for program entries, parameter
bindings, process lifetime and desktop installation.

## Shared PaddleOCR

Use an existing compatible service by setting `PADDLEOCR_ENDPOINT`, or create a
separate Python environment from [services/paddleocr_service/README.md](services/paddleocr_service/README.md).
Models are downloaded/prepared separately and are not committed. Multiple
clients share one service; its ZeroMQ broker routes requests to two independent
CPU model workers, plus one optional serial NVIDIA GPU worker. The Chinese
engraving comparator defaults to strict GPU dispatch so a missing GPU worker
is reported instead of silently increasing inference latency. Up to two CPU
inferences and one GPU inference can run concurrently. Additional
requests wait for a free worker. Each worker defaults to two CPU threads;
`PADDLEOCR_WORKERS=1` selects serial fallback. A client reply timeout includes
queue time. Per-app JSON `ocr_dispatch` selects `cpu`, `gpu` or `auto` without
adding operator UI controls. See [GPU dispatch and offline deployment](docs/GPU_OCR_DEPLOYMENT.md)
for the isolated CUDA runtime and portable service/model bundle.

Each request selects its model profile. `Engraving+Compare` and
`PackagingBack+Compare` use the Chinese
PP-OCRv6 medium pipeline; the other four applications' primary checks use the original
`ch_PP-OCRv3_det_infer` + `en_PP-OCRv3_rec_infer` weights, with angle
classification disabled. Import the legacy weights/dictionary once as described
in the service README; they are stored under the service's own `.cache`, so
the old Debian disk is not a runtime dependency. Rebuild clients when upgrading
from the old protocol so `Engraving+Compare` sends its explicit Chinese profile.

The four production applications also provide an optional **包装盒文字比对**
ROI with its own preset. This extra check always requests Chinese v6 medium
on the GPU, independently of the primary check's JSON dispatch policy. When
enabled, the normalized preset must occur in the recognized package text before
the combined production verdict can pass. It defaults off until calibrated.
See the [production PC handoff note](docs/PRODUCTION_T4_PACKAGING_HANDOFF.md)
for source updates, Tesla T4 selection, calibration and acceptance checks.

```sh
services/paddleocr_service/run.sh
# In another terminal, from the repository root:
scripts/run-app.sh 'Engraving+Compare'
```

`run-app.sh` seeds missing user Scheme profiles without overwriting existing
calibration, sets the working directory for assets and finds the built native
libraries. Preserve vendor library search paths in `LD_LIBRARY_PATH` if your
SDKs were installed outside the system linker search directories. On this
workstation `paddleocr.service` runs from `services/paddleocr_service` in this
repository and owns port 5555. Use that existing service; do not start a second
listener on the same endpoint. Its environment and all five models have been
migrated here, so the old application checkout is no longer required by OCR.

## Verification

```sh
python3 scripts/audit-source.py
services/paddleocr_service/.venv/bin/python -m unittest services.paddleocr_service.test_server
cd apps/Engraving+Compare
../../scripts/test-app.sh 'Engraving+Compare'
# The same helper runs the barcode suites for each barcode application.
# Add --real to exercise an already running OCR service as well.
```

The tests run without camera/PLC operations. The GUI and actual machine cycle
still require testing with the physical camera/controller. Results from this
repository import are recorded in [docs/VALIDATION.md](docs/VALIDATION.md).

The existing Debian packaging tools are retained under
`apps/Engraving+Sequence/packaging`; they build the original `engraving-sequence`
client package and a separate shared OCR package. They are not yet a generic
installer for all six client identities. Generated SDK/runtime bundles must
stay outside Git.

See [THIRD_PARTY.md](THIRD_PARTY.md) for component notices. The import preserves
the production working directories; development takes place in this new clone.

## Production records

All six clients record final OK/NG decisions in per-application SQLite databases.
The launcher inspector's **生产记录 / 日历** button opens date distribution and
query views. Shared persisted clock protection blocks production launches after
system time regresses. See [launcher/README.md](launcher/README.md#production-history-and-offline-clock-protection)
for fields, data locations, offline clock limits, backups and regression tests.
The Haskell writer and SQL schemas are in `shared/production-log/`; keep that
folder when copying or building this repository. Schemas are embedded in compiled
clients, so deployed Haskell binaries do not require their source files.


### Client CPU limits and profiling

Each client binary is built with GHC RTS default `-N2`, limiting the Haskell
runtime to two capabilities. `scripts/run-app.sh` also sets `GHCRTS=-N2` so an
inherited shell setting cannot silently expand the client across all logical
CPUs. On a constrained production line, use `OCR_RTS_CAPABILITIES=1` to run a
client with one Haskell capability. This setting controls GHC scheduling and
GC workers only. Each GUI client also sets OpenCV's native worker pool to **one
thread**, independently of GHC. This eliminated excessive native worker CPU in
the live barcode client (about 471% to 108% on the measured machine).

For the production runtime, build the isolated worker-free OpenCV core with
`scripts/build-opencv-lowcpu.sh /path/to/opencv-4.2.0` before rebuilding the apps.
The launcher and rebuilt binaries use it automatically; `--runtime-info` reports
`OpenCV parallel backend=none`. Live previews also skip unused mipmap generation,
which is costly when OpenGL falls back to CPU rendering.
Each client also defaults Mesa's llvmpipe software renderer to one worker before
creating a GL context. `LP_NUM_THREADS` overrides that setting; hardware GPU
rendering is unaffected.

With the original system OpenCV, `OCR_OPENCV_THREADS=1..16` overrides the native
limit and `auto` restores its machine-dependent default for comparisons. With
the worker-free core, the actual count stays one. `OCR_CPU_PROFILE=1`
enables five-second frame/phase/GC timing reports in the runtime log. No frame
rate or production trigger throttling is introduced. See
[docs/CPU_PROFILING.md](docs/CPU_PROFILING.md) for measurements, scope and commands.
