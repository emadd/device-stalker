#!/usr/bin/env python3
"""
stalk.py — read a device-stalker socket: live touch coordinates, and (optionally)
drive a screen recording and lift the frames around each touch out of it.

    python3 stalk.py                            # live taps only, to stdout
    python3 stalk.py --sim    --out ./session   # record the Simulator via simctl
    python3 stalk.py --device --out ./session   # record on-device via ReplayKit
    python3 stalk.py --sim --out ./session --duration 60

Recording stops on Ctrl-C, or after --duration seconds. Then the taps and the
video are reconciled and per-tap frames are written into --out.

── Why a recording instead of a screenshot per tap ─────────────────────────────

Because the instant a touch is dispatched, the thing you want to look at has not
happened yet, and any fixed delay before capturing is a bet on how long this
particular app takes to show it. A recording does not bet: every frame is there,
and which one you want is decided here, afterwards, where compute is free. You
also get a *window* around each tap rather than one gamble at one instant, which
is what makes it possible to see a transition rather than just its endpoints.

── How taps get located in the video: the slate ────────────────────────────────

Taps are timestamped by the device's clock. Frames are addressed by offset into a
file. Nothing relates the two, because a recorder does not begin recording at the
moment you ask it to — `simctl io recordVideo` in particular takes a variable and
substantial moment to spin up. Assuming video t=0 is when the start command was
sent is wrong by enough frames to land on the wrong side of the transition you
were trying to see.

So the device paints the whole screen pure magenta for a quarter second and
reports the device timestamp of the frame that did it (`SYNC t=…`). That event is
dated in both clocks at once — the device's, and the video's, where it is found
by colour. One such anchor gives an offset:

    video_time(tap) = slate_video_time + (tap_device_time - slate_device_time)

Two of them — one at the start of the session, one just before the stop — also
give a *rate*, which catches the recorder's timebase running slightly fast or
slow against the device clock over a long session. That is a real effect, not a
theoretical one: recorders drop frames under load and the resulting file's
duration does not match wall time.

No host clock is involved anywhere in this. Nothing depends on the device and
this machine agreeing about time, which over USB they do not.

── Wire protocol ───────────────────────────────────────────────────────────────

Newline-delimited text both ways, plus one length-prefixed binary frame.

  device → here:
    TAP x=<float> y=<float> t=<deviceTime>
    SYNC t=<deviceTime>
    SCREEN w=<points> h=<points> scale=<float> t=<deviceTime>
    REC STARTED t=<deviceTime> | REC STOPPED t=<deviceTime> | REC ERROR <text>
    VID <byteCount> <extension>\\n<byteCount bytes>
    ERR <text>

  here → device:
    SYNC | REC START | REC STOP | SCREEN

── Requirements ────────────────────────────────────────────────────────────────

Live tap mode needs nothing but the stdlib. Recording needs `ffmpeg` on PATH
(frame extraction and slate detection both shell out to it). Drawing the touch
marker on extracted frames needs Pillow and is optional — without it the frames
are still written, just unannotated.
"""

from __future__ import annotations

import argparse
import json
import re
import signal
import socket
import subprocess
import sys
import time
from dataclasses import dataclass, field
from pathlib import Path

try:
    from PIL import Image, ImageDraw

    _HAVE_PILLOW = True
except ImportError:  # pragma: no cover - depends on the host, not the logic
    _HAVE_PILLOW = False


# Must stay in step with `StalkerSlate.colour` in swift/DeviceStalker.swift.
SLATE_RGB = (255, 0, 255)

# The slate is judged on a heavily downscaled copy of each frame — a full-screen
# fill survives any amount of downscaling, and 16x16 makes scanning a long
# recording essentially free.
SCAN_SIZE = 16
# Resampling to a constant rate means frame index maps to time by division, with
# no variable-frame-rate arithmetic. 60 is finer than the 0.25s slate needs.
SCAN_FPS = 60
# A magenta frame is not entirely magenta: the status bar, the notch cutout and
# the black rounded corners all survive on top of it in a full-screen capture.
# Requiring a supermajority rather than the mean tolerates all of those while
# staying far away from anything real UI produces.
SLATE_COVERAGE = 0.70

