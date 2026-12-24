"""One serialized upstream Modbus/TCP connection per controller and Unix user.

Only FC03 reads and FC06 writes used by the production clients are accepted.
A request is forwarded at most once, including when a write acknowledgement is
lost. Downstream transaction IDs and unit IDs remain isolated per request.
"""
from __future__ import annotations

import argparse
import asyncio
import fcntl
import hashlib
import ipaddress
import json
import logging
from logging.handlers import RotatingFileHandler
import os
from pathlib import Path
import signal
import struct
import subprocess
import sys
import tempfile
import threading
import time

VERSION = 1
PREFIXES = {
    "Barcode+Sequence": "BARCODE_SEQUENCE",
    "Barcode+Sequence+Barcode": "DOUBLE_BARCODE",
    "Barcode+Sequence+Engraving": "BARCODE_ENGRAVING",
    "Engraving+Sequence": "SEQUENCE",
    "Engraving+Compare": "ENGRAVING_COMPARE",
    "PackagingBack+Compare": "PACKAGING_BACK_COMPARE",
}


def state_directory() -> Path:
    override = os.environ.get("OCR_MODBUS_PROXY_STATE_DIR")
    return Path(override).expanduser() if override else Path(
        os.environ.get("XDG_STATE_HOME", str(Path.home() / ".local/state"))) / "production-ocr-modbus"


def paths(directory: Path, host: str, port: int):
    key = hashlib.sha256(f"{host}:{port}".encode("ascii")).hexdigest()
    return tuple(directory / (key + suffix) for suffix in (".lock", ".json", ".log"))


def ensure_proxy(host: str, port: int, directory: Path | None = None) -> dict:
    host = str(ipaddress.IPv4Address(host))
    if not 1 <= port <= 65535:
        raise ValueError("Modbus port must be between 1 and 65535")
    directory = (directory or state_directory()).resolve()
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    if directory.stat().st_uid != os.getuid():
        raise PermissionError("Modbus state directory must belong to this user")
    directory.chmod(0o700)
    lock, record, log = paths(directory, host, port)
    deadline = time.monotonic() + 8
    child = None
    while time.monotonic() < deadline:
        descriptor = os.open(lock, os.O_RDWR | os.O_CREAT, 0o600)
        try:
            try:
                fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                try:
                    current = json.loads(record.read_text(encoding="utf-8"))
                    if (current["version"], current["host"], current["upstream_port"]) != (VERSION, host, port):
                        raise RuntimeError("Incompatible shared Modbus service; close its clients before upgrading")
                    os.kill(current["pid"], 0)
                    return current
                except (FileNotFoundError, ProcessLookupError, KeyError, ValueError):
                    pass
            else:
                record.unlink(missing_ok=True)
                child = subprocess.Popen(
                    [sys.executable, str(Path(__file__).resolve()), "--serve", host, str(port),
                     "--state-dir", str(directory), "--lock-fd", str(descriptor)],
                    stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                    start_new_session=True, close_fds=True, pass_fds=(descriptor,))
                threading.Thread(target=child.wait, daemon=True, name="modbus-service-reaper").start()
                # Closing our copy retains the child's inherited flock. The
                # daemon must never inherit a launcher's per-application lock.
                while time.monotonic() < deadline:
                    if child.poll() is not None:
                        raise RuntimeError(f"Shared Modbus service failed to start; inspect {log}")
                    try:
                        current = json.loads(record.read_text(encoding="utf-8"))
                        if current["pid"] == child.pid:
                            return current
                    except (FileNotFoundError, KeyError, ValueError):
                        pass
                    time.sleep(0.02)
                raise TimeoutError(f"Shared Modbus startup timed out; inspect {log}")
        finally:
            os.close(descriptor)
        time.sleep(0.02)
    raise TimeoutError(f"Shared Modbus service unavailable; inspect {log}")


def exception_reply(request: bytes, code: int) -> bytes:
    return request[:4] + struct.pack(">HBB", 3, request[6], request[7] | 0x80) + bytes([code])


