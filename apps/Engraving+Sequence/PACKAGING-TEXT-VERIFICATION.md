# 包装盒文字比对 — 刻字 + 序列号

The inspector order is **包装盒文字比对 → 序列号识别**. Expanding the first
header opens the independent **包装盒预览**, matching the working
`Barcode+Sequence` inspector. Move/resize the window to select text; **ratio**
changes preview magnification, **scale** enlarges OCR input, and **offSet** moves
the source region. Enter the expected substring in **预设文字**. Matching ignores
whitespace and treats `：` and `:` as equivalent, preserving case and other
punctuation. An empty preset never passes.

**启用包装盒文字比对** defaults to off. **评估** runs packaging calibration,
even when disabled, without changing production counts, PLC registers or the
expected sequence. **检测一次** runs the complete production check after the
starting number and sequence range are configured. Real PLC input and debug
**触发modbus** use the same production scheduler.

Each accepted trigger owns its expected sequence, selected range, Reverse,
packaging enable state, preset and settings revision. Packaging OCR captures its
own image at the trigger. Engraving OCR retains the configured **motion-sense-lag**
and 0.5-second retry window, capturing a fresh engraving ROI on each attempt.
Only digits from engraving OCR participate in the selected sequence range, as
before; reversed selections and descending sequences remain supported.

OCR runs outside the UI/capture thread. A slow in-flight engraving request may
finish beyond the retry window, just as it did in the former synchronous path;
no additional retry starts after the window has expired. Only one production
cycle runs at a time, and held PLC input cannot repeat it. Manual one-shot pulses
may inspect an identical sequence again after the previous verdict.

OK is published only after engraving/sequence and enabled packaging verification
both finish and pass. Packaging mismatch, empty text/preset, invalid ROI or GPU
failure gives NG and never advances the sequence. Editing an enabled packaging
check, the sequence/range or Reverse during a scan rejects the cycle. A previous
manual evaluation cannot authorize production. The pending indicator is yellow;
all final PLC outputs, counts and SQLite records use the combined verdict once.

Packaging OCR explicitly uses `profile=chinese dispatch=gpu` (PP-OCRv6 medium,
service logical GPU:0). Engraving retains its `legacy_en` profile and configured
CPU/GPU/auto dispatch and angle-classification setting. The launcher's runtime
log prints the respective profile, dispatch and request duration. Each accepted
trigger reports whether packaging OCR was scheduled or skipped.

SQLite history records full timestamps, recognized engraving digits/raw text,
Reverse, packaging enable state, frozen preset, packaging detected text, final
OK/NG and the NG reason.

**保存参数** persists the packaging ROI, ratio, scale, offsets, preset and enable
state in `~/ocrconfigs/sequence3/packaging-text.cfg` when launched from the
launcher or `scripts/run-app.sh`. Toggling enable also saves immediately. This
configuration is separate from the other apps and the existing sequence profiles.

Validation from the repository root (no camera/physical PLC access):

```sh
scripts/build-app.sh Engraving+Sequence
scripts/test-app.sh Engraving+Sequence
# Also exercise existing engraving transport/preview against live PaddleOCR:
scripts/test-app.sh Engraving+Sequence --real
# Render inspector, exercise buttons/crop, and recognize a generated Chinese label:
sh apps/Engraving+Sequence/tests/run_packaging_preview_tests.sh --real
```

The regular OCR suite also runs timed production tests: lag/retry behavior,
nonblocking delayed packaging, mismatch/errors, disabled skip, stale manual
results, frozen settings/log data, Reverse/range edits, trigger latching, busy
rejection and unique single delivery.