TIMEOUT = object()  # sentinel: socket went quiet, not EOF


# ──────────────────────────────────────────────────────────────────────────────
# Transport
# ──────────────────────────────────────────────────────────────────────────────


class FramedReader:
    """Buffered reader over a socket that can serve both a newline-delimited
    line and an exact byte count from the same stream.

    Both halves must share one buffer. Reading a line necessarily over-reads
    past the newline, and those surplus bytes are frequently the first bytes of
    the video that follows — a separate reader for the binary half would drop
    them and desynchronise the stream on the very first frame.
    """

    def __init__(self, sock: socket.socket, chunk: int = 1 << 16) -> None:
        self._sock = sock
        self._buf = bytearray()
        self._chunk = chunk

    def _fill(self) -> bool | object:
        """True if bytes arrived, False at EOF, TIMEOUT if merely quiet."""
        try:
            data = self._sock.recv(self._chunk)
        except socket.timeout:
            return TIMEOUT
        if not data:
            return False
        self._buf.extend(data)
        return True

    def read_line(self) -> str | None | object:
        """Next line as UTF-8. None at EOF, TIMEOUT if none arrived in time."""
        while True:
            nl = self._buf.find(b"\n")
            if nl >= 0:
                line = bytes(self._buf[:nl])
                del self._buf[: nl + 1]
                return line.decode("utf-8", errors="replace")
            filled = self._fill()
            if filled is TIMEOUT:
                return TIMEOUT
            if filled is False:
                return None

    def read_exactly(self, count: int, on_progress=None) -> bytes | None:
        """Exactly `count` bytes, waiting through quiet periods. None at EOF."""
        while len(self._buf) < count:
            filled = self._fill()
            if filled is False:
                return None
            if filled is not TIMEOUT and on_progress:
                on_progress(len(self._buf), count)
        payload = bytes(self._buf[:count])
        del self._buf[:count]
        return payload


# ──────────────────────────────────────────────────────────────────────────────
# Session state
# ──────────────────────────────────────────────────────────────────────────────


@dataclass
class Tap:
    index: int
    x: float
    y: float
    device_t: float


@dataclass
class Session:
    taps: list[Tap] = field(default_factory=list)
    # Device timestamps of each slate, in the order the device reported them.
    syncs: list[float] = field(default_factory=list)
    # (device_t, w, h) for every SCREEN line, in order. A *history*, not a
    # single value: rotating the device mid-session changes the point space
    # taps are reported in, so a tap has to be scaled by the geometry that was
    # current *when it happened*. Using only the last SCREEN — which is what
    # this did first — silently misplaces the marker on every tap made in the
    # other orientation. Found on a real phone, which rotates; a Simulator
    # driven by injected taps never does.
    screens: list[tuple[float, float, float]] = field(default_factory=list)
    screen_scale: float | None = None
    video: bytes | None = None
    video_ext: str = "mp4"
    errors: list[str] = field(default_factory=list)


_TAP_RE = re.compile(r"TAP x=(-?[\d.]+) y=(-?[\d.]+) t=([\d.]+)")
_SYNC_RE = re.compile(r"SYNC t=([\d.]+)")
_SCREEN_RE = re.compile(r"SCREEN w=([\d.]+) h=([\d.]+) scale=([\d.]+)(?: t=([\d.]+))?")


