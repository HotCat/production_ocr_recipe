# 包装盒文字比对 — 条码 + 序列号 + 刻字

The inspector order is **包装盒文字比对 → 序列号识别 → 条码识别**.
Expanding **包装盒文字比对** opens its own movable/resizable **包装盒预览**.
The controls and crop behavior match `Barcode+Sequence`: **ratio** adjusts
preview magnification, **scale** enlarges OCR input, and **offSet** moves the
source region. **预设文字** must be a substring of recognized packaging text;
whitespace is ignored and `：` / `:` are equivalent. Case and other punctuation
remain significant. Empty preset/text is NG.

**启用包装盒文字比对** defaults to off. **评估** runs packaging calibration,
even when disabled, without changing production counts, sequence or PLC output.
**检测一次** runs the full production check, just like debug **触发modbus** or
a real PLC trigger. First set the barcode starting number and sequence range.

Each accepted trigger owns one barcode snapshot and optional packaging-text
snapshot, frozen settings and a unique completion ID. Barcode decoding and the
enabled printed-text substring guard must pass, and the selected barcode sequence
range must be continuous. Only then does engraving OCR begin on the current
engraving ROI. It preserves the existing 0.5-second retry window, taking a fresh
frame for each retry; an in-flight OCR request may finish beyond that window.

Engraving OCR retains the bank recipe: filter non-alphanumeric characters, take
the final configured N characters, and compare them to the entire decoded
barcode. **平安银行** uses 16 and **郑州银行** uses 12. Additional entries in
`src/BankRecipes.hs` supply their own lengths. Reverse continues to control
sequence direction under **条码识别**.

Packaging OCR runs alongside the primary inspection. OK is published only when
the barcode, sequence, engraving, and enabled packaging check have all passed.
A mismatch, empty text, invalid ROI or OCR failure produces NG and prevents
sequence advancement. The UI stays responsive and shows yellow while pending.
One final completion produces one PLC verdict, counter update and SQLite record.
A prior manual evaluation cannot authorize a production result. Editing the bank,
sequence/range, Reverse, barcode guard or enabled packaging settings during an
inspection rejects that cycle. Held PLC input does not repeatedly scan the same
label; manual pulses can repeat a label after completion.

Packaging requests use `profile=chinese dispatch=gpu`, PP-OCRv6 medium on the
service's logical GPU:0. Barcode printed text and engraving retain `legacy_en`
and the app's existing JSON dispatch/angle settings. The launcher's runtime log
prints the profile, dispatch and timing. Accepted triggers explicitly report
whether packaging OCR was scheduled or skipped.

SQLite history includes full timestamps, full decoded barcode, recognized
engraving serial/raw text, bank name/index/length, barcode printed guard,
Reverse, packaging enable state, preset, recognized text, OK/NG and NG reason.
All settings/results in the record belong to the current production cycle.

**保存参数** stores the packaging ROI, ratio, scale, offsets, preset and enable
state in `~/ocrconfigs/sequence2/packaging-text.cfg` when started via the launcher
or `scripts/run-app.sh`. Enable toggles save immediately. This is independent of
the other apps and existing sequence/bank parameter profiles.

Validation from the repository root (no camera/physical PLC access):

```sh
scripts/build-app.sh Barcode+Sequence+Engraving
scripts/test-app.sh Barcode+Sequence+Engraving
# Also exercise real ZBar and the existing shared PaddleOCR printed guard:
scripts/test-app.sh Barcode+Sequence+Engraving --real
# Render/calibrate preview and recognize a generated Chinese label on the GPU:
sh apps/Barcode+Sequence+Engraving/tests/run_packaging_preview_tests.sh --real
```

The regular suite includes the combined production scheduler regression:
delayed packaging prevents early OK, barcode/sequence rejection skips engraving,
bank-specific tails remain enforced, fresh engraving retries stop at the window,
errors and settings changes fail closed, disabled packaging skips inference,
and busy/repeated/held triggers retain single-cycle ownership.
