# Barcode and printed-text verification

Open **条码识别** and enable **校验印字与条码一致** to check the vendor's printed
text against the value actually decoded from the barcode. The existing barcode
selection must contain both the complete barcode and its corresponding printed
text. Keep the text large enough to read and exclude unrelated label text.

The guard defaults to **off**. With it off, inspection keeps the existing barcode
continuity check and does not contact PaddleOCR. With it on, a label must pass
both the printed-text substring check and the existing selected continuity
range. A printed-text mismatch, missing text, or OCR/service failure sends NG,
increments the NG count, and does **not** advance the expected sequence. Matching
text alone does not bypass the continuity check.

The complete decoded barcode must appear as a substring of the OCR text.
Extra text before or after it is allowed: barcode `123456` passes with OCR text
`Vendor X123456Y Lot 42`. OCR whitespace is ignored; case, punctuation and leading
zeros are preserved. An OCR result containing only part of the decoded barcode
still fails. No fuzzy comparison or character substitution is performed.

Use **保存参数** to save the checkbox in the selected parameter profile. Normal
shutdown copies the runtime profiles back to `~/ocrconfigs/sequence`, as before.
The three existing profiles were initialized with the guard off; previous copies
are retained as `configN.scm.before-printed-text-guard` beside those profiles.
The full camera image continues to be displayed; the recognition workers receive
the selected label image.

## Packaging preset text (包装盒文字比对)

Open **参数设置 → 包装盒文字比对** to open **包装盒预览**, the same visual
calibration surface used by `Engraving+Compare`. Move and resize that window
over the camera text to select its independent ROI. **ratio** controls preview
magnification, **scale** enlarges the OCR input, and **offSet** moves the source
region. The displayed pixels are the pixels used for OCR, including at ratio > 1.

Enter **预设文字**, then click **评估** to inspect the text without changing
production counts or writing PLC registers. This also works while the extra
guard is disabled. **启用包装盒文字比对** defaults to off; enable it after
calibration to require the recognized packaging text to contain the preset
(ignoring whitespace and treating `：` and `:` as equivalent).

**检测一次** runs the complete barcode/continuity inspection and the enabled
packaging guard, just like a PLC production trigger. Set the starting sequence
first. A failed packaging check produces NG and prevents sequence advancement.
The guard, preset, detected text and failure reason are included in production
history. A held PLC trigger does not repeatedly launch packaging OCR, and a
production cycle owns its result until its final verdict.

Each trigger now creates one combined inspection with a unique ID. Barcode
recognition and enabled packaging OCR run together; no result is published to
the production verdict until both have completed. The result contains the
packaging enable state, preset and recognized text for that product. An old
evaluation result cannot authorize production. Changes to the packaging
settings during a cycle reject that cycle, including disabling the guard while
its OCR is running. The result indicator is yellow while waiting.

The console explicitly prints either **包装盒文字比对开启：已调度GPU OCR** or
**包装盒文字比对关闭：跳过包装盒OCR** for each accepted trigger. Check
**启用包装盒文字比对** to include it in production; expanding the header alone
does not enable the guard. Toggling that checkbox saves its state immediately.

**保存参数** also saves the new window geometry, ratio, scale, offset, preset
and enable state to `~/ocrconfigs/sequence/packaging-text.cfg`. Reopen the app
through the launcher or `scripts/run-app.sh` to restore them. This is a separate
per-app text configuration; it does not replace the existing sequence profiles.

This check requests the Chinese PP-OCRv6 medium profile on the GPU worker,
independently of the barcode client's CPU/GPU dispatch setting. The launcher's
runtime log reports `profile=chinese dispatch=gpu` and the request duration.

The rendering/crop regression test does not open a camera or connect to a PLC:

```sh
cd apps/Barcode+Sequence
tests/run_packaging_preview_tests.sh
# Also exercise the live GPU OCR service on a generated Chinese label:
tests/run_packaging_preview_tests.sh --real
# Simulated trigger, combined verdict, delayed OCR, NG and held-trigger tests:
tests/run_barcode_production_tests.sh
```

## Log window

`procBarcode` now returns a complete diagnostic on its corresponding `TChan
String` for every submitted evaluation/batch image, preserving barcode data and
recording the setting used for that request. It survives OCR failures and reports
the failure instead of converting error text into a serial number. Examples:

