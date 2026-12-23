"""Loopback tests: assert FC03 and the exact requested wire address, no writes."""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import socket
import struct
import subprocess
import sys


def receive(connection, count):
    result = b''
    while len(result) < count:
        part = connection.recv(count - len(result))
        assert part, 'unexpected EOF'
        result += part
    return result


def check(probe, address, value, expected_exit):
    with socket.socket() as listener:
        listener.bind(('127.0.0.1', 0))
        listener.listen()
        listener.settimeout(5)

        def serve():
            with listener.accept()[0] as connection:
                connection.settimeout(5)
                for _ in range(3):
                    header = receive(connection, 7)
                    length = struct.unpack('>H', header[4:6])[0]
                    request = receive(connection, length - 1)
                    assert header[2:4] == b'\x00\x00' and header[6] == 3
                    assert request == struct.pack('>BHH', 3, address, 1), request.hex()
                    response = (bytes([0x83, 2]) if value is None else
                                struct.pack('>BBH', 3, 2, value))
                    connection.sendall(header[:4] + struct.pack('>H', len(response) + 1)
                                       + header[6:] + response)
                assert connection.recv(1) == b'', 'unexpected extra request/write'

        with ThreadPoolExecutor(max_workers=1) as pool:
            server = pool.submit(serve)
            result = subprocess.run([str(Path(probe).resolve()), '127.0.0.1',
                                     str(listener.getsockname()[1]), '3', str(address),
                                     '77', '3', '100'], text=True, capture_output=True,
                                    timeout=8)
            server.result(timeout=8)
        assert result.returncode == expected_exit, (result.stdout, result.stderr)
        if value == 77:
            assert 'matches=3/3 errors=0' in result.stdout, result.stdout
        elif value is None:
            assert 'matches=0/3 errors=3' in result.stdout, result.stdout
        else:
            assert 'matches=0/3 errors=0' in result.stdout, result.stdout


if __name__ == '__main__':
    for register, value, exit_code in [(10, 77, 0), (0, 77, 0), (10, 0, 1),
                                        (10, 99, 1), (10, None, 2)]:
        check(sys.argv[1], register, value, exit_code)
    print('PASS: register 10 and 0 receive 77; wrong values and illegal addresses fail; FC03 reads only')
