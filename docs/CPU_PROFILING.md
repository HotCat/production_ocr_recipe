# Client CPU investigation

## 2026-12-23: Dual-barcode preview decoding only during range selection

`Barcode+Sequence+Barcode` (双条码顺号) also retained an unconditional product
barcode decode on every frame, although its production scheduler already used
Modbus independently of that preview. The packaging barcode path was already
decoded only by an inspection or explicit evaluation.

The product barcode now live-decodes only while the full `选择顺号区域` session
is open. Idle production frames display the camera and poll Modbus without
decoding either barcode. An accepted trigger captures both current barcode
regions, then the existing worker decodes and verifies them using their
independent printed-text guards. The complete decoded barcodes still compare
verbatim before sequence acceptance. Optional packaging-text verification still
participates in the same combined verdict and production-log event.

Run `scripts/test-app.sh 'Barcode+Sequence+Barcode'` for the guard, pair and
production regressions. Tests count live decoder calls during idle/open/closed
selection and check that a trigger inspects both barcode regions once. Missing
or invalid barcodes in either region complete as one NG; a held trigger cannot
retry later frames, and a confirmed low sample rearms the next cycle. Explicit
evaluation, manual inspection and debug Modbus actions remain available.

## 2026-12-23: Barcode+Sequence+Engraving selection-only preview decoding

`Barcode+Sequence+Engraving` already claimed production cycles from Modbus
independently of preview labels, but still decoded the barcode on every camera
frame. It now tracks the whole `选择顺号区域` session and only live-decodes while
that session is open. Outside selection, camera preview and PLC polling proceed
without barcode decoding. An accepted Modbus trigger snapshots the barcode
region and starts the existing asynchronous barcode inspection.

The existing sequence/print guard before engraving, bank-specific serial length,
engraving retry window, optional packaging OCR, combined verdict, logging and
PLC latch are preserved. Explicit evaluation and debug/manual inspection actions
still run when requested. A held PLC level cannot repeat a failed barcode
inspection on a later frame; a new cycle requires a confirmed low sample.

Run `scripts/test-app.sh 'Barcode+Sequence+Engraving'` for the actual app's guard
and combined-production tests. The tests count live decoder calls during idle,
open selection and closed selection, and verify triggered missing/invalid
barcodes complete exactly once as NG without starting engraving or retrying
later frames. They also cover bank recipes, engraving retry timing, packaging
delays/failures and settings changes during an inspection.

## 2026-12-23: Barcode+Sequence decodes on production triggers

The live barcode decoder was still running every frame after production
scheduling moved to Modbus. The production scheduler also required a decoded
preview label before accepting a trigger. `Barcode+Sequence` now polls Modbus
without decoding on ordinary production frames. An accepted trigger freezes
the current barcode/packaging images and settings, then the asynchronous worker
decodes that barcode and performs the enabled OCR checks. One combined result
enters the existing sequence, PLC output and production-log path.

Per-frame decoding is retained only while the `选择顺号区域` session is open.
The session is tracked explicitly, including the time before the input widget
receives focus. Explicit `评估`, `检测一次` and debug Modbus actions still perform
their requested inspections.

The trigger latch no longer depends on a preview barcode: missing barcodes,
invalid regions and decoder errors finish once as NG on the triggered image.
A held-high PLC register cannot submit another inspection after either OK or NG;
the existing trigger reader requires a successful low sample to rearm and keeps
the previous level on communication errors. It does not retry later camera
frames to find a barcode within the same trigger cycle.

Run `scripts/test-app.sh 'Barcode+Sequence'` for the scheduling/guard regressions.
The production tests count decoder invocations during idle/selection/triggered
states, exercise repeated simulated pulses and real-level latching, and verify
that failed images cannot silently defer or repeat a verdict. The approximately
9 ms per-frame barcode callback measured before this change included work that
is now conditional; it is not an unavoidable production-loop cost. The earlier
whole-app FPS measurements below describe the versions and workloads stated.

After rebuilding, a 25-second live-camera run used `MV-SUA131GC#0`, the saved
first profile, simulated Modbus and a temporary production-log directory. No
inspection triggers were submitted and no PLC outputs were written. Three
steady five-second samples measured 60.0 FPS at 84.6–85.0% process CPU (one
occupied core is 100%). The barcode callback averaged 0.385–0.398 ms per frame,
versus roughly 9 ms with continuous decoding. Script/image processing averaged
7.7–7.8 ms and main display upload 7.4 ms. These are idle-preview observations,
not a production throughput guarantee or a physical PLC acceptance test.

## 2026-11-23: worker-free OpenCV and live texture uploads

On the production i3-8100 host, the 1280×1024 synthetic transform probe at 60 FPS
used 161.4% process CPU with the installed four-worker pthread pool, versus
20.8% with its runtime limit set to one. Both produced pixel hash
`84125166443334067`. These clients already request one worker at startup, so
the four-worker result does not establish that their remaining CPU use comes
from that pool.