def consume(line: str, session: Session, echo: bool) -> None:
    """Fold one device line into the session. Unrecognised lines are echoed but
    not otherwise interpreted — the device is allowed to say more than this
    reader knows about."""
    if m := _TAP_RE.match(line):
        tap = Tap(
            index=len(session.taps) + 1,
            x=float(m.group(1)),
            y=float(m.group(2)),
            device_t=float(m.group(3)),
        )
        session.taps.append(tap)
        if echo:
            print(f"  tap {tap.index:3d}  ({tap.x:7.1f}, {tap.y:7.1f})  t={tap.device_t:.4f}",
                  flush=True)
        return

    if m := _SYNC_RE.match(line):
        session.syncs.append(float(m.group(1)))
        if echo:
            print(f"  slate {len(session.syncs)} at device t={session.syncs[-1]:.4f}", flush=True)
        return

    if m := _SCREEN_RE.match(line):
        w, h = float(m.group(1)), float(m.group(2))
        session.screen_scale = float(m.group(3))
        t = float(m.group(4)) if m.lastindex and m.lastindex >= 4 else 0.0
        changed = not session.screens or (session.screens[-1][1], session.screens[-1][2]) != (w, h)
        session.screens.append((t, w, h))
        # Only announce a *change*. A phone in someone's hand posts orientation
        # notifications constantly — including face-up/face-down, which do not
        # alter the layout — and echoing each one buries the tap stream.
        if echo and changed:
            print(f"  screen {w:.0f}x{h:.0f}pt @{session.screen_scale:.0f}x", flush=True)
        return

    if line.startswith("REC ERROR") or line.startswith("ERR "):
        session.errors.append(line)
        print(f"  ! {line}", file=sys.stderr, flush=True)
        return

    if echo:
        print(f"  {line}", flush=True)


# ──────────────────────────────────────────────────────────────────────────────
# ffmpeg
# ──────────────────────────────────────────────────────────────────────────────


def require_ffmpeg() -> None:
    try:
        subprocess.run(["ffmpeg", "-version"], capture_output=True, check=True)
    except (OSError, subprocess.CalledProcessError):
        sys.exit("ffmpeg is required for recording mode and was not found on PATH.\n"
                 "  brew install ffmpeg")


