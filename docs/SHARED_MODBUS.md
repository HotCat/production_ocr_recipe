# Shared Modbus connection for production stations

The controller/gateway at `192.168.0.68:4998` was observed to close a second TCP
client immediately while the first client's session stayed operational. The
engraving-sequence station and back-of-box comparator must operate together,
using their separate register mappings through one controller connection.

`scripts/run-app.sh` now automatically starts/reuses a local Python relay for
each configured `(host, port)` pair. No launcher restart, configuration change,
additional Python package, system service installation or root access is needed.
Ubuntu 24.04's `/usr/bin/python3` supplies the standard-library implementation.
The existing launcher still owns app instance locks and receives the app's exit
code: the helper execs the Haskell binary in the same process.

```text
条码顺号              ─┐
双条码顺号            ─┤    local loopback      single upstream TCP session
条码和刻字顺号        ─┼── shared Modbus relay ── 192.168.0.68:4998
刻字顺号              ─┤
包装盒背面文字比对    ─┘
```

The configured physical IP/port stay in launcher `config.json`. Only the launched
child's environment is changed to the relay's loopback IP/port. Slave IDs are
preserved. Requests are handled serially, in arrival order, without cached reads.
Each upstream transaction gets its own ID and its response is restored to the
requesting client's original ID, even if multiple apps use identical IDs. Registers
are passed through verbatim:

| Station | Trigger | OK | NG |
|---|---|---|---|
| 条码顺号 | `0 = 77` | `4 = 99` | `2 = 88` |
| 双条码顺号 | `0 = 77` | `4 = 99` | `2 = 88` |
| 条码和刻字顺号 | `0 = 77` | `4 = 99` | `2 = 88` |
| 刻字顺号 | `0 = 77` | `4 = 99` | `2 = 88` |
| 包装盒背面文字比对 | `10 = 77` | `14 = 99` | `12 = 88` |

All three barcode applications use the same automatic relay when launched from
the launcher or `scripts/run-app.sh`, and their native Modbus modules track
shared-header changes so a rebuild includes the transport fix. Their inspection,
sequence and printed-text verification rules are unchanged. Barcode OK/NG write
acknowledgements and errors appear in their existing launcher process logs.
The installed launcher configurations for these apps use `192.168.0.68:4998`.

**Register ownership:** apps with the same slave ID and `0/4/2` mapping all see
the same trigger and write the same output registers if run simultaneously.
The relay serializes these transactions; it does not allocate separate PLC
inspection channels or combine independent app verdicts. Use the appropriate
barcode workflow for the station. Independent simultaneous inspections need
distinct PLC register/slave assignments defined by the PLC program.

Only FC03 holding-register reads and FC06 single-register writes are supported.
Other functions receive an illegal-function exception. Headers, lengths, slave
IDs, read byte counts and write acknowledgements are validated. TCP fragmentation
is handled normally. There is one upstream operation in flight. The total queue
and upstream deadline is 200 ms; a controller failure returns Modbus gateway
exception `0B`, an unavailable gateway in the retry window returns `0A`, and an
expired queue wait returns busy `06`. The relay reconnects for a later request
at most once per second. No failed transaction is automatically replayed. In
particular, a lost write acknowledgement must never cause a second OK/NG write.
An incomplete inspection or failed output still needs operator attention.

The service binds only to `127.0.0.1`. An exclusive per-user/per-endpoint kernel
lock prevents duplicate daemons. Endpoint information and rotating diagnostic
logs are under `~/.local/state/production-ocr-modbus/` (or
`$XDG_STATE_HOME/production-ocr-modbus/`). The process survives launcher restarts
and closing either app. With no app connected, it immediately releases its
upstream socket while retaining a stable local listener for subsequent launches.
Closing the final application therefore makes the PLC available to maintenance
software. A daemon crash requires relaunching clients to discover a new listener.

Offline debug mode (`OCR_DEBUG_MODE=1`) and headless options (`--runtime-info`,
`--ocr-image`, `--help`) bypass relay startup entirely. For intentional direct
maintenance launches, use `OCR_MODBUS_SHARED=0 scripts/run-app.sh APP`; a direct
client competes with the relay on a single-client controller. Launching
`bin/Camera` directly also bypasses the relay. Do not mix direct and relayed
clients on this controller. Separate Unix accounts or PCs also need a shared
network gateway rather than independent per-user relays.

## Deployment and verification

Close any station still using a direct connection before its first restart
after this update, so the old direct TCP connection is released. Launch the
required stations normally, set their inspection
parameters, and check their process logs for the same `[Modbus shared]` local
port/service PID. `ss -tnp` should show one upstream connection owned by Python,
with each Camera process connected locally. After this check, send a normal
product trigger for each station and verify the correct PLC output and SQLite
production row. The relay does not generate triggers or change application
verdict logic.

Hardware-free checks:

```sh
/usr/bin/python3 -m unittest launcher.tests.test_modbus_proxy -v
scripts/test-modbus-transport.sh
scripts/test-debug-modbus.sh
scripts/test-rts-capabilities.sh
```

Tests include simultaneous service startup, two clients with colliding IDs and
different slave IDs, exact register isolation, closing one app while the other
continues, lost acknowledgements without write replay, timeout/late-reply
isolation, queued-write expiry/disconnection, and five actual compiled Haskell
clients (three barcode workflows plus engraving sequence and back-of-box
comparison) running concurrently through the relay against a single-client mock
PLC. The fixture runs with distinct test-only slave IDs and with all clients on
slave `3`, verifying each request/reply and exact trigger/OK/NG mapping without
altering production settings.

## Live acceptance, 2026-12-24

With both apps running behind the same relay PID, the PC had exactly one
upstream TCP connection to `192.168.0.68:4998`. User-generated production
triggers produced these verified results (+08:00):

- 刻字顺号: SQLite row `33221` at `15:03:22.869597755`, serial
  `HS13268000873956`, OK; the PLC acknowledged register `4=99`.
- 包装盒背面文字比对: SQLite row `136` at `15:03:31.016184462`, detected
  text `y(企业`, OK; the PLC acknowledged register `14=99`.

Both trigger readers observed LOW again. These live triggers were sequential
while both apps remained open and polling. Simultaneous request isolation and
both OK/NG register mappings were verified by the concurrent compiled-client
loopback test. The live test exercised OK outputs; it did not inject an NG item.