```text
[印字校验关闭] BARCODE ONLY 条码="123456"；仅解码条码；未校验印字
[印字校验开启] MATCH 条码="123456" 印字="123456"；印字中包含条码内容
[印字校验开启] NG/MISMATCH 条码="123456" 印字="654321"；印字中未找到条码内容
[印字校验开启] NG/NO TEXT 条码="123456" 印字=""；未识别到印字
[印字校验开启] NG/OCR ERROR 条码="123456" 印字=""；<service error>
```

Setting changes also appear in the barcode log. A PLC inspection logs its guard
result and then its final continuity outcome. Evaluation/batch messages are
informational and do not independently operate the PLC.

## Runtime behavior

The production PLC trigger still uses register 0 value 77; OK writes register 4
value 99 and NG writes register 2 value 88. The launcher runtime log now prints
`[Modbus] NG output acknowledged: holding register 2 = 88` after a successful
Modbus response, or an `[Modbus] ERROR writing NG output ...` line with the
controller/library error. An acknowledgment confirms the Modbus server accepted
the register write; it does **not** prove the PLC ladder logic saw the expected
register mapping or that the conveyor physically stopped. If the error line
appears, check the PLC address/value, slave ID, connection and register access.
If the acknowledgment appears but the conveyor continues, check the PLC logic,
interlocks and conveyor stop conditions against holding register 2 = 88. Before
this diagnostic was added, write results were ignored; the register-write
exception check also used the coil function code, so PLC exception responses
could be missed. That protocol check is corrected now.

Capture and the raw selection preview remain responsive while a background task
checks a triggered label. At most one
production inspection is in flight. Holding the same trigger/label does not
continuously repeat OCR; releasing the trigger, changing the decoded label, or
losing and reacquiring the label rearms inspection. Keep a product available for
inspection and wait for its PLC response before moving on to the next product.

The old time-based debounce was replaced by completion-event detection, so a
fast completed mismatch is not dropped behind an earlier result. A result from
an obsolete checkbox setting is discarded and the current label is inspected
again. The continuity gate also refuses an unguarded result if the guard has
since been enabled.

PaddleOCR uses the existing `PADDLEOCR_ENDPOINT` and `PADDLEOCR_TIMEOUT_MS`
settings. This program's tasks have independent REQ sockets; the shared service
still serializes all inference through one PaddleOCR pipeline. Requests are not
automatically retried following an OCR failure.

## Source/API changes

- `barcodeRecog :: Mat ... -> IO String` retains its signature and honors the
  current guard. It returns the decoded value on acceptance or `"ng"` on rejection.
- `decodeBarcode` supplies raw ZBar data for live range selection; it is not the
  production acceptance decision. Native response buffers are owned per call,
  so concurrent workers do not share a mutable C++ result string.
- `inspectBarcode` returns a `BarcodeResult` with separate verdict, decoded text,
  printed text, setting and diagnostic. `BarcodeGuard.hs` defines the comparison
  and continuity decisions. The PLC path uses these typed results rather than
  parsing human-readable diagnostic messages as barcode values.
- `procBarcode` retains its two-channel signature and snapshots the current
  setting when starting each queued request. The checkbox and profile changes
  update the shared policy atomically.

## Checks without camera or PLC

```sh
# Only decode the barcode:
./bin/Camera --barcode-image /path/to/label.png
# Require its printed text to match:
./bin/Camera --barcode-image /path/to/label.png --guard
```

These commands print the diagnostic and exit nonzero on rejection. They do not
open the GUI, initialize a camera, or connect to the PLC. `--guard` is explicit
for this command; it does not read saved GUI profile settings. It checks label
agreement only, because it has no configured production continuity state.

The regression suite checks substring comparison, continuity gating, rapid result
events, mode changes, detailed TChan messages, worker recovery, bounded background
inspection, trigger latching, actual ZBar decoding, and actual PaddleOCR output:

```sh
# Tests with a simulated OCR peer; Python needs cv2, numpy and pyzmq:
tests/run_barcode_guard_tests.sh
# Also test actual OCR using the configured service:
tests/run_barcode_guard_tests.sh --real
```

The label fixtures include a barcode decoding to `123456` with correct printed
`123456`, wrong printed `654321`, missing text, no barcode and multiple barcodes.
Real OCR accepted the matching label and rejected the vendor misprint and missing
text. The physical camera/PLC production cycle was not exercised by these tests.
