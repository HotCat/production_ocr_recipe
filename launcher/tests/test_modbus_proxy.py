"""Shared Modbus integration tests use loopback controllers only."""
import asyncio
from concurrent.futures import ThreadPoolExecutor
import logging
import os
from pathlib import Path
import signal
import socket
import struct
import tempfile
import threading
import time
import unittest
from unittest.mock import patch

from launcher.modbus_proxy import Controller, ensure_proxy, paths, run_application


def receive(connection, count):
    data = b''
    while len(data) < count:
        part = connection.recv(count - len(data))
        if not part:
            raise EOFError
        data += part
    return data


def request(connection, function=3, address=0, value=1, tid=1, unit=3):
    connection.sendall(struct.pack('>HHHBBHH', tid, 0, 6, unit, function, address, value))
    header = receive(connection, 7)
    length = struct.unpack('>H', header[4:6])[0]
    body = receive(connection, length - 1)
    if header[:2] != struct.pack('>H', tid) or header[6] != unit:
        raise AssertionError('crossed transaction/unit IDs')
    return body


class SingleClientController:
    def __init__(self):
        self.listener = socket.socket()
        self.listener.bind(('127.0.0.1', 0))
        self.listener.listen()
        self.listener.settimeout(.1)
        self.port = self.listener.getsockname()[1]
        self.stop = threading.Event()
        self.guard = threading.Lock()
        self.active = 0
        self.connections = 0
        self.rejected = 0
        self.requests = []
        self.drop_write = False
        self.registers = {}
        self.delay = .002
        self.jobs = []
        self.thread = threading.Thread(target=self.accept, daemon=True)
        self.thread.start()

    def accept(self):
        while not self.stop.is_set():
            try:
                conn, _ = self.listener.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            with self.guard:
                if self.active:
                    self.rejected += 1
                    conn.close()
                    continue
                self.active += 1
                self.connections += 1
            thread = threading.Thread(target=self.serve, args=(conn,), daemon=True)
            self.jobs.append(thread)
            thread.start()

    def serve(self, conn):
        try:
            with conn:
                conn.settimeout(.1)
                # Keep fragmented replies, without Nagle/delayed-ACK adding an
                # accidental ~40 ms per request to the configured PLC delay.
                conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                while not self.stop.is_set():
                    try:
                        header = receive(conn, 7)
                    except socket.timeout:
                        continue
                    length = struct.unpack('>H', header[4:6])[0]
                    body = receive(conn, length - 1)
                    function, address, value = struct.unpack('>BHH', body)
                    with self.guard:
                        self.requests.append((header[6], function, address, value))
                    if function == 6 and self.drop_write:
                        self.drop_write = False
                        return  # write applied, acknowledgement lost
                    time.sleep(self.delay)
                    if function == 3:
                        registers = [self.registers.get(address + i, 1000 * header[6] + address + i) for i in range(value)]
                        payload = bytes([3, value * 2]) + struct.pack('>' + 'H' * value, *registers)
                    else:
                        payload = body
                    reply = header[:4] + struct.pack('>H', len(payload) + 1) + header[6:] + payload
                    conn.sendall(reply[:3])
                    conn.sendall(reply[3:])
        except (EOFError, OSError):
            pass
        finally:
            with self.guard:
                self.active -= 1

    def close(self):
        self.stop.set()
        self.listener.close()
        self.thread.join(timeout=2)
        for job in self.jobs:
            job.join(timeout=2)


class ProxyIntegrationTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.directory = Path(self.tmp.name)
        self.controller = SingleClientController()
        self.pids = set()

    def tearDown(self):
        for pid in self.pids:
            try:
                os.kill(pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
        deadline = time.monotonic() + 3
        while time.monotonic() < deadline and list(self.directory.glob('*.json')):
            time.sleep(.02)
        self.controller.close()
        self.tmp.cleanup()

    def start(self):
        state = ensure_proxy('127.0.0.1', self.controller.port, self.directory)
        self.pids.add(state['pid'])
        return state

    def connect(self, state):
        client = socket.create_connection(('127.0.0.1', state['port']), timeout=2)
        self.addCleanup(client.close)
        return client

    def test_concurrent_start_and_two_stations_use_one_upstream_without_crossed_replies(self):
        with ThreadPoolExecutor(max_workers=4) as pool:
            states = list(pool.map(lambda _: self.start(), range(4)))
        self.assertEqual(len({state['pid'] for state in states}), 1)
        state = states[0]
        barrier = threading.Barrier(2)

        def station(base, unit):
            with socket.create_connection(('127.0.0.1', state['port']), timeout=2) as conn:
                barrier.wait(timeout=2)
                for _ in range(15):
                    # Both clients intentionally reuse transaction ID 1.
                    body = request(conn, address=base, value=2, unit=unit)
                    self.assertEqual(body, struct.pack('>BBHH', 3, 4, unit * 1000 + base, unit * 1000 + base + 1))
                self.assertEqual(request(conn, 6, base + 4, 99, unit=unit), struct.pack('>BHH', 6, base + 4, 99))
                self.assertEqual(request(conn, 6, base + 2, 88, unit=unit), struct.pack('>BHH', 6, base + 2, 88))

        with ThreadPoolExecutor(max_workers=2) as pool:
            jobs = [pool.submit(station, 0, 3), pool.submit(station, 10, 17)]
            for job in jobs:
                job.result(timeout=8)
        self.assertEqual(self.controller.connections, 1)
        self.assertEqual(self.controller.rejected, 0)
        self.assertCountEqual([frame for frame in self.controller.requests if frame[1] == 6],
                              [(3, 6, 4, 99), (3, 6, 2, 88), (17, 6, 14, 99), (17, 6, 12, 88)])
        self.assertEqual(len(self.controller.requests), 34)

    def test_lost_write_ack_is_never_replayed_and_next_read_recovers(self):
        state = self.start()
        client = self.connect(state)
        self.controller.drop_write = True
        self.assertEqual(request(client, 6, 14, 99), bytes([0x86, 0x0B]))
        time.sleep(1.1)
        self.assertEqual(request(client, address=10), struct.pack('>BBH', 3, 2, 3010))
        self.assertEqual([r for r in self.controller.requests if r[1] == 6], [(3, 6, 14, 99)])
        self.assertEqual(self.controller.connections, 2)

    def test_closing_one_client_does_not_disconnect_other_station(self):
        state = self.start()
        first, second = self.connect(state), self.connect(state)
        self.assertEqual(request(first), struct.pack('>BBH', 3, 2, 3000))
        self.assertEqual(request(second, address=10), struct.pack('>BBH', 3, 2, 3010))
        first.close()
        time.sleep(.05)
        self.assertEqual(request(second, address=10), struct.pack('>BBH', 3, 2, 3010))
        self.assertEqual(self.controller.connections, 1)

    def test_last_client_exit_does_not_delay_next_apps_first_read(self):
        state = self.start()
        first = self.connect(state)
        self.assertEqual(request(first), struct.pack('>BBH', 3, 2, 3000))
        first.close()
        deadline = time.monotonic() + .5
        while self.controller.active and time.monotonic() < deadline:
            time.sleep(.005)
        self.assertEqual(self.controller.active, 0)
        second = self.connect(state)
        self.assertEqual(request(second, address=10), struct.pack('>BBH', 3, 2, 3010))
        self.assertEqual(self.controller.connections, 2)

    def test_timeout_is_reported_and_late_reply_cannot_reach_next_request(self):
        state = self.start()
        client = self.connect(state)
        self.controller.delay = .45
        self.assertEqual(request(client), bytes([0x83, 0x0B]))
        self.controller.delay = .002
        time.sleep(1.1)
        self.assertEqual(request(client, address=10), struct.pack('>BBH', 3, 2, 3010))
        self.assertEqual(self.controller.connections, 2)

    def test_unsupported_request_does_not_reach_controller(self):
        client = self.connect(self.start())
        self.assertEqual(request(client, 16, 14, 99), bytes([0x90, 1]))
        self.assertEqual(request(client, value=0), bytes([0x83, 3]))
        self.assertEqual(self.controller.requests, [])


class QueueSafetyTests(unittest.IsolatedAsyncioTestCase):
    async def test_queue_timeout_never_closes_other_clients_connection_or_dispatches_write(self):
        controller = Controller('127.0.0.1', 1, logging.getLogger('test'), timeout=.02)
        await controller.lock.acquire()
        frame = struct.pack('>HHHBBHH', 1, 0, 6, 3, 6, 14, 99)
        reader = asyncio.StreamReader()
        with patch.object(controller, 'disconnect') as disconnect, patch.object(controller, 'exchange_locked') as exchange:
            result = await controller.exchange(frame, reader)
            self.assertEqual(result[7:], bytes([0x86, 6]))
            disconnect.assert_not_called()
            exchange.assert_not_called()
        controller.lock.release()

    async def test_disconnected_queued_client_never_dispatches_write(self):
        controller = Controller('127.0.0.1', 1, logging.getLogger('test'))
        reader = asyncio.StreamReader()
        reader.feed_eof()
        frame = struct.pack('>HHHBBHH', 1, 0, 6, 3, 6, 14, 99)
        with patch.object(controller, 'exchange_locked') as exchange:
            result = await controller.exchange(frame, reader)
            self.assertEqual(result[7:], bytes([0x86, 0x0B]))
            exchange.assert_not_called()


class RoutingTests(unittest.TestCase):
    def test_production_route_preserves_arguments_settings_and_unit_id(self):
        stations = [('Engraving+Sequence', 'SEQUENCE'),
                    ('PackagingBack+Compare', 'PACKAGING_BACK_COMPARE'),
                    ('Barcode+Sequence', 'BARCODE_SEQUENCE'),
                    ('Barcode+Sequence+Barcode', 'DOUBLE_BARCODE'),
                    ('Barcode+Sequence+Engraving', 'BARCODE_ENGRAVING')]
        for app, prefix in stations:
            env = {prefix + '_MODBUS_HOST': '192.168.0.68', prefix + '_MODBUS_PORT': '4998',
                   prefix + '_MODBUS_SLAVE': '3', 'HOME': '/tmp'}
            with self.subTest(app=app), patch.dict(os.environ, env, clear=True), patch('launcher.modbus_proxy.ensure_proxy', return_value={'port': 22222, 'pid': 123}) as ensure, patch('os.execvpe') as execute:
                run_application(app, ['./bin/Camera'])
                ensure.assert_called_once_with('192.168.0.68', 4998)
                forwarded = execute.call_args.args[2]
                self.assertEqual(forwarded[prefix + '_MODBUS_HOST'], '127.0.0.1')
                self.assertEqual(forwarded[prefix + '_MODBUS_PORT'], '22222')
                self.assertEqual(forwarded[prefix + '_MODBUS_SLAVE'], '3')

    def test_debug_headless_and_explicit_direct_mode_skip_proxy(self):
        for env, command in [({'OCR_DEBUG_MODE': '1'}, ['./bin/Camera']),
                             ({'OCR_MODBUS_SHARED': '0'}, ['./bin/Camera']),
                             ({}, ['./bin/Camera', '--runtime-info']),
                             ({}, ['./bin/Camera', '--ocr-image', 'label.png'])]:
            with self.subTest(env=env, command=command), patch.dict(os.environ, env, clear=True), patch('launcher.modbus_proxy.ensure_proxy') as ensure, patch('os.execvpe') as execute:
                run_application('Engraving+Sequence', command)
                ensure.assert_not_called()
                self.assertEqual(execute.call_args.args[:2], (command[0], command))


if __name__ == '__main__':
    unittest.main()
