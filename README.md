# device-stalker

> **⚠️ Work in progress / concept.** This is an exploration, not a finished
> tool. The coordinate-only path works and has been used in anger; the
> screenshot path is rough, and the design is still moving. Expect breaking
> changes, unimplemented platforms, and sharp edges. Treat everything below as
> a lab notebook — a record of what has been tried and what was learned — rather
> than a stable API.

**Watch someone use their own app, live, from a terminal.**

Every tap they make arrives on a local socket the instant it happens — optionally
with the screenshot the device took right after that tap. No video feed, no
screen sharing, no asking them to narrate or send screenshots by hand.

It exists because some bugs only reproduce under a real person's hands. Scripted
taps hit the same coordinates every time with machine timing; humans hesitate,
overshoot, tap twice, and swipe when you assumed they would tap. If a bug needs
that, you need to watch it happen.

Named for what it does. This is the same trick creepy analytics SDKs (Firebase,
Mixpanel, Amplitude) use to silently track every tap — except local-only,
DEBUG-only, compiled out of release builds, and entirely in service of watching
a debugging session you are already part of.

> **Consent is the whole design.** This ships in DEBUG builds only and is absent
> from the shipped binary — not disabled in it, *absent* from it. Do not use it
> to observe anyone who has not asked you to watch.

---

## The shape of it

1. **Instrument** — hook the platform's lowest-level interaction dispatch point
   and broadcast `(kind, coordinates, timestamp)` for every interaction.
2. **Transport** — a local socket. Not a log pipeline; those buffer for seconds,
   which destroys the liveness this exists for.
3. **Watch** — a reader tails the socket. Each line is an event.
4. **Strip** — the whole thing sits behind the platform's debug-only compile
   flag.

## Quickstart (iOS / SwiftUI, the validated path)

Drop [`swift/DeviceStalker.swift`](swift/DeviceStalker.swift) into your app and
activate it once, early:

```swift
#if DEBUG
DeviceStalker.activate()
// DeviceStalker.captureEnabled = true   // opt in to screenshots; see Performance
#endif
```

Then watch:

```bash
# Simulator — shares the host's localhost, nothing to forward
python3 client/stalk.py

# …with screenshots written as 001.png, 002.png, …
python3 client/stalk.py --out ./shots
```

```
connected to localhost:51820
TAP x=196.7 y=760.3
TAP x=41.0 y=118.7
```

## Physical device

The instrumentation needs no changes; only the watching half does.

```bash
# libimobiledevice, over USB
iproxy 51820 51820 -u "$(idevice_id -l)"
python3 client/stalk.py
```

**`iproxy -u` wants the classic UDID, not the `devicectl` identifier.** They are
different formats and reusing the wrong one just fails:

| tool | identifier | looks like |
|---|---|---|
| `xcrun devicectl list devices` | modern UUID | `99440A85-66CB-5D38-…` |
| `idevice_id -l` / `iproxy -u` | classic UDID | `00008150-001A…` |

Screenshots on device come from `xcrun devicectl device capture screenshot`, not
`simctl` — though if you enable `captureEnabled` you do not need either, because
the device sends its own.

## Why the hook must be low-level

The first instinct is to attach a passive tap observer at the app's root view
using the UI framework's own gesture system, marked non-exclusive so it "doesn't
block anything."

**This is a trap.** Even a framework gesture declared to observe-without-
consuming can perturb hit-testing and gesture resolution for unrelated elements
elsewhere in the tree. Confirmed empirically on iOS: a root-level
`.simultaneousGesture(SpatialTapGesture())` silently broke a tab-bar button
several layers away. No warning, no crash — the button simply stopped
responding, reproducibly, and recovered the moment the gesture was removed.

Go *underneath* the UI framework instead, to the point where the OS hands an
interaction to it, and wrap that with an unconditional pass-through. On iOS that
is swizzling `UIApplication.sendEvent(_:)`. The governing rule for any platform:
**find the central event dispatch, not any individual widget's handler.**

## Other platforms

The transport and the reader barely change. Only two things are
platform-specific: where to hook dispatch, and which local-socket primitive is
idiomatic.

| platform | hook | reach it from the host |
|---|---|---|
| **iOS / iPadOS** | swizzle `UIApplication.sendEvent(_:)` | direct (Simulator) · `iproxy` (device) |
| **macOS** | swizzle `NSApplication.sendEvent(_:)` | direct |
| **Android** | wrap `Window.Callback.dispatchTouchEvent` — forward first | `adb forward tcp:51820 tcp:51820` |
| **Web** | `addEventListener('pointerdown', h, { capture: true })` on `document` | a local WebSocket; readers attach directly |