class Controller:
    def __init__(self, host: str, port: int, logger: logging.Logger,
                 timeout: float = 0.2, retry_delay: float = 1.0):
        self.host, self.port, self.log = host, port, logger
        self.timeout, self.retry_delay = timeout, retry_delay
        self.lock = asyncio.Lock()  # asyncio locks serve waiting clients FIFO.
        self.reader = self.writer = None
        self.retry_at = 0.0
        self.transaction = 0

    async def disconnect(self):
        writer, self.writer, self.reader = self.writer, None, None
        if writer is not None:
            writer.close()
            try:
                await writer.wait_closed()
            except OSError:
                pass

    async def exchange(self, request: bytes, client_reader: asyncio.StreamReader) -> bytes:
        # Include queue time in the deadline; a queued timeout must neither
        # dispatch a stale write nor close another client's in-flight socket.
        deadline = asyncio.get_running_loop().time() + self.timeout
        try:
            await asyncio.wait_for(self.lock.acquire(), timeout=self.timeout)
        except TimeoutError:
            return exception_reply(request, 6)
        try:
            if asyncio.get_running_loop().time() >= deadline:
                return exception_reply(request, 6)
            if client_reader.at_eof():
                return exception_reply(request, 0x0B)
            try:
                async with asyncio.timeout_at(deadline):
                    return await self.exchange_locked(request)
            except (TimeoutError, OSError, asyncio.IncompleteReadError, ValueError) as error:
                self.log.warning("Request failed (never replayed) function=%s register=%s: %s",
                                 request[7], int.from_bytes(request[8:10], "big"), type(error).__name__)
                await self.disconnect()
                self.retry_at = asyncio.get_running_loop().time() + self.retry_delay
                return exception_reply(request, 0x0B)
        finally:
            self.lock.release()

    async def exchange_locked(self, request: bytes) -> bytes:
        now = asyncio.get_running_loop().time()
        if self.writer is None:
            if now < self.retry_at:
                return exception_reply(request, 0x0A)
            self.retry_at = now + self.retry_delay
            self.reader, self.writer = await asyncio.open_connection(self.host, self.port)
            self.log.info("Connected upstream %s:%s", self.host, self.port)
        self.transaction = (self.transaction + 1) & 0xffff
        frame = struct.pack(">H", self.transaction) + request[2:]
        self.writer.write(frame)
        await self.writer.drain()
        header = await self.reader.readexactly(7)
        tid, protocol, length, unit = struct.unpack(">HHHB", header)
        if tid != self.transaction or protocol != 0 or unit != request[6] or not 3 <= length <= 254:
            raise ValueError("invalid upstream Modbus header")
        body = await self.reader.readexactly(length - 1)
        function = request[7]
        if body[0] == (function | 0x80):
            if len(body) != 2:
                raise ValueError("invalid upstream exception reply")
        elif function == 3:
            quantity = struct.unpack(">H", request[10:12])[0]
            if body[0] != 3 or len(body) != quantity * 2 + 2 or body[1] != quantity * 2:
                raise ValueError("invalid upstream holding-register reply")
        elif body != request[7:]:
            raise ValueError("invalid upstream register-write acknowledgement")
        if function == 6:
            address, value = struct.unpack(">HH", request[8:12])
            self.log.info("Write register=%s value=%s unit=%s response=%s",
                          address, value, unit, body.hex())
        return request[:2] + header[2:] + body