def find_slates(video: Path) -> list[float]:
    """Video-clock start times of each run of magenta frames, in order.

    Decodes the whole file once at 16x16 into raw RGB on a pipe. A minute of
    video is a few megabytes at that size, so this stays cheap even though it is
    a full decode — and a full decode is what makes it robust, since seeking
    would risk stepping over a quarter-second event.
    """
    proc = subprocess.run(
        ["ffmpeg", "-v", "error", "-i", str(video),
         "-vf", f"fps={SCAN_FPS},scale={SCAN_SIZE}:{SCAN_SIZE}:flags=area",
         "-f", "rawvideo", "-pix_fmt", "rgb24", "-"],
        capture_output=True,
    )
    if proc.returncode != 0:
        raise RuntimeError(f"ffmpeg could not scan {video}: "
                           f"{proc.stderr.decode('utf-8', 'replace').strip()}")

    frame_bytes = SCAN_SIZE * SCAN_SIZE * 3
    raw = proc.stdout
    pixels = SCAN_SIZE * SCAN_SIZE
    starts: list[float] = []
    was_slate = False

    for i in range(len(raw) // frame_bytes):
        frame = raw[i * frame_bytes:(i + 1) * frame_bytes]
        hits = 0
        for p in range(0, frame_bytes, 3):
            # Generous thresholds: h264's YUV round trip moves pure magenta by
            # a few levels, and more at low bitrate.
            if frame[p] > 200 and frame[p + 1] < 90 and frame[p + 2] > 200:
                hits += 1
        is_slate = hits >= pixels * SLATE_COVERAGE
        if is_slate and not was_slate:
            starts.append(i / SCAN_FPS)
        was_slate = is_slate

    return starts


def extract_frame(video: Path, at: float, dest: Path) -> bool:
    """One frame at `at` seconds into the video. `-ss` before `-i` seeks by
    keyframe first and then decodes forward, which is both fast and, on modern
    ffmpeg, frame-accurate. One process per frame is wasteful but stays well
    under the cost of the recording itself."""
    proc = subprocess.run(
        ["ffmpeg", "-v", "error", "-y", "-ss", f"{max(at, 0):.3f}", "-i", str(video),
         "-frames:v", "1", "-update", "1", str(dest)],
        capture_output=True,
    )
    return proc.returncode == 0 and dest.exists()


def annotate(path: Path, x_pt: float, y_pt: float, screen_w: float, screen_h: float) -> bool:
    """Draw the touch marker, converting screen points into this image's pixels.

    The scale comes from the extracted PNG's own dimensions rather than from
    ffprobe: the file's stored dimensions can disagree with what ffmpeg actually
    emits once display-rotation metadata is applied, and the pixels on disk are
    the ones the marker has to land on.
    """
    if not _HAVE_PILLOW:
        return False
    with Image.open(path) as img:
        img = img.convert("RGB")
        sx = img.width / screen_w
        sy = img.height / screen_h
        x, y = x_pt * sx, y_pt * sy
        draw = ImageDraw.Draw(img)
        # Two rings plus a centre dot: a single ring disappears against busy UI,
        # and a filled dot alone hides whatever was under the finger — which is
        # usually the control you are trying to see the state of.
        r_outer = max(28.0, 44.0 * sx)
        for radius, width, colour in ((r_outer, 6, (255, 59, 48)),
                                      (r_outer * 0.68, 3, (255, 255, 255))):
            draw.ellipse([x - radius, y - radius, x + radius, y + radius],
                         outline=colour, width=width)
        draw.ellipse([x - 5, y - 5, x + 5, y + 5], fill=(255, 59, 48))
        img.save(path)
    return True


# ──────────────────────────────────────────────────────────────────────────────
# Clock alignment
# ──────────────────────────────────────────────────────────────────────────────


def build_clock(syncs: list[float], slates: list[float]):
    """Return (map_fn, description) turning a device timestamp into a video time.

    Pairs the Nth reported slate with the Nth magenta run found — they are the
    same events in the same order, so no fuzzy matching is needed. Two or more
    anchors fit a rate as well as an offset; one fits offset only; none is fatal.
    """
    n = min(len(syncs), len(slates))
    if n == 0:
        return None, "no slate found in the recording"

    if n == 1:
        offset = slates[0] - syncs[0]
        return (lambda t: t + offset), f"1 anchor, offset {offset:+.3f}s"

    # Use the first and last pair rather than a least-squares fit over all of
    # them: with two anchors it is the same answer, and with more it is the one
    # that spans the whole session, which is what the rate correction is for.
    d0, v0 = syncs[0], slates[0]
    d1, v1 = syncs[n - 1], slates[n - 1]
    span = d1 - d0
    if span <= 0:
        offset = v0 - d0
        return (lambda t: t + offset), f"{n} anchors, degenerate span, offset {offset:+.3f}s"

    rate = (v1 - v0) / span
    drift_ms = (rate - 1.0) * span * 1000.0
    return (lambda t: v0 + (t - d0) * rate), \
           (f"{n} anchors over {span:.1f}s, rate {rate:.6f} "
            f"({drift_ms:+.0f}ms drift across the session)")


# ──────────────────────────────────────────────────────────────────────────────
# Recording backends
# ──────────────────────────────────────────────────────────────────────────────


class SimctlRecorder:
    """Records the booted Simulator from the host. This is the only option there:
    ReplayKit does not record in the Simulator. It is also the better one, since
    it captures at native resolution with no cost inside the app at all."""

    def __init__(self, dest: Path, udid: str = "booted") -> None:
        self.dest = dest
        # `booted` is only unambiguous when exactly one simulator is up, and
        # running several at once is normal (one per project, or one per agent).
        # Naming the device explicitly is the difference between recording your
        # app and recording somebody else's.
        self.udid = udid
        self.proc: subprocess.Popen | None = None

    def start(self) -> None:
        self.dest.parent.mkdir(parents=True, exist_ok=True)
        if self.dest.exists():
            self.dest.unlink()
        self.proc = subprocess.Popen(
            ["xcrun", "simctl", "io", self.udid, "recordVideo",
             "--codec", "h264", "--force", str(self.dest)],
            stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
        )

    def stop(self) -> Path | None:
        if not self.proc:
            return None
        # simctl finalises the container on SIGINT specifically. Killing it any
        # harder leaves an unplayable file with no moov atom.
        self.proc.send_signal(signal.SIGINT)
        try:
            self.proc.wait(timeout=30)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait()
            print("  ! simctl did not finalise in 30s; the file may be truncated",
                  file=sys.stderr, flush=True)
        return self.dest if self.dest.exists() else None


# ──────────────────────────────────────────────────────────────────────────────
# Main flows
# ──────────────────────────────────────────────────────────────────────────────


def connect(host: str, port: int) -> socket.socket:
    try:
        return socket.create_connection((host, port), timeout=10)
    except OSError as exc:
        # The overwhelmingly common causes, in the order they actually happen.
        print(f"could not connect to {host}:{port} — {exc}", file=sys.stderr)
        print("  · app not running, or built without the DEBUG instrumentation", file=sys.stderr)
        print("  · physical device without a port forward (see README: iproxy)", file=sys.stderr)
        print(f"  · a stale process squatting the port — check: lsof -nP -iTCP:{port}",
              file=sys.stderr)
        sys.exit(1)


def run_live(args) -> int:
    """Coordinates only, streamed as they happen. No recording, no ffmpeg."""
    sock = connect(args.host, args.port)
    # No timeout once connected: a live session is mostly idle, and a socket
    # that is merely quiet is not a socket that is broken.
    sock.settimeout(None)
    reader = FramedReader(sock)
    session = Session()
    print(f"connected to {args.host}:{args.port} — live taps, Ctrl-C to stop", flush=True)
    try:
        while True:
            line = reader.read_line()
            if line is None:
                print("stream closed by the device", flush=True)
                return 0
            if isinstance(line, str):
                consume(line, session, echo=not args.quiet)
    except KeyboardInterrupt:
        return 0
    finally:
        sock.close()


def run_record(args) -> int:
    require_ffmpeg()
    out: Path = args.out
    out.mkdir(parents=True, exist_ok=True)

    sock = connect(args.host, args.port)
    sock.settimeout(0.2)  # poll, so Ctrl-C and --duration are responsive
    reader = FramedReader(sock)
    session = Session()

    def send(command: str) -> None:
        sock.sendall((command + "\n").encode("utf-8"))

    def pump(seconds: float) -> None:
        """Read whatever the device says for `seconds`, folding it in."""
        end = time.monotonic() + seconds
        while time.monotonic() < end:
            line = reader.read_line()
            if line is None:
                raise ConnectionError("stream closed by the device")
            if isinstance(line, str):
                consume(line, session, echo=not args.quiet)

    print(f"connected to {args.host}:{args.port}", flush=True)
    simctl: SimctlRecorder | None = None
    video_path = out / "session.mp4"

    try:
        # ── start recording ───────────────────────────────────────────────────
        if args.sim:
            simctl = SimctlRecorder(video_path, udid=args.udid)
            simctl.start()
            print(f"recording the Simulator → {video_path}", flush=True)
            # simctl takes a variable moment to actually begin capturing. The
            # slate must land *inside* the file, so wait before asking for it.
            # This delay is not load-bearing for accuracy — that is the slate's
            # job — only for the slate existing at all.
            pump(args.sync_delay)
        else:
            send("REC START")
            print("asked the device to start recording (ReplayKit)", flush=True)
            # The device slates itself from inside the start completion, so the
            # slate cannot race the first frame here. Just let it arrive.
            pump(args.sync_delay)

        if args.sim:
            send("SYNC")
            pump(1.0)

        if session.errors:
            print("device reported an error while starting; aborting", file=sys.stderr)
            if simctl:
                simctl.stop()
            return 1
        if not session.syncs:
            print("  ! no slate reported by the device — taps will not be locatable",
                  file=sys.stderr, flush=True)

        # ── the session itself ────────────────────────────────────────────────
        if args.duration:
            print(f"watching for {args.duration}s — go ahead and use the app", flush=True)
        else:
            print("watching — go ahead and use the app, Ctrl-C when done", flush=True)
        started = time.monotonic()
        try:
            while True:
                if args.duration and time.monotonic() - started >= args.duration:
                    break
                line = reader.read_line()
                if line is None:
                    raise ConnectionError("stream closed by the device")
                if isinstance(line, str):
                    consume(line, session, echo=not args.quiet)
        except KeyboardInterrupt:
            print("\nstopping…", flush=True)

        # ── closing slate, then stop ──────────────────────────────────────────
        # A second anchor at the far end of the session is what lets the clock
        # correct for rate as well as offset. It costs a quarter-second blink.
        send("SYNC")
        pump(1.0)

        if args.sim:
            assert simctl is not None
            got = simctl.stop()
            if not got:
                print("simctl produced no file", file=sys.stderr)
                return 1
        else:
            send("REC STOP")
            print("waiting for the device to send the recording…", flush=True)
            video_path = receive_video(reader, session, out, args)
            if video_path is None:
                return 1

    except ConnectionError as exc:
        print(str(exc), file=sys.stderr)
        if simctl:
            simctl.stop()
        return 1
    finally:
        sock.close()

    return reconcile(video_path, session, out, args)


def receive_video(reader: FramedReader, session: Session, out: Path, args) -> Path | None:
    """Wait for the VID frame and write it out. Everything else the device says
    in the meantime still gets folded in."""
    deadline = time.monotonic() + args.video_timeout
    while time.monotonic() < deadline:
        line = reader.read_line()
        if line is None:
            print("stream closed before the recording arrived", file=sys.stderr)
            return None
        if line is TIMEOUT:
            continue
        if line.startswith("VID "):
            try:
                _, count_s, ext = line.split()
                count = int(count_s)
            except ValueError:
                print(f"malformed VID header: {line!r}", file=sys.stderr)
                return None

            last = [0.0]

            def progress(have: int, total: int) -> None:
                now = time.monotonic()
                if now - last[0] > 0.5:
                    last[0] = now
                    print(f"  … {have / 1e6:.1f} / {total / 1e6:.1f} MB", flush=True)

            payload = reader.read_exactly(count, on_progress=progress)
            if payload is None:
                print("stream ended mid-video", file=sys.stderr)
                return None
            path = out / f"session.{ext}"
            path.write_bytes(payload)
            print(f"received {count / 1e6:.1f} MB → {path}", flush=True)
            return path

        consume(line, session, echo=not args.quiet)

    print(f"the device never sent a recording (waited {args.video_timeout}s)", file=sys.stderr)
    if session.errors:
        print("  the device did report: " + "; ".join(session.errors), file=sys.stderr)
    return None


def reconcile(video: Path, session: Session, out: Path, args) -> int:
    """Locate the slates, map every tap onto the video clock, lift the frames."""
    print(f"\nscanning {video.name} for the slate…", flush=True)
    try:
        slates = find_slates(video)
    except RuntimeError as exc:
        print(str(exc), file=sys.stderr)
        return 1

    clock, how = build_clock(session.syncs, slates)
    print(f"device reported {len(session.syncs)} slate(s); "
          f"found {len(slates)} in the video — {how}", flush=True)

    if clock is None:
        print("\nWithout a slate the taps cannot be placed in the video. The video\n"
              "itself is still at " + str(video) + ". Most likely the recording had\n"
              "not actually started when the slate was drawn — try a longer\n"
              "--sync-delay.", file=sys.stderr)
        return 1

    if not session.screens:
        print("  ! the device never sent its screen size; frames will not be annotated",
              file=sys.stderr, flush=True)

    def geometry_at(device_t: float) -> tuple[float, float] | None:
        """The screen size in force when this tap happened, not the final one."""
        current = None
        for t, w, h in session.screens:
            if t <= device_t or current is None:
                current = (w, h)
            else:
                break
        return current

    orientations = {(w, h) for _, w, h in session.screens}
    if len(orientations) > 1:
        print(f"  the device rotated during the session ({len(orientations)} orientations); "
              f"each tap is scaled by the geometry current at its own timestamp", flush=True)

    offsets = args.offsets
    frames_dir = out / "frames"
    frames_dir.mkdir(exist_ok=True)

    manifest = []
    warned_no_pillow = False
    written = 0

    for tap in session.taps:
        video_t = clock(tap.device_t)
        entry = {
            "index": tap.index,
            "x": tap.x,
            "y": tap.y,
            "device_t": round(tap.device_t, 4),
            "video_t": round(video_t, 4),
            "frames": {},
        }
        for off in offsets:
            at = video_t + off
            if at < 0:
                continue
            name = f"tap-{tap.index:03d}_{off:+.2f}s.png"
            dest = frames_dir / name
            if not extract_frame(video, at, dest):
                continue
            written += 1
            geom = geometry_at(tap.device_t)
            if geom:
                marked = annotate(dest, tap.x, tap.y, geom[0], geom[1])
                if not marked and not warned_no_pillow:
                    print("  (Pillow not installed — frames saved without the touch "
                          "marker; pip install Pillow)", file=sys.stderr, flush=True)
                    warned_no_pillow = True
            entry["frames"][f"{off:+.2f}"] = str(dest.relative_to(out))
        manifest.append(entry)

    summary = {
        "video": str(video.relative_to(out)) if video.parent == out else str(video),
        "clock": how,
        "slates_device_t": [round(s, 4) for s in session.syncs],
        "slates_video_t": [round(s, 4) for s in slates],
        "screen_scale": session.screen_scale,
        "screens": [{"device_t": round(t, 4), "w": w, "h": h} for t, w, h in session.screens],
        "offsets": offsets,
        "taps": manifest,
    }
    (out / "session.json").write_text(json.dumps(summary, indent=2))

    print(f"\n{len(session.taps)} taps · {written} frames → {frames_dir}")
    print(f"manifest → {out / 'session.json'}")
    return 0


def parse_offsets(text: str) -> list[float]:
    try:
        return [float(p) for p in text.split(",") if p.strip()]
    except ValueError:
        raise argparse.ArgumentTypeError(f"offsets must be comma-separated seconds: {text!r}")


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Read a device-stalker socket; optionally record and lift per-tap frames.",
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    parser.add_argument("--host", default="localhost")
    parser.add_argument("--port", type=int, default=51820)
    parser.add_argument("--quiet", action="store_true",
                        help="suppress per-event stdout")

    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--sim", action="store_true",
                      help="record the booted Simulator from the host via simctl")
    mode.add_argument("--device", action="store_true",
                      help="record on the device via ReplayKit and receive the file")

    parser.add_argument("--out", type=Path,
                        help="session directory (required with --sim/--device)")
    parser.add_argument("--udid", default="booted",
                        help="which simulator to record with --sim. Defaults to "
                             "'booted', which is ambiguous the moment more than "
                             "one simulator is up — name the device when running "
                             "several (xcrun simctl list devices booted)")
    parser.add_argument("--duration", type=float, default=None,
                        help="stop after N seconds instead of waiting for Ctrl-C")
    parser.add_argument("--offsets", type=parse_offsets, default=[-0.1, 0.2, 0.6],
                        metavar="S,S,S",
                        help="seconds relative to each tap to extract "
                             "(default: -0.1,0.2,0.6)")
    parser.add_argument("--sync-delay", type=float, default=1.5,
                        help="how long to let the recorder spin up before the "
                             "opening slate (default: 1.5)")
    parser.add_argument("--video-timeout", type=float, default=180.0,
                        help="how long to wait for a device to send its recording")
    args = parser.parse_args()

    if args.sim or args.device:
        if not args.out:
            parser.error("--out is required when recording")
        return run_record(args)
    return run_live(args)


if __name__ == "__main__":
    sys.exit(main())