On Android use the `Window.Callback`, not a `View.OnTouchListener` on one view —
same reasoning as the swizzle. On web, capture-phase matters: it observes before
any element's own handler can `stopPropagation()`.

## The wire protocol

Newline-delimited text, plus one length-prefixed binary frame:

```
TAP x=<float> y=<float>\n
IMG <byteCount> <pixelX> <pixelY>\n<byteCount bytes of JPEG>
```

`pixelX`/`pixelY` are the touch point already converted into the captured
image's own pixel space. **The device deliberately does not draw the marker** —
that is cheap, plentiful compute on the machine doing the watching, and it keeps
the coordinates travelling with the bytes they belong to instead of being
inferred from a separately-arriving `TAP`.

**A text-mode line reader is only safe while capture is off.** `nc`, or
`socket.makefile('r')`, will try to decode JPEG bytes as UTF-8 the moment an
`IMG` frame arrives. [`client/stalk.py`](client/stalk.py) switches modes on the
header and shares one buffer between the two halves — necessary, because reading
a line over-reads past the newline and those surplus bytes are usually the first
bytes of the JPEG.

## Performance

`captureEnabled` defaults to **off**, and coordinate-only sessions cost
essentially nothing.

Turning it on was, at first, bad enough that rapid tapping felt like a lockup —
real main-thread contention, not just latency. Three things fix it, and all three
matter:

- **JPEG encoding and the socket send happen off the main thread.**
  `drawHierarchy` itself cannot move — it touches live UIKit views — but nothing
  after the `UIImage` exists needs main-thread access. This does not make a
  capture cheaper; it stops a capture's cost from blocking the run loop that has
  to dispatch the *next* touch.
- **An in-flight guard drops a capture rather than queueing it.** An unbounded
  backlog of pending captures is precisely the pile-up that caused the freeze.
- **The render is capped to 2× scale at reduced JPEG quality.** This feed needs
  to be legible, not pixel-perfect.

## Things already tried

Recorded so nobody re-treads them:

- **`os_log` + `log stream` instead of a socket.** Works, but several seconds of
  unified-logging buffering. Too slow to feel live.
- **⚠️ Delaying the forward call to `sendEvent`** — holding the `UIEvent` briefly
  to anchor the capture window. **Silently drops touches.** `UIEvent`/`UITouch`
  are recycled by UIKit between dispatch cycles and cannot be retained across an
  async gap and redelivered. A hard "don't", not a tuning problem.
- **Two captures per tap, and an `RPScreenRecorder` frame buffer** matched
  against tap timestamps. Both technically sound; both abandoned once their
  complexity outgrew the problem. Documented starting points if you ever need
  tighter sync than a flat settle delay.

## Verify before you rely on it

If you have input control — Simulator, emulator, headless browser — trigger one
interaction yourself and confirm an event arrives with plausible coordinates.
This catches a stale build, a port mismatch, or a listener that never started,
before someone else starts a session you cannot actually see.

**On a physical device you have no input control, so this only covers half the
pipeline — say so out loud.** Connecting proves the socket is reachable, not
that taps are being broadcast. Ask for one throwaway tap first and treat *that*
as the proof.

**Also check you have broken nothing else.** Avoiding a real regression is the
entire reason the hook is a dispatch-level swizzle — but re-verify it per
platform: exercise a few of the app's own interactive elements after
instrumenting, before starting a real session on top.

**A stale process can silently squat the port.** Before assuming the listener
never started: `lsof -nP -iTCP:51820`. Simulator apps share the host's localhost,
so a *previous* run of the same instrumented app can still be holding it — the
new launch then fails to bind, which looks like an instrumentation bug and is
not. Identify the squatter (`ps -p <pid> -o command`) and kill it rather than
renumbering the port; the number is meant to be a stable constant.

## Claude Code skill

[`skills/device-stalker/SKILL.md`](skills/device-stalker/SKILL.md) packages this for
[Claude Code](https://claude.com/claude-code), where the agent tails the socket
and reacts to each event. It is one adapter, not the point — everything above
works from a plain terminal.

```bash
ln -s "$PWD/skills/device-stalker" ~/.claude/skills/device-stalker
```

## License

MIT — see [LICENSE](LICENSE).
