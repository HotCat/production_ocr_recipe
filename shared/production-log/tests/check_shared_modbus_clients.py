"""Run concurrent compiled application Modbus clients through the real relay."""
import argparse
from collections import Counter
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[3]))
from launcher.modbus_proxy import ensure_proxy, paths
from launcher.tests.test_modbus_proxy import SingleClientController


parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--client", nargs=2, action="append", required=True, metavar=("PREFIX", "BINARY"))
parser.add_argument("--same-slave", action="store_true")
args = parser.parse_args()
clients = args.client
controller = SingleClientController()
controller.registers = {0: 77, 10: 77}
children = []
state = None
try:
    with tempfile.TemporaryDirectory(prefix='shared-native-modbus-') as directory:
        state = ensure_proxy('127.0.0.1', controller.port, Path(directory))
        gate = Path(directory) / 'start-clients'
        expected_writes = []
        expected_reads = []
        for index, (prefix, binary) in enumerate(clients):
            unit = 3 if args.same_slave else 3 + index
            base = 10 if prefix == 'PACKAGING_BACK_COMPARE' else 0
            expected_writes.extend([(unit, 6, base + 2, 88), (unit, 6, base + 4, 99)])
            expected_reads.extend([(unit, 3, base, 1)] * 10)
            env = dict(os.environ, OCR_DEBUG_MODE='0', MODBUS_PROBE_START_FILE=str(gate), **{
                prefix + '_MODBUS_HOST': '127.0.0.1',
                prefix + '_MODBUS_PORT': str(state['port']),
                prefix + '_MODBUS_SLAVE': str(unit)})
            children.append(subprocess.Popen([binary, '--shared-controller'], env=env,
                            text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE))
        logfile = paths(Path(directory), '127.0.0.1', controller.port)[2]
        deadline = time.monotonic() + 10
        while f'clients={len(clients)}' not in logfile.read_text():
            assert time.monotonic() < deadline, ('clients did not all connect', logfile.read_text())
            assert all(child.poll() is None for child in children), 'client failed before ready barrier'
            time.sleep(.01)
        gate.touch()
        for child in children:
            output, errors = child.communicate(timeout=10)
            assert child.returncode == 0, (output, errors, logfile.read_text())
            assert 'PASS: shared controller trigger/OK/NG' in output, (output, errors)
        assert controller.connections == 1 and controller.rejected == 0, (controller.connections, controller.rejected)
        assert len(controller.requests) == 12 * len(clients), controller.requests
        assert sorted(frame for frame in controller.requests if frame[1] == 6) == sorted(expected_writes), controller.requests
        reads = [frame for frame in controller.requests if frame[1] == 3]
        assert Counter(reads) == Counter(expected_reads), reads
        mode = 'shared slave 3' if args.same_slave else 'distinct slave IDs'
        print(f'PASS: {len(clients)} actual Haskell clients share one TCP connection ({mode}); transaction/unit IDs and exact trigger/OK/NG register mappings are preserved')
        os.kill(state['pid'], signal.SIGTERM)
        deadline = time.monotonic() + 3
        while list(Path(directory).glob('*.json')) and time.monotonic() < deadline:
            time.sleep(.02)
        state = None
finally:
    for child in children:
        if child.poll() is None:
            child.kill()
        child.wait(timeout=3)
    if state:
        try:
            os.kill(state['pid'], signal.SIGTERM)
        except ProcessLookupError:
            pass
    controller.close()
