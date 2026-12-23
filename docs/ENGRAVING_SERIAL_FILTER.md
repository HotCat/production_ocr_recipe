# 刻字 + 序列号：序列号格式过滤

In `Engraving+Sequence`, expand **序列号识别** and set:

- **序列号前缀**: default `HS`, case-sensitive ASCII letters/digits.
- **序列号总长度**: default `16`, including the prefix. The remaining characters
  must be decimal digits, so `HS` + 14 digits makes a 16-character serial.

For example, both `DN号:HS13268000872605` and
`HS13268000872605watwwwhsbankcomcn` extract exactly `HS13268000872605`.
OCR layout whitespace is ignored. Punctuation inside the numeric body,
substituted letters such as `O` for `0`, missing/wrong-case prefixes, short
numbers and extra trailing digits fail. A website after the complete number is
ignored, including unrelated digits later in that website. Multiple different
valid serials in one ROI fail as ambiguous; reduce the ROI to the intended label.

The same extractor is used by **评估**, **选择顺号区域**, and triggered production
OCR. Range selection displays the complete filtered serial, including `HS`.
Select only the numeric positions that must increment, such as the final six
digits. Their positions are then applied to that same filtered serial during
production. The existing continuity and Reverse rules still apply.

Changing either filter field clears the old sequence marker. Re-select the
numeric range before production; do not reuse positions from the old digits-only
display. A setting change during an inspection invalidates that product's
result. Invalid format returns NG on the first OCR reply, without the normal
0.5-second sequence-mismatch retry and without waiting for a pending packaging
OCR result. This uses the existing NG output, counter and SQLite logging path.
SQLite's serial-number field contains the full extracted serial, while detected
text retains the original OCR response and the reason identifies a format error.

Click **保存参数** to save both fields with the selected camera/ROI profile.
The profile is immediately committed to `~/ocrconfigs/sequence3/configN.scm`;
reopening the app and selecting that profile restores its prefix and length.
Scheme property names are `serial-number-prefix` and `serial-number-total-length`.
Older profiles without these properties use `HS` / `16` defaults.

Build and hardware-free checks, from the repository root:

```sh
scripts/build-app.sh 'Engraving+Sequence'
scripts/test-app.sh 'Engraving+Sequence'
scripts/test-debug-modbus.sh 'Engraving+Sequence'
```

Tests cover prefix/length/body errors, surrounding website text, ambiguity,
immediate NG without a retry or packaging wait, continuity/Reverse, settings
changes, real Scheme profile restoration, and the compiled OCR preview worker.
Restart the app to load the rebuilt executable, then validate its ROI and PLC
cycle with the physical production label.
