#!/usr/bin/env python3
"""End-to-end test of the half of device-stalker that does not need a device:
slate detection, clock alignment, and frame extraction.

Builds a synthetic 14s "screen recording" in which every second is a distinct
flat colour, with two full-screen magenta slates at known times. Then checks
that stalk.py finds the slates, derives the right device->video clock, and lifts
the frame that genuinely belongs to a given tap.
"""
import subprocess
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "client"))

import stalk  # noqa: E402
from PIL import Image  # noqa: E402

W, H = 320, 640
DURATION = 14
SLATE_AT = (2.0, 12.0)
SLATE_LEN = 0.25

# Distinct, easily-identified colour per second. Deliberately nowhere near
# magenta so a mis-detection cannot pass.
def second_colour(i: int) -> tuple[int, int, int]:
    return (20 + i * 10, 200 - i * 12, 60 + i * 5)


def build_video(dest: Path) -> None:
    boxes = []
    for i in range(DURATION):
        r, g, b = second_colour(i)
        boxes.append(
            f"drawbox=x=0:y=0:w={W}:h={H}:c=0x{r:02X}{g:02X}{b:02X}@1:t=fill:"
            f"enable='between(t,{i},{i + 1})'"
        )
    for s in SLATE_AT:
        boxes.append(
            f"drawbox=x=0:y=0:w={W}:h={H}:c=0xFF00FF@1:t=fill:"
            f"enable='between(t,{s},{s + SLATE_LEN})'"
        )
    # A black bar along the top, standing in for the status bar / notch that
    # survives on top of a real full-screen slate. This is what SLATE_COVERAGE
    # has to tolerate.
    boxes.append(f"drawbox=x=0:y=0:w={W}:h=30:c=black@1:t=fill")

    subprocess.run(
        ["ffmpeg", "-v", "error", "-y", "-f", "lavfi",
         "-i", f"color=c=black:s={W}x{H}:r=30:d={DURATION}",
         "-vf", ",".join(boxes), "-pix_fmt", "yuv420p", str(dest)],
        check=True,
    )


def dominant(path: Path) -> tuple[int, int, int]:
    with Image.open(path) as img:
        # Sample the middle, well clear of the fake status bar.
        return img.convert("RGB").resize((1, 1), box=(0, 100, W, H)).getpixel((0, 0))


def close(a, b, tol=18) -> bool:
    return all(abs(x - y) <= tol for x, y in zip(a, b))


def main() -> int:
    failures = []
    with tempfile.TemporaryDirectory() as td:
        tmp = Path(td)
        video = tmp / "synthetic.mp4"
        print("building synthetic recording…")
        build_video(video)

        # ── 1. slate detection ────────────────────────────────────────────────
        slates = stalk.find_slates(video)
        print(f"slates found at {[round(s,3) for s in slates]} (expected ~{list(SLATE_AT)})")
        if len(slates) != 2:
            failures.append(f"expected 2 slates, found {len(slates)}")
        else:
            for got, want in zip(slates, SLATE_AT):
                if abs(got - want) > 0.05:
                    failures.append(f"slate at {got:.3f}s, expected {want}s")

        # ── 2. clock alignment ────────────────────────────────────────────────
        # Pretend the device's uptime clock read these at the two slates. The
        # offset (device 1000.0 -> video 2.0) is arbitrary and large, exactly as
        # it is in reality where the device clock is seconds-since-boot.
        syncs = [1000.0, 1010.0]
        clock, how = stalk.build_clock(syncs, slates)
        print(f"clock: {how}")
        if clock is None:
            failures.append("no clock built")
            return report(failures)

        # A tap 5.5s after the first slate must land at video 7.5s.
        tap_device_t = 1005.5
        video_t = clock(tap_device_t)
        print(f"tap at device t={tap_device_t} -> video t={video_t:.3f} (expected ~7.5)")
        if abs(video_t - 7.5) > 0.06:
            failures.append(f"tap mapped to {video_t:.3f}s, expected 7.5s")

        # ── 3. frame extraction lands in the right second ─────────────────────
        for off, want_second in ((0.0, 7), (0.6, 8), (-0.6, 6)):
            dest = tmp / f"f{off}.png"
            ok = stalk.extract_frame(video, video_t + off, dest)
            if not ok:
                failures.append(f"extraction failed at offset {off}")
                continue
            got = dominant(dest)
            want = second_colour(want_second)
            verdict = "ok" if close(got, want) else "MISMATCH"
            print(f"  offset {off:+.1f}s -> rgb{got}, second {want_second} is rgb{want}  {verdict}")
            if not close(got, want):
                failures.append(f"offset {off}: got rgb{got}, expected second "
                                f"{want_second} rgb{want}")

        # ── 4. single-anchor fallback ─────────────────────────────────────────
        clock1, how1 = stalk.build_clock([1000.0], [slates[0]])
        print(f"single anchor: {how1}")
        if abs(clock1(1005.5) - 7.5) > 0.06:
            failures.append(f"single-anchor clock gave {clock1(1005.5):.3f}, expected 7.5")

        # ── 5. no-anchor is reported, not crashed ─────────────────────────────
        clock0, how0 = stalk.build_clock([], [])
        if clock0 is not None:
            failures.append("expected no clock with zero anchors")
        print(f"zero anchors: {how0}")

        # ── 6. rate correction actually corrects ──────────────────────────────
        # Recorder timebase running 2% slow: 10s of device time spans 10.2s of
        # video. A pure-offset clock would be 100ms out at the midpoint; the
        # two-anchor fit should not be.
        drifted = stalk.build_clock([1000.0, 1010.0], [2.0, 12.2])[0]
        mid = drifted(1005.0)
        print(f"drifted clock midpoint -> {mid:.3f} (expected 7.1)")
        if abs(mid - 7.1) > 0.01:
            failures.append(f"rate correction gave {mid:.3f}, expected 7.1")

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
