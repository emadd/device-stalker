---
name: device-stalker
version: 2.0.0
description: Watch a real user interact with their own app live — any platform with a local socket and a user-interaction hook (iOS/SwiftUI validated on Simulator and physical device; Android, web, and macOS follow the same pattern). Broadcasts every tap/click/gesture over a local socket the moment it happens; watch it with the Monitor tool, stash a screenshot per event, and batch-report when the user signals the sequence is done — instead of guessing coordinates, polling, or asking the user to narrate.
---

# device-stalker

Claude Code has no continuous view of a running app — only on-demand
screenshots. This closes that gap for one specific, common situation: **the user
is about to interact with their own app**, and you want to see the screen right
after each of their inputs, without a video feed and without them narrating or
screenshotting by hand.

The reference implementation and the reader live in this repo:

| file | what it is |
|---|---|
| [`swift/DeviceStalker.swift`](../../swift/DeviceStalker.swift) | drop-in iOS/UIKit instrumentation (DEBUG-only) |
| [`client/stalk.py`](../../client/stalk.py) | the reader — parses `TAP` lines *and* `IMG` frames |
| [`README.md`](../../README.md) | protocol, other platforms, performance, verification |

Read the README before adapting to a new platform. What follows is only what is
specific to driving this **as an agent**.

## The pattern

1. **Instrument** the platform's lowest-level interaction dispatch point — not a
   specific view's gesture handler.
2. **Transport** over a local socket. Not a log pipeline; those buffer for
   seconds and kill the liveness this exists for.
3. **Watch** with `Monitor`. Each event is a notification — you react. You never
   poll; the notification *is* the "something happened" signal.
4. **Strip** via the platform's debug-only compile flag.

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
// DeviceStalker.captureEnabled = true   // opt in to screenshots
#endif
```

```bash
python3 client/stalk.py --out ./shots     # Simulator
iproxy 51820 51820 -u "$(idevice_id -l)"  # physical device, first
```

Run the reader through `Monitor` with `persistent: true`. **Use `stalk.py`, not
`nc`** — two independent reasons, both observed rather than theorised:

- `nc` cannot parse `IMG` frames. It will decode JPEG bytes as UTF-8 the moment
  capture is enabled.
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
- **Also verify you have broken nothing else** — exercise a few of the app's own
  interactive elements after instrumenting. Avoiding exactly that regression is
  why the hook is a swizzle; re-check it per platform anyway.
- **A stale process can squat the port.** `lsof -nP -iTCP:51820` before assuming
  the listener never started. Kill the squatter rather than renumbering.

## Watching a multi-step sequence: stash, then batch-report

For a single isolated interaction, react per event. For a multi-tap sequence in
one sitting ("chain three suggestion taps, then press Return"), a different
reporting cadence is needed, or you bury the one thing that matters in noise the
user has to wade through mid-sequence.

- **Capture stays per-event; reporting batches.** On each notification, save a
  screenshot with a monotonic name (`001.png`, `002.png`, …) — silently, no
  narration. The capture must happen right after *that specific* tap: the UI
  state between tap 2 and tap 3 is exactly where a bug shows, and it is gone once
  tap 4 lands. (With `captureEnabled`, the device does this for you and
  `stalk.py --out` writes the files.)
- **Stay quiet between taps** unless something is actively broken in a way that
  would waste the rest of the sequence — e.g. the keyboard visibly dismissed when
  confirming it does *not* was the whole point. That is worth interrupting for.
  Routine per-tap progress is not.
- **Wait for the user's own completion signal** — "done", "that's it", "ok stop"
  — then walk the stashed frames in order and report one coherent verdict.
- This changes reporting cadence only. Do **not** capture less to make batching
  easier.

## Consent

DEBUG-only and absent from release builds — not disabled in them, absent. Never
use this to observe someone who has not asked to be watched.

## Cleanup

Nothing to strip by hand; the compile flag handles it. It is safe to leave in
permanently as a standing dev utility. Stop the `Monitor` watch (`TaskStop`) when
the session ends.

## Origin

Built 2026-07-23 in an iOS project, after a keyboard-dismiss bug reproduced
reliably under a real person's taps but never under scripted Simulator taps. The
first attempt — a SwiftUI gesture plus `os_log`/`log stream` — worked, but broke
a tab-bar button and lagged by seconds. The swizzle-and-socket design replaced
it the same day.

Used again that evening against a physical device, where the same bug class only
ever reproduced. The instrumentation needed zero changes; only the watching half
did. The `iproxy`/UDID mismatch, the stale-port squatter, and the `nc` stdin-EOF
finding all come from that session, as does the stash-and-batch reporting cadence
above — requested after the first live run under per-tap narration proved
unreadable.