async def serve(host: str, port: int, directory: Path, descriptor: int):
    _, record, logfile = paths(directory, host, port)
    logger = logging.getLogger("shared-modbus")
    logger.setLevel(logging.INFO)
    handler = RotatingFileHandler(logfile, maxBytes=1024 * 1024, backupCount=2, encoding="utf-8")
    handler.setFormatter(logging.Formatter("%(asctime)s %(levelname)s %(message)s"))
    logger.addHandler(handler)
    controller = Controller(host, port, logger)
    clients = 0
    stop = asyncio.Event()
    loop = asyncio.get_running_loop()
    for signum in (signal.SIGTERM, signal.SIGINT):
        loop.add_signal_handler(signum, stop.set)

    async def handle(reader, writer):
        nonlocal clients
        if clients >= 32:
            writer.close()
            return
        clients += 1
        logger.info("Client connected %s; clients=%s", writer.get_extra_info("peername"), clients)
        try:
            while True:
                header = await reader.readexactly(7)
                _, protocol, length, unit = struct.unpack(">HHHB", header)
                if protocol != 0 or length != 6 or not 1 <= unit <= 247:
                    break
                body = await reader.readexactly(length - 1)
                request = header + body
                if body[0] not in (3, 6):
                    response = exception_reply(request, 1)
                elif body[0] == 3 and (not 1 <= int.from_bytes(body[3:5], "big") <= 125 or
                        int.from_bytes(body[1:3], "big") + int.from_bytes(body[3:5], "big") > 65536):
                    response = exception_reply(request, 3)
                else:
                    response = await controller.exchange(request, reader)
                writer.write(response)
                await writer.drain()
        except (OSError, asyncio.IncompleteReadError):
            pass
        finally:
            writer.close()
            try:
                await writer.wait_closed()
            except OSError:
                pass
            clients -= 1
            logger.info("Client disconnected; clients=%s", clients)
            if clients == 0:
                async with controller.lock:
                    if clients == 0:
                        await controller.disconnect()
                        # Releasing an idle connection is not a network failure.
                        # A newly started app may reconnect immediately.
                        controller.retry_at = 0.0

    server = await asyncio.start_server(handle, "127.0.0.1", 0)
    local_port = server.sockets[0].getsockname()[1]
    state = dict(version=VERSION, pid=os.getpid(), host=host, upstream_port=port, port=local_port)
    fd, temporary = tempfile.mkstemp(prefix=record.name, dir=directory)
    with os.fdopen(fd, "w", encoding="utf-8") as stream:
        json.dump(state, stream)
    os.replace(temporary, record)
    logger.info("Ready 127.0.0.1:%s -> %s:%s", local_port, host, port)
    try:
        # Keep the local endpoint stable across app restarts. With no clients,
        # the upstream socket is closed, releasing the controller for maintenance.
        await stop.wait()
    finally:
        record.unlink(missing_ok=True)
        server.close()
        await server.wait_closed()
        async with controller.lock:
            await controller.disconnect()
        os.close(descriptor)
        handler.close()


def run_application(application: str, command: list[str]):
    env = dict(os.environ)
    shared = env.get("OCR_MODBUS_SHARED", "1")
    if shared not in ("0", "1"):
        raise ValueError("OCR_MODBUS_SHARED must be 0 or 1")
    # Headless diagnostics and offline debugging must not contact controllers.
    if not command[1:] and env.get("OCR_DEBUG_MODE") != "1" and shared == "1":
        prefix = PREFIXES[application]
        host = env.get(prefix + "_MODBUS_HOST", "192.168.0.68")
        port = int(env.get(prefix + "_MODBUS_PORT", "4998"))
        state = ensure_proxy(host, port)
        env[prefix + "_MODBUS_HOST"] = "127.0.0.1"
        env[prefix + "_MODBUS_PORT"] = str(state["port"])
        print(f"[Modbus shared] 127.0.0.1:{state['port']} -> {host}:{port}; service pid={state['pid']}",
              file=sys.stderr, flush=True)
    os.execvpe(command[0], command, env)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--serve", nargs=2, metavar=("HOST", "PORT"))
    group.add_argument("--run", choices=PREFIXES)
    parser.add_argument("--state-dir", type=Path)
    parser.add_argument("--lock-fd", type=int)
    args, command = parser.parse_known_args()
    if args.serve:
        if args.state_dir is None or args.lock_fd is None or command:
            parser.error("--serve requires --state-dir and --lock-fd")
        asyncio.run(serve(args.serve[0], int(args.serve[1]), args.state_dir, args.lock_fd))
    else:
        if command and command[0] == "--":
            command = command[1:]
        if not command:
            parser.error("--run requires an executable")
        run_application(args.run, command)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, RuntimeError) as error:
        print(f"[Modbus shared] ERROR: {error}", file=sys.stderr)
        raise SystemExit(1)
