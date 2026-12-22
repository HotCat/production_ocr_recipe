# 包装盒背面文字比对

This app is an independent clone of `Engraving+Compare`, with separate camera,
Modbus environment variables, saved profiles/preset, runtime files and logs.
Its Chinese/English OCR uses the existing shared PP-OCRv6 medium GPU service.

From the repository root:

```sh
scripts/build-app.sh 'PackagingBack+Compare'
python3 scripts/add-packaging-back-compare.py
scripts/run-app.sh 'PackagingBack+Compare'
scripts/test-app.sh 'PackagingBack+Compare'
```

In the launcher select **包装盒背面文字比对**, configure its camera/PLC endpoint,
then calibrate **包装盒背面文字比对**, enter **预设文字**, click **评估**, and
**保存参数**. A normalized preset substring passes; whitespace is ignored and
`：` / `:` are equivalent. Evaluation does not affect PLC output or production
logs. **检测一次** and a PLC rising edge run production inspections with the
same OK/NG signaling and bounded OCR watchdog as the original comparison app.

The camera defaults to `MV-SUA131GC#0` through `PACKAGING_BACK_COMPARE_CAMERA`.
Profiles are saved in `~/ocrconfigs/packaging-back-compare/`, runtime files use
`/dev/shm/packaging-back-compare/`, and production history is stored in
`PackagingBack+Compare.sqlite3`. Both comparison apps may run at once using
distinct cameras. Each has its own launcher instance lock and runtime log.

See [the station guide](../../docs/PACKAGING_BACK_COMPARE.md) for complete
configuration paths, environment overrides, deployment and validation.
