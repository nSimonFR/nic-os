"""Keep /dev/video10 ("Mac Webcam") fed at 30 fps: the newest frame from the FIFO while the Mac
streams, black otherwise. The writer never closes, so with exclusive_caps=1 the camera stays listed.
usage: cam-feed FIFO FFMPEG DEVICE"""

import os
import select
import subprocess
import sys
import time

W, H, FPS = 1280, 720, 30
SIZE = W * H * 2  # yuyv422
BLACK = b"\x10\x80" * (W * H)

fifo, ffmpeg, device = sys.argv[1:4]
if not os.path.exists(fifo):
    os.mkfifo(fifo, 0o600)
src = os.open(fifo, os.O_RDONLY | os.O_NONBLOCK)
hold = os.open(fifo, os.O_WRONLY)  # our own writer end: no EOF between Mac streams
out = subprocess.Popen(
    [
        ffmpeg,
        "-hide_banner",
        "-loglevel",
        "warning",
        "-f",
        "rawvideo",
        "-pix_fmt",
        "yuyv422",
    ]
    + ["-s", f"{W}x{H}", "-r", str(FPS), "-i", "-", "-f", "v4l2", device],
    stdin=subprocess.PIPE,
)

buf, frame, last, due = bytearray(), BLACK, 0.0, time.monotonic()
while out.poll() is None:
    now = time.monotonic()
    if now >= due:
        if now - last > 1:  # Mac stream gone: black, and drop any partial frame
            frame = BLACK
            buf.clear()
        out.stdin.write(frame)
        out.stdin.flush()
        due = max(due + 1 / FPS, now)
        continue
    if select.select([src], [], [], due - now)[0]:
        buf += os.read(src, 1 << 21)
        while len(buf) >= SIZE:
            frame, last = bytes(buf[:SIZE]), time.monotonic()
            del buf[:SIZE]
sys.exit(out.returncode)
