# 包装盒文字比对 — 双条码 + 序列号

Open **参数设置 → 包装盒文字比对** to open the independent **包装盒预览**.
Move/resize the preview to select text. The controls and crop behavior match
`Barcode+Sequence`: **ratio** changes preview magnification, **scale** enlarges
OCR input, **offSet** moves the source region, and **预设文字** sets the expected
substring. Whitespace is ignored and `：` / `:` are equivalent; case and other
punctuation remain significant.

**启用包装盒文字比对** defaults to off. **评估** runs text calibration even
when disabled, without changing counts, sequence or PLC registers. **检测一次**
runs the complete production inspection; first configure the starting sequence
and its selected range. The debug **触发modbus** button and real PLC triggers use
the same combined inspection.

A production cycle captures both barcode ROIs and the packaging-text ROI from
the same camera frame. Both full decoded barcodes must match verbatim, their
independent printed-text guards must pass when enabled, and the product's
selected sequence must be continuous. When packaging-text verification is
also enabled, its preset substring check must pass before OK is published.
Mismatch, empty preset/text, invalid text ROI or GPU failure produces NG and
never advances the sequence. A pending result displays yellow. Only one
production inspection runs at a time; held PLC input does not repeatedly scan
the same label. Manual pulses can inspect an identical label again.

Each cycle owns a unique completion ID, settings and result; previous manual
evaluations cannot authorize production. Packaging settings changes during an
enabled inspection fail closed. Editing the ROI/preset while disabled does not
change barcode-only production. Existing product and packaging barcode printed
text guards remain independent. There is still only one **Reverse** control,
under the product barcode, controlling sequence direction.

Packaging-text requests use **profile=chinese dispatch=gpu** (PP-OCRv6 medium),
independently of the barcode clients' configured dispatch. The service's GPU
worker uses its configured logical GPU:0. Request timing is printed in the
launcher's runtime log. Each accepted production trigger explicitly reports
whether packaging OCR was scheduled or skipped.

SQLite history includes both decoded barcodes, independent printed guards,
Reverse, packaging-text enable state, frozen preset, detected text, final OK/NG
and the failure reason.

**保存参数** stores the text ROI, ratio, scale, offsets, preset and enable state
in `~/ocrconfigs/doublebarcode/packaging-text.cfg` when launched through the
launcher or `scripts/run-app.sh`. Toggling enable also saves immediately. The
file is independent of the single-barcode app and its existing sequence profiles.

Validation from the repository root (tests do not open a camera or write PLC):

```sh
scripts/build-app.sh Barcode+Sequence+Barcode
scripts/test-app.sh Barcode+Sequence+Barcode
sh apps/Barcode+Sequence+Barcode/tests/run_packaging_preview_tests.sh
# Optional generated Chinese label against the running GPU service:
sh apps/Barcode+Sequence+Barcode/tests/run_packaging_preview_tests.sh --real
```

The normal barcode suite includes the combined production regression tests:
delayed text cannot publish early, text mismatch fails NG, disabled text skips
OCR, both guards and full barcode equality remain enforced, exceptions fail
closed, and repeated/held triggers produce one owned completion per cycle.
