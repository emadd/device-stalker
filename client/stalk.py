#!/usr/bin/env python3
"""
stalk.py — read a device-stalker socket: live touch coordinates, and (optionally)
the screenshot the device captured right after each touch.

    python3 stalk.py                     # coordinates only, to stdout
    python3 stalk.py --out ./shots       # also write 001.png, 002.png, …
    python3 stalk.py --port 51820 --host localhost

Why this exists rather than `nc`:

  * The wire protocol interleaves TEXT LINES with RAW BINARY. A text-mode line
    reader (`socket.makefile('r')`, `nc`) is only safe while the device is
    sending TAP lines alone. The moment image capture is enabled it will try to
    decode JPEG bytes as UTF-8 and either throw or silently corrupt the stream.
    This reader switches modes on the header, so it handles both.

  * `nc` backgrounded with redirected stdout has been observed hitting EOF on
    its OWN stdin when there is no controlling TTY — it then closes the
    connection before any data arrives, which looks exactly like a dead
    pipeline. This reader never reads stdin.

Wire protocol (newline-delimited text, plus one length-prefixed binary frame):

    TAP x=<float> y=<float>\\n
    IMG <byteCount> <pixelX> <pixelY>\\n<byteCount bytes of JPEG>

`pixelX`/`pixelY` are the touch point already converted into the captured
image's own pixel space — the device deliberately does not draw the marker
itself, so the coordinates arrive alongside the bytes they belong to rather
than being inferred from a separately-arriving TAP line.

Marker drawing needs Pillow. It is OPTIONAL: without it the frames are still
written, just unannotated, and a one-time note says so. Coordinate-only use —
the common case, and the device default — needs nothing but the stdlib.
"""

from __future__ import annotations

import argparse
import socket
import sys
from pathlib import Path

try:
    from PIL import Image, ImageDraw

    _HAVE_PILLOW = True
except ImportError:  # pragma: no cover - depends on the host, not the logic
    _HAVE_PILLOW = False


class FramedReader:
    """Buffered reader over a socket that can serve both a newline-delimited
    line and an exact byte count from the same stream.

    Both halves must share one buffer. Reading a line necessarily over-reads
    past the newline, and those surplus bytes are frequently the first bytes of
    the JPEG that follows — a separate reader for the binary half would drop
    them and desynchronise the stream on the very first captured frame.
    """

    def __init__(self, sock: socket.socket, chunk: int = 65536) -> None:
        self._sock = sock
        self._buf = bytearray()
        self._chunk = chunk

    def _fill(self) -> bool:
        data = self._sock.recv(self._chunk)
        if not data:
            return False
        self._buf.extend(data)
        return True

    def read_line(self) -> str | None:
        """Next newline-terminated line, decoded as UTF-8. None at EOF."""
        while True:
            nl = self._buf.find(b"\n")
            if nl >= 0:
                line = bytes(self._buf[:nl])
                del self._buf[: nl + 1]
                return line.decode("utf-8", errors="replace")
            if not self._fill():
                return None

    def read_exactly(self, count: int) -> bytes | None:
        """Exactly `count` bytes. None if the stream ends first."""
        while len(self._buf) < count:
            if not self._fill():
                return None
        payload = bytes(self._buf[:count])
        del self._buf[:count]
        return payload


def annotate(path: Path, x: float, y: float) -> bool:
    """Draw the touch marker. Returns False if Pillow is unavailable."""
    if not _HAVE_PILLOW:
        return False
    with Image.open(path) as img:
        img = img.convert("RGB")
        draw = ImageDraw.Draw(img)
        # Two rings plus a centre dot: a single ring disappears against busy UI,
        # and a filled dot alone hides whatever was under the finger — which is
        # usually the control you are trying to see the state of.
        for radius, width, colour in ((44, 6, (255, 59, 48)), (30, 3, (255, 255, 255))):
            draw.ellipse([x - radius, y - radius, x + radius, y + radius],
                         outline=colour, width=width)
        draw.ellipse([x - 5, y - 5, x + 5, y + 5], fill=(255, 59, 48))
        img.save(path)
    return True


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Read a device-stalker socket: taps, and optionally screenshots."
    )
    parser.add_argument("--host", default="localhost")
    parser.add_argument("--port", type=int, default=51820)
    parser.add_argument("--out", type=Path, default=None,
                        help="directory for captured frames; omit to ignore images")
    parser.add_argument("--quiet", action="store_true",
                        help="suppress per-event stdout (still writes frames)")
    args = parser.parse_args()

    if args.out:
        args.out.mkdir(parents=True, exist_ok=True)

    try:
        sock = socket.create_connection((args.host, args.port), timeout=10)
    except OSError as exc:
        # The overwhelmingly common causes, in the order they actually happen.
        print(f"could not connect to {args.host}:{args.port} — {exc}", file=sys.stderr)
        print("  · app not running, or built without the DEBUG instrumentation", file=sys.stderr)
        print("  · physical device without a port forward (see README: iproxy)", file=sys.stderr)
        print(f"  · a stale process squatting the port — check: lsof -nP -iTCP:{args.port}",
              file=sys.stderr)
        return 1

    # No timeout once connected: a live session is mostly idle, and a socket
    # that is merely quiet is not a socket that is broken.
    sock.settimeout(None)
    reader = FramedReader(sock)
    print(f"connected to {args.host}:{args.port}", flush=True)

    index = 0
    warned_no_pillow = False

    try:
        while True:
            line = reader.read_line()
            if line is None:
                print("stream closed by the device", flush=True)
                return 0

            if line.startswith("IMG "):
                try:
                    _, count_s, px_s, py_s = line.split()
                    count, px, py = int(count_s), float(px_s), float(py_s)
                except ValueError:
                    print(f"malformed IMG header: {line!r}", file=sys.stderr, flush=True)
                    continue

                payload = reader.read_exactly(count)
                if payload is None:
                    print("stream ended mid-image", file=sys.stderr, flush=True)
                    return 1

                if not args.out:
                    continue

                index += 1
                path = args.out / f"{index:03d}.png"
                path.write_bytes(payload)
                marked = annotate(path, px, py)
                if not marked and not warned_no_pillow:
                    print("  (Pillow not installed — frames saved without the touch marker; "
                          "pip install Pillow)", file=sys.stderr, flush=True)
                    warned_no_pillow = True
                if not args.quiet:
                    print(f"IMG {path} ({count} bytes) at ({px:.0f}, {py:.0f})", flush=True)

            elif not args.quiet:
                # TAP lines and anything else the device chooses to say.
                print(line, flush=True)

    except KeyboardInterrupt:
        return 0
    finally:
        sock.close()


if __name__ == "__main__":
    sys.exit(main())
