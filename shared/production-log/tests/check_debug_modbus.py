"""Verify real compiled client I/O against loopback only; debug must use no socket."""
import os
from pathlib import Path
import socket
import struct
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor

probe, prefix = sys.argv[1:]
trigger_register, ok_register, ng_register = (10, 14, 12) if prefix == 'PACKAGING_BACK_COMPARE' else (0, 4, 2)
read_request = struct.pack('>BHH', 3, trigger_register, 1)
ok_request = struct.pack('>BHH', 6, ok_register, 99)
ng_request = struct.pack('>BHH', 6, ng_register, 88)
def receive(connection, count):
    data = b''
    while len(data) < count:
        part = connection.recv(count-len(data))
        assert part, 'unexpected EOF'
        data += part
    return data

for debug in ['1', '0']:
    with socket.socket() as listener:
        listener.bind(('127.0.0.1', 0))
        listener.listen()
        listener.settimeout(1 if debug == '1' else 8)
        env = dict(os.environ, OCR_DEBUG_MODE=debug, **{
            prefix+'_MODBUS_HOST':'127.0.0.1',
            prefix+'_MODBUS_PORT':str(listener.getsockname()[1]),
            prefix+'_MODBUS_SLAVE':'17'})
        def serve():
            with listener.accept()[0] as connection:
                connection.settimeout(5)
                samples = [(read_request, 77), (read_request, 'exception'),
                           (read_request, 0), (read_request, 'exception')] if prefix in {
                               'ENGRAVING_COMPARE', 'PACKAGING_BACK_COMPARE'} else []
                for expected, value in samples + [(read_request,77),
                                        (read_request,'exception'),
                                        (ok_request,None),
                                        (ng_request,'exception'),
                                        (read_request,0),
                                        (read_request,'exception')]:
                    header = receive(connection, 7)
                    length = struct.unpack('>H',header[4:6])[0]
                    payload = receive(connection, length-1)
                    assert header[6] == 17 and payload == expected, (header.hex(),payload.hex())
                    if value == 'exception':
                        # A controller-side NG register rejection must be
                        # visible in the production runtime log.
                        response = bytes([expected[0] | 0x80, 2])
                    else:
                        response = payload if value is None else bytes([3,2])+struct.pack('>H',value)
                    connection.sendall(header[:4]+struct.pack('>H',len(response)+1)+header[6:]+response)
        with ThreadPoolExecutor(max_workers=1) as pool:
            future = pool.submit(serve) if debug == '0' else None
            result = subprocess.run([str(Path(probe).resolve())],env=env,capture_output=True,text=True,timeout=20)
            assert result.returncode == 0, (result.stdout,result.stderr)
            if future:
                future.result(timeout=10)
                if prefix in {'BARCODE_SEQUENCE', 'DOUBLE_BARCODE', 'BARCODE_ENGRAVING',
                              'SEQUENCE', 'ENGRAVING_COMPARE', 'PACKAGING_BACK_COMPARE'}:
                    assert f'[Modbus] OK output acknowledged: holding register {ok_register} = 99' in result.stderr, (result.stdout, result.stderr)
                    assert f'[Modbus] ERROR writing NG output: holding register {ng_register} = 88' in result.stderr, (result.stdout, result.stderr)
                    assert 'result=2' in result.stderr, (result.stdout, result.stderr)
                    assert '2 Illegal Address' in result.stderr, (result.stdout, result.stderr)
            else:
                try:
                    connection,_ = listener.accept()
                except socket.timeout:
                    pass
                else:
                    connection.close()
                    raise AssertionError('debug mode connected to Modbus')
                assert result.stdout.count('模拟PLC输出 OK') == 1, result.stdout
                assert result.stdout.count('模拟PLC输出 NG') == 1, result.stdout
    print('PASS:',prefix, 'debug offline' if debug == '1' else 'production read/OK/NG unchanged')
