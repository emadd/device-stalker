---
name: device-stalker
version: 3.0.0
description: Watch a real user interact with their own app — any platform with a local socket and a user-interaction hook (iOS/SwiftUI validated on Simulator and physical device; Android, web, and macOS follow the same pattern). Every tap arrives on a local socket the moment it happens, the session is screen-recorded, and the exact frames around each tap are lifted out of the video afterwards — instead of guessing coordinates, timing screenshots to gestures, polling, or asking the user to narrate.
---

# device-stalker

Claude Code can watch itself use a browser. It cannot watch a human use an app —
it can only ask for a screenshot, and get one picture of a moment it did not
choose, after the moment it cared about has passed.

This closes that gap for one specific, common situation: **the user is about to
interact with their own app**, and you need to see the screen around each of
their inputs.

The reference implementation and the reader live in this repo:

| file | what it is |
|---|---|
| [`swift/DeviceStalker.swift`](../../swift/DeviceStalker.swift) | drop-in iOS/UIKit instrumentation (DEBUG-only) |
| [`client/stalk.py`](../../client/stalk.py) | the reader — drives recording, reconciles taps to frames |
| [`tests/`](../../tests) | device-free coverage of the reconciliation logic |
| [`README.md`](../../README.md) | protocol, other platforms, the clock problem, verification |

Read the README before adapting to a new platform. What follows is only what is
specific to driving this **as an agent**.

## The pattern

1. **Instrument** the platform's lowest-level interaction dispatch point — not a
   specific view's gesture handler.
2. **Transport** over a local socket. Not a log pipeline; those buffer for
   seconds and kill the liveness of the tap stream.
3. **Record** the whole session rather than trying to photograph individual taps.
4. **Reconcile** afterwards: place every tap on the video's clock via the slate,
   and lift a window of frames around each one.
5. **Strip** via the platform's debug-only compile flag.

## ⚠️ Do not try to time screenshots to gestures

This is the mistake the current design exists to correct, and it is the one you
will re-invent if you skip the README. At the instant a touch is dispatched, the
thing you want to look at **has not happened yet**. Any fixed delay before
capturing is a bet on how long that particular app takes to show the result, and
there is no correct constant.

Record the session and pick frames afterwards. You get a *window* around each tap
instead of one gamble at one instant, which is the difference between seeing a
transition and seeing only its endpoints.

## ⚠️ The hook must be below the UI framework

The first instinct — a passive root-level gesture in the UI framework, marked
non-consuming — **is a trap**. It can still perturb hit-testing for unrelated
elements. Confirmed on iOS: a root `.simultaneousGesture(SpatialTapGesture())`
silently broke a tab-bar button several layers away, reproducibly.

Go underneath, to where the OS hands an interaction to the framework, and wrap
it with an unconditional pass-through. Full reasoning and the per-platform hook
table are in the README.

## Setup

```swift
#if DEBUG
DeviceStalker.activate()
#endif
```

```bash
# Simulator
python3 client/stalk.py --sim --out ./session

# Physical device — forward the port first
iproxy 51820 51820 -u "$(idevice_id -l)"
python3 client/stalk.py --device --out ./session
```

Recording needs `ffmpeg`. The touch marker needs `Pillow` and degrades to
unannotated frames without it. A no-recording tap stream (`stalk.py` with no
flags) needs neither.

## Running it

Two workable shapes, and the choice matters:

- **`--duration N`, run in the background.** Best when the user has told you what
  they are about to do and roughly how long it takes. Deterministic, and the
  process ends by itself with everything reconciled.
- **No `--duration`, stopped by SIGINT.** Best for open-ended sessions. Run it
  through `Monitor` with `persistent: true` so the live `TAP` lines reach you as
  they happen, then interrupt when the user says they are done.

**Use `stalk.py`, not `nc`** — two independent reasons, both observed rather than
theorised:

