"""Exercise the real engraving trigger reader and latch across TCP disconnects."""
import os
import socket
import struct
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor


def receive(connection, count):
    data = b''
    while len(data) < count:
        part = connection.recv(count - len(data))
        assert part, 'unexpected EOF'
        data += part
    return data


with socket.socket() as listener:
    listener.bind(('127.0.0.1', 0))
    listener.listen()
    listener.settimeout(8)

    def request(connection, value):
        frame = receive(connection, 12)
        assert frame[6:] == bytes([17, 3, 0, 0, 0, 1]), frame.hex()
        if value is None:
            return  # EOF with no reply: previously reported success/garbage.
        payload = bytes([0x83, 2]) if value == 'exception' else struct.pack('>BBH', 3, 2, value)
        reply = frame[:4] + struct.pack('>H', len(payload) + 1) + frame[6:7] + payload
        # Deliberately fragment both MBAP and register bytes.
        for byte in reply:
            connection.sendall(bytes([byte]))

    def serve():
        with listener.accept()[0] as connection:
            connection.settimeout(5)
            request(connection, 77)
            request(connection, None)
        with listener.accept()[0] as connection:
            connection.settimeout(5)
            for value in (77, 'exception', 0, 77):
                request(connection, value)
            assert connection.recv(1) == b'', 'unexpected write or extra request'

    env = dict(os.environ, OCR_DEBUG_MODE='0', SEQUENCE_MODBUS_HOST='127.0.0.1',
               SEQUENCE_MODBUS_PORT=str(listener.getsockname()[1]), SEQUENCE_MODBUS_SLAVE='17')
    with ThreadPoolExecutor(max_workers=1) as pool:
        server = pool.submit(serve)
        result = subprocess.run([sys.argv[1], '--reconnect'], env=env, capture_output=True,
                                text=True, timeout=12)
        assert result.returncode == 0, (result.stdout, result.stderr)
        server.result(timeout=10)
    assert 'ERROR reading trigger' in result.stderr, result.stderr
    assert '(read recovered)' in result.stderr, result.stderr
    print(result.stdout.strip())
