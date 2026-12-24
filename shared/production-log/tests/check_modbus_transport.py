"""Reject broken/foreign frames, preserve output on failure and bound reply waits."""
import socket
import struct
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor


def receive(connection, count):
    data = b''
    while len(data) < count:
        part = connection.recv(count - len(data))
        assert part, 'unexpected EOF'
        data += part
    return data


def check(probe, case):
    with socket.socket() as listener:
        listener.bind(('127.0.0.1', 0))
        listener.listen()
        listener.settimeout(5)

        def serve():
            with listener.accept()[0] as connection:
                connection.settimeout(3)
                request = receive(connection, 12)
                assert request[6:] == bytes([3, 3, 0, 0, 0, 1]), request.hex()
                reply = request[:4] + bytes([0, 5, 3, 3, 2, 0, 77])
                if case == 'eof':
                    return
                if case == 'short-header':
                    reply = reply[:3]
                if case == 'short-body':
                    reply = reply[:10]
                if case == 'wrong-id':
                    reply = b'\x7f\x7f' + reply[2:]
                if case == 'wrong-protocol':
                    reply = reply[:2] + b'\x00\x01' + reply[4:]
                if case == 'wrong-slave':
                    reply = reply[:6] + b'\x04' + reply[7:]
                if case == 'wrong-function':
                    reply = reply[:7] + b'\x04' + reply[8:]
                if case == 'wrong-count':
                    reply = reply[:8] + b'\x01' + reply[9:]
                if case == 'oversize':
                    reply = reply[:4] + b'\xff\xff' + reply[6:]
                if case == 'timeout':
                    time.sleep(0.35)
                    return
                if case == 'fragmented':
                    for byte in reply:
                        connection.sendall(bytes([byte]))
                        time.sleep(0.002)
                else:
                    connection.sendall(reply)

        with ThreadPoolExecutor(max_workers=1) as pool:
            server = pool.submit(serve)
            result = subprocess.run([probe, str(listener.getsockname()[1])],
                                    capture_output=True, text=True, timeout=3)
            server.result(timeout=5)
        expected = ('status=0 error=0 value=77 connected=1' if case == 'fragmented' else
                    'status=-1 error=1 value=12345 connected=0')
        assert result.returncode == 0 and expected in result.stdout, (case, result.stdout, result.stderr)
        print('PASS: Modbus transport', case)


if __name__ == '__main__':
    for case in ('eof', 'short-header', 'short-body', 'wrong-id', 'wrong-protocol',
                 'wrong-slave', 'wrong-function', 'wrong-count', 'oversize', 'timeout', 'fragmented'):
        check(sys.argv[1], case)