- `nc` cannot parse the `VID` frame. It will decode video bytes as UTF-8.
- `nc` backgrounded with redirected stdout has hit EOF on its *own* stdin when
  there is no controlling TTY, closing the connection before any data arrived.
  `Monitor` then reports "stream ended" with no explanation, which reads exactly
  like a dead pipeline even though the socket was fine.

## Verify the pipeline before relying on it

Self-test before telling the user "go ahead, I'm watching."

- **With input control** (Simulator, emulator, headless browser): trigger one
  interaction yourself and confirm an event arrives with plausible coordinates.
  Catches a stale build, a port mismatch, or a listener that never started.
- **On a physical device you have no input control, so this only covers half the
  pipeline — say so explicitly.** Connecting proves the socket is reachable, not
  that taps are broadcast. Ask for one throwaway tap ("tap anywhere once so I can
  confirm the pipeline") and treat *that* as the proof. Do not skip to the real
  sequence on unverified plumbing because the connection accepted.
- **Check the slate count in the output.** `stalk.py` prints how many slates the
  device claimed versus how many it found in the video, and refuses to guess at
  zero. Zero almost always means the recording had not started when the slate was
  drawn — raise `--sync-delay`. **Do not report findings from a session whose
  clock could not be anchored**; the frames are not the frames you think.
- **Also verify you have broken nothing else** — exercise a few of the app's own
  interactive elements after instrumenting. Avoiding exactly that regression is
  why the hook is a swizzle; re-check it per platform anyway.
- **A stale process can squat the port.** `lsof -nP -iTCP:51820` before assuming
  the listener never started. Kill the squatter rather than renumbering.

## Reporting: stay quiet, then report once

The recording is inherently after-the-fact, so batching is no longer a discipline
you have to impose — but the *tap stream* is still live, and the temptation to
narrate it is still there.

- **Stay quiet between taps** unless something is actively broken in a way that
  would waste the rest of the session — e.g. the coordinates show the user
  tapping a screen you did not expect them to be on, so the reproduction is
  already off the rails. That is worth interrupting for. Routine per-tap progress
  is not.
- **Wait for the user's own completion signal** — "done", "that's it", "ok stop".
- **Then read `session.json` and walk the frames in order**, and report one
  coherent verdict. The manifest gives you, per tap, the coordinates, the device
  timestamp, the video timestamp, and the path to each extracted frame.
- **Widen the window rather than re-running the session** when a tap's result is
  ambiguous. Re-running costs the user another sitting; `--offsets` costs an
  ffmpeg pass over a video you already have. Frames you did not extract the first
  time are still in the file.

## Consent

DEBUG-only and absent from release builds — not disabled in them, absent. Note
that anything which connects to the socket can start a screen recording; that is
the point, and it is also why this must never be pointed at someone who has not
asked to be watched.

## Cleanup

Nothing to strip by hand; the compile flag handles it. It is safe to leave in
permanently as a standing dev utility. Stop any `Monitor` watch (`TaskStop`) when
the session ends. Recordings are large — say where they are rather than leaving
them for the user to find.

## Origin

Built 2026-07-23 in an iOS project, after a keyboard-dismiss bug reproduced
reliably under a real person's taps but never under scripted Simulator taps. The
first attempt — a SwiftUI gesture plus `os_log`/`log stream` — worked, but broke
a tab-bar button and lagged by seconds. The swizzle-and-socket design replaced it
the same day.

Used again that evening against a physical device, where the same bug class only
ever reproduced. The instrumentation needed zero changes; only the watching half
did. The `iproxy`/UDID mismatch, the stale-port squatter, and the `nc` stdin-EOF
finding all come from that session.

The screenshot-per-tap capture path was replaced by the recording approach on
2026-07-25, after the settle delay proved to be an unwinnable guess rather than a
tuning problem — it was either too early to show the tap's effect or too late to
show the transition, depending entirely on which screen was being tapped.
