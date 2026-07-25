#!/usr/bin/env python3
"""Integration test: run the real stalk.py --device against a fake device that
speaks the wire protocol and hands back a synthetic recording.

Exercises the whole client flow — commands out, SCREEN/SYNC/TAP in, the VID
binary frame, slate detection, clock alignment, frame extraction, annotation and
session.json — with no simulator or phone involved.
"""
import json
import socket
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(HERE.parent / "client"))
from test_pipeline import build_video, second_colour, dominant, close, W, H  # noqa: E402

STALK = str(HERE.parent / "client" / "stalk.py")

# The fake device's uptime clock. Chosen so the slates it reports line up with
# the synthetic video's magenta at 2.0s and 12.0s.
BASE = 5000.0
SLATE_1 = BASE + 2.0
SLATE_2 = BASE + 12.0
TAPS = [(120.0, 300.0, BASE + 7.5), (60.0, 480.0, BASE + 9.5)]
SCREEN_W, SCREEN_H = 160.0, 320.0  # points; video is 320x640 px, so 2x


class FakeDevice(threading.Thread):
    def __init__(self, video: Path) -> None:
        super().__init__(daemon=True)
        self.video = video.read_bytes()
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        # Port 0: let the OS pick a free one, so the test cannot collide with a
        # real session (or a stale squatter) on the project's fixed 51820.
        self.sock.bind(("127.0.0.1", 0))
        self.port = self.sock.getsockname()[1]
        self.sock.listen(1)
        self.log: list[str] = []
        self.sync_count = 0

    def run(self) -> None:
        conn, _ = self.sock.accept()
        send = lambda s: conn.sendall((s + "\n").encode())
        send(f"SCREEN w={SCREEN_W} h={SCREEN_H} scale=2.0 t={BASE:.4f}")
        buf = b""
        while True:
            try:
                data = conn.recv(4096)
            except OSError:
                break
            if not data:
                break
            buf += data
            while b"\n" in buf:
                line, buf = buf.split(b"\n", 1)
                cmd = line.decode().strip()
                if not cmd:
                    continue
                self.log.append(cmd)
                if cmd == "REC START":
                    send(f"REC STARTED t={BASE:.4f}")
                    send(f"SYNC t={SLATE_1:.4f}")
                    self.sync_count += 1
                    # Taps arrive during the session, as they would live.
                    for x, y, t in TAPS:
                        send(f"TAP x={x} y={y} t={t:.4f}")
                elif cmd == "SYNC":
                    self.sync_count += 1
                    send(f"SYNC t={SLATE_2:.4f}")
                elif cmd == "REC STOP":
                    send(f"REC STOPPED t={SLATE_2 + 0.5:.4f}")
                    conn.sendall(f"VID {len(self.video)} mp4\n".encode())
                    conn.sendall(self.video)
        conn.close()


def main() -> int:
    failures = []
    with tempfile.TemporaryDirectory() as td:
        tmp = Path(td)
        video = tmp / "synthetic.mp4"
        print("building synthetic recording…")
        build_video(video)

        device = FakeDevice(video)
        port = device.port
        device.start()
        time.sleep(0.2)

        out = tmp / "session"
        print(f"running stalk.py --device against the fake on :{port}…\n")
        proc = subprocess.run(
            [sys.executable, STALK, "--device", "--out", str(out),
             "--port", str(port), "--duration", "1.5", "--sync-delay", "0.6",
             "--offsets", "-0.6,0.0,0.6"],
            capture_output=True, text=True, timeout=120,
        )
        print(proc.stdout)
        if proc.stderr.strip():
            print("stderr:", proc.stderr.strip())
        if proc.returncode != 0:
            failures.append(f"stalk.py exited {proc.returncode}")

        print(f"commands the fake device received: {device.log}")
        if device.log != ["REC START", "SYNC", "REC STOP"]:
            failures.append(f"unexpected command sequence: {device.log}")

        manifest_path = out / "session.json"
        if not manifest_path.exists():
            failures.append("no session.json written")
            return report(failures)
        m = json.loads(manifest_path.read_text())

        print(f"\nclock: {m['clock']}")
        print(f"slates: device {m['slates_device_t']} -> video {m['slates_video_t']}")
        if len(m["taps"]) != 2:
            failures.append(f"expected 2 taps, got {len(m['taps'])}")

        expected_video_t = [7.5, 9.5]
        for tap, want in zip(m["taps"], expected_video_t):
            got = tap["video_t"]
            verdict = "ok" if abs(got - want) <= 0.06 else "MISMATCH"
            print(f"  tap {tap['index']} at ({tap['x']}, {tap['y']}) "
                  f"-> video t={got:.3f} (expected {want})  {verdict}")
            if abs(got - want) > 0.06:
                failures.append(f"tap {tap['index']} mapped to {got}, expected {want}")

        # Every declared frame must exist and show the second it claims to.
        print()
        for tap, base_t in zip(m["taps"], expected_video_t):
            for off_s, rel in sorted(tap["frames"].items()):
                path = out / rel
                if not path.exists():
                    failures.append(f"missing frame {rel}")
                    continue
                want_second = int(base_t + float(off_s))
                got_rgb = dominant(path)
                want_rgb = second_colour(want_second)
                ok = close(got_rgb, want_rgb, tol=30)
                print(f"  {rel:34s} rgb{got_rgb} vs second {want_second} rgb{want_rgb}"
                      f"  {'ok' if ok else 'MISMATCH'}")
                if not ok:
                    failures.append(f"{rel}: rgb{got_rgb}, expected second "
                                    f"{want_second} rgb{want_rgb}")

        # The marker must be drawn, and drawn in video pixel space: the tap at
        # (120, 300) points on a 160x320pt screen is (240, 600) px on a 320x640
        # video. Check red ink is present near there and not at the far corner.
        from PIL import Image
        first = out / m["taps"][0]["frames"]["+0.00"]
        with Image.open(first) as img:
            img = img.convert("RGB")
            if img.size != (W, H):
                failures.append(f"frame size {img.size}, expected {(W, H)}")
            # r_outer = max(28, 44*sx) = 88px, inner ring 0.68 of that, centre
            # dot r=5. Sample the centre dot and the outer ring specifically.
            centre = img.getpixel((240, 600))
            ring = img.getpixel((240, 600 - 88))
            far = img.getpixel((20, 20))
            print(f"\nmarker check: centre {centre}, outer ring {ring}, far corner {far}")
            if not (centre[0] > 150 and centre[1] < 110):
                failures.append(f"no marker dot at the tap point: {centre}")
            if not (ring[0] > 150 and ring[1] < 110):
                failures.append(f"no outer ring at the expected radius: {ring}")
            if far[0] > 150 and far[1] < 110:
                failures.append(f"marker ink at the far corner: {far}")

    return report(failures)


def report(failures) -> int:
    print()
    if failures:
        print(f"FAILED ({len(failures)}):")
        for f in failures:
            print(f"  · {f}")
        return 1
    print("all checks passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