`scripts/build-opencv-lowcpu.sh` now builds an isolated OpenCV 4.2.0 core with
`Parallel framework: none`. This prevents native OpenCV parallel workers from
being started even if another library resets the thread count or execution
enters OpenCV on a different thread. It preserves Release/SIMD optimization and
does not replace the system installation or PaddleOCR's Python runtime. See
[BUILDING.md](BUILDING.md#client-opencv-without-a-worker-pool) for rebuilding.

`glxinfo -B` also reported **llvmpipe software rendering**, rather than hardware
acceleration. Texture upload and drawing therefore consume CPU independently
of OpenCV. All live camera and ROI textures use `GL_LINEAR` minification, which
samples level zero. Their unused per-frame `glGenerateMipmap` calls have been
removed from the shared Husk camera uploader and all five clients' ROI previews.
The input image pixels, vertical orientation, resolution, and OCR data are
unchanged. No frame-rate or PLC polling limit was added.

The camera/PLC-free texture probe measured the original upload at 39.3% CPU and
the same upload without mipmaps at 14.6%, both at 60 FPS. Texture readback matched
the flipped source byte for byte, with hash `7557149636557714341`. Reusing texture
storage measured 14.4%; this small extra saving did not justify additional
texture-state tracking. These are synthetic component measurements, not
whole-app production CPU promises. The older measurements below were taken on
a different workstation.

An application-level comparison then used the actual `Engraving+Compare` GUI,
its existing 1280×1024 virtual-camera fixture and a copy of its saved profiles.
It used simulated Modbus and temporary configuration/runtime/log directories;
no physical camera, PLC or production history was accessed. Each process warmed
up for six seconds, then `/proc` CPU was sampled for six seconds. One occupied
core equals 100%. The stable five-second phase report supplies FPS:

| Engraving+Compare virtual preview | CPU | FPS |
| --- | ---: | ---: |
| Original binary, installed core, default Mesa workers | 157.8% | 18.3 |
| No live mipmaps, installed core | 133.3% | 23.1 |
| No live mipmaps, worker-free core | 138.1% | 21.8 |
| No live mipmaps, worker-free core, one Mesa worker | 60.8% | 25.4 |

The small difference between the middle two runs is within this short test's
scheduling variation; rebuilding OpenCV alone did not fix the remaining CPU
use. The largest remaining gain came from Mesa's independent llvmpipe workers.
`LP_NUM_THREADS=2` measured 97.7%, while `LP_NUM_THREADS=1` measured 60.8–61.7%.
Disabling `mesa_glthread` explicitly made no material difference, so that
setting is left alone. OpenGL diagnostics reported that the current Xwayland
display is not DRI3-capable and uses llvmpipe despite the installed Intel GPU.

All five clients now default `LP_NUM_THREADS` to `1` before GLFW creates its
context, including direct binary launches. An explicitly supplied value is
preserved. This setting affects llvmpipe software rendering, not hardware GPU
rendering or the separate OCR server. There is no frame-rate cap or artificial
sleep. The virtual-preview result meets the requested CPU budget for that test;
it is not a 70–80% guarantee for every physical-camera/production workload.
The final rebuilt binary was retested with `LP_NUM_THREADS` absent from the
environment: its startup default selected one worker and measured **60.3% CPU
at 24.3 FPS**. All five binaries passed runtime/override checks, complete native
symbol resolution and real English/Chinese OCR requests after rebuilding.

```sh
scripts/profile-opencv-cpu.sh 60  # installed core versus isolated core, if built
scripts/profile-texture-cpu.sh   # hidden GL window; no camera, PLC or OCR
```

The texture probe needs an active display and GLFW/GLEW/OpenGL development
libraries. It waits for GPU/driver work with `glFinish` so queued commands are
included, and checks the uploaded base-level pixels. Its temporary window is
hidden. Whole-app CPU still depends on camera FPS, open preview panels, decoded
barcodes, active OCR requests, the display driver and concurrent clients. Use
the runtime phase reports and `/proc` sampler below to measure those workloads.

The high CPU measured on 2026-11-21 came primarily from OpenCV's native worker
pool. Restricting GHC to two capabilities alone had not fixed it. All five GUI
clients now call `OpenCV.setNumThreads 1` before camera/worker initialization.
They keep the GHC default `-N2`. There is no added frame-rate limit, camera delay
or change to production trigger polling, OCR acceptance rules or image pixels.

## Live barcode result

The running `Barcode+Sequence` client was closed gracefully and restarted with
the same saved camera/inspection configuration and production mode, after the
operator authorized the interruption. Measurements use Linux's convention that
one fully occupied logical core is 100%.

| Five-second sample | Before | After |
| --- | ---: | ---: |
| Total application CPU | 470.63% | 107.59% |
| Main thread | 79.18% | 98.99% |
| OpenCV configured threads | 16 | 1 |
| GHC capabilities | 2 | 2 |

Total CPU fell approximately **77%**. A later independent `/proc` sample was
90.59%; subsequent frame reports were around 82–92% CPU at 60 FPS. Before the
change, the fifteen newest native workers accounted for 378.65% CPU;
GHC worker/ticker threads together
accounted for only 2.8%. OpenCV's installed build reports the `pthreads` parallel
backend, so changing TBB settings would not control this pool.

After the change, two in-app five-second reports showed 33.3 and 47.0 FPS,
89.5% and 108.5% process CPU. Script/image processing averaged 19.5 and 18.6 ms
per frame, including barcode callbacks of 17.8 ms. Image upload averaged
1.9 and 1.7 ms, and FRP callback bindings 0.026 ms. GC used 0.104/4.486 and
0.088/5.447 CPU seconds (about 2.3% and 1.6% of process CPU).

These are short camera-preview samples under the current configuration, not a
full production throughput/PLC acceptance test. Frame rates are observations,
not targets or guarantees. `Engraving+Sequence` has the same native limit and
was rebuilt, but was not substituted for the running barcode client for a live
measurement. Its CPU use after the change still needs measurement against the
reported 700% baseline in its normal production configuration.

## Why the tutorial is cheaper

`CoordinateSystems` renders static textures. The production programs also
capture frames, convert colors, flip/crop images, upload camera textures and
interpret the Scheme processing script each frame. The engraving configuration
includes serial and motion callbacks, while the measured barcode configuration
executes the barcode callback. Those IO callbacks perform image processing even
though Yampa schedules them. Their native work must be distinguished from the
cost of evaluating the FRP network itself.

Two hardware-free probes support this distinction:

| Probe | Result |
| --- | --- |
| Engraving+Sequence idle FRP, 100,000 steps | 0.025767 ms CPU/step; equivalent to 0.155% CPU at 60 FPS |
| Barcode+Sequence idle FRP, 100,000 steps | 0.019845 ms CPU/step; equivalent to 0.119% CPU at 60 FPS |
| OpenCV synthetic pipeline at 30 FPS, default 16 threads | 73.77% CPU |
| Same pipeline, one thread | 6.59% CPU |
| Same pipeline, two threads | 9.66% CPU |

The FRP probe uses each application's actual `parseKeyInput >>> combineAll`
network and forces its returned action closures, but **does not execute IO
callbacks**. It uses idle controls and cannot characterize every event or the
camera, PLC and OCR work within those closures. Allocation/GC counters are also
reported; 100,000 unpaced steps are much more work than 60 steps in one second.

The native probe uses a synthetic 1280×1024 image and representative color
conversion, flip and crop operations. Output hashes matched across all three
thread settings. This establishes the pool overhead on this machine, not an
end-to-end application speedup. Results vary with hardware and scheduling.

## Repeatable diagnostics

Run these from the repository root. The first three commands do not initialize
a GUI, camera, PLC or production database:

```sh
scripts/test-rts-capabilities.sh
scripts/profile-frp-cpu.sh
scripts/profile-opencv-cpu.sh
```

The FRP probe compiles with Stack and uses locally configured SDK/library paths.
The native probe needs a C++ compiler and this installation's `opencv`
pkg-config package. To sample an already running application's threads:

```sh
python3 scripts/sample-app-cpu.py PID
```

This reads `/proc` for five seconds and does not attach a debugger. Restricted
`perf`/ptrace access on the production host was left unchanged.

After closing a client's existing instance, an operator can start a diagnostic
GUI run with its normal camera and PLC connections:

```sh
OCR_CPU_PROFILE=1 scripts/run-app.sh 'Engraving+Sequence'
```

Alternatively set `OCR_CPU_PROFILE` to `"1"` in that program's launcher
`environment` and launch normally to capture reports in the launcher's runtime
log. Remove the setting when finished. Reports contain FPS, whole-process CPU,
GC CPU seconds and average **wall time** per phase with call counts. Waits can
be included in wall time, so phase time is not a native CPU stack profile.
`script+vision` includes the named image callbacks; do not add those nested
times together. Some FRP evaluation can be deferred until a callback is forced.
With profiling disabled, wrappers execute their actions without reading clocks
or updating timing counters.

Runtime settings:

| Variable | Default | Accepted values |
| --- | --- | --- |
| `OCR_RTS_CAPABILITIES` (launch script) | `2` | `1`, `2` |
| `OCR_OPENCV_THREADS` (client startup) | `1` | integers `1` through `16`, or `auto` |
| `OCR_CPU_PROFILE` | disabled | `1` enables reporting |
| `LP_NUM_THREADS` | `1` | Mesa software-rendering workers; explicit settings preserved |

`auto` is intended for a controlled baseline comparison; it can restore the high
CPU use with the system core; a worker-free core always reports one thread.
The launch script supplies `GHCRTS=-N2` (or `-N1`) and adds `-T` when
profiling, overriding inherited RTS settings. Launching the binary directly
still gets its compiled `-N2` default, but explicit RTS arguments can override
that. GHC capabilities do not limit native pools or the separate PaddleOCR
service. A headless `--runtime-info` prints actual GHC/OpenCV settings and exits
without opening production hardware.
