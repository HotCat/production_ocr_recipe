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

## PLC trigger diagnostics and reconnect recovery

The station still reads holding register `0` for `77` and writes OK as `4=99`
or NG as `2=88` (zero-based Modbus addresses). It connects after camera/graphics
initialization so polling starts promptly. Failed TCP sessions are retried at
most once per second, with a 300 ms connection/reply timeout in this app.

A TCP EOF, incomplete reply, expired reply deadline or invalid response is a
communication failure, never a measured register value. Complete replies are
assembled across TCP packet boundaries and checked against the request. A PLC
exception is reported without inventing a LOW trigger sample. After a failed
read or reconnect, the last measured trigger level remains latched: another HIGH
cannot repeat a verdict until a successful LOW read rearms the next product.
Verdict writes are not automatically replayed after connection loss, since a
missing acknowledgement cannot establish whether the PLC already accepted it.

The launcher's process log now records:

- Modbus connection/retry, trigger changes, read errors/recovery and OK/NG
  acknowledgement or failure.
- Each received production edge, a rejection because the previous inspection
  is busy or no sequence range is selected, the frozen target/lag when queued,
  and the final verdict handler/result.

If an edge is rejected because no sequence range exists, select the starting
serial's numeric range first; changing the serial prefix/length clears the old
selection. A PLC HIGH held from the previous cycle must return LOW before a new
inspection. A visible camera/FPS counter alone does not establish PLC health.

On the affected production PC, both this station and `PackagingBack+Compare`
were configured for `192.168.0.68:4998`. While the comparator held its working
connection, the endpoint accepted and immediately closed additional TCP clients
without returning a Modbus reply. Closing that comparator allowed this station
to reconnect and read LOW immediately, without restarting it. Check duplicate
station endpoints and the controller/gateway's simultaneous-client setting if
this pattern returns. Different register mappings do not by themselves allow
two TCP connections to a single-client endpoint. Automatic reconnect cannot
overcome that controller limitation; simultaneous operation requires compatible
endpoint/client configuration or a shared connection gateway. Normal launches now
use the [shared Modbus relay](SHARED_MODBUS.md) automatically; close and relaunch
both stations to move their old direct connections behind it.

After deploying the recovery fix and releasing the conflicting connection,
the live test on 2026-12-24 completed the full trigger/OCR/verdict path. The log
showed register `0=77`, a queued inspection, an OCR reply, an acknowledged
`4=99` OK write and register `0=0` rearming. SQLite rows 33218–33220 recorded
three distinct serials at 14:49:15–14:49:21 (+08:00), all OK. This validates
the repaired single-client workflow; it does not establish concurrent access
to this controller by two independent applications.

Hardware-free validation (the tests never connect to the real PLC):

```sh
scripts/test-modbus-transport.sh
scripts/test-debug-modbus.sh 'Engraving+Sequence'
scripts/test-app.sh 'Engraving+Sequence'
```

The native transport test covers EOF, truncated/fragmented replies, invalid
identifiers/lengths/byte counts and timeout. The compiled application trigger
probe covers HIGH → disconnect → reconnect HIGH → exception → LOW → HIGH,
asserting that only the two legitimate rising edges are accepted.
