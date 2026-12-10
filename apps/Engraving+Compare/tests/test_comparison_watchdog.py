"""Exercise a delayed healthy OCR service through the compiled GUI scheduler."""
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

import cv2
import numpy as np
import zmq

with tempfile.TemporaryDirectory(prefix="comparison-watchdog-") as directory:
    image = str(Path(directory) / "frame.png")
    cv2.imwrite(image, np.full((60, 240, 3), 255, np.uint8))
    with zmq.Context() as context, context.socket(zmq.REP) as socket:
        socket.setsockopt(zmq.RCVTIMEO, 10000)
        socket.setsockopt(zmq.LINGER, 0)
        port = socket.bind_to_random_port("tcp://127.0.0.1")

        def serve():
            for delay in [0.8, 0]:
                frames = socket.recv_multipart()
                assert len(frames) == 2
                assert json.loads(frames[0])["profile"] == "chinese"
                time.sleep(delay)
                socket.send_string("客服电话：96008")

        with ThreadPoolExecutor(max_workers=1) as pool:
            future = pool.submit(serve)
            result = subprocess.run([str(Path(sys.argv[1]).resolve()), image],
                env=dict(os.environ, PADDLEOCR_ENDPOINT=f"tcp://127.0.0.1:{port}",
                         PADDLEOCR_TIMEOUT_MS="3000", PADDLEOCR_DISPATCH="cpu"),
                capture_output=True, text=True, timeout=15)
            assert result.returncode == 0, (result.stdout, result.stderr)
            future.result(timeout=10)
            print(result.stdout.strip())
