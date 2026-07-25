# device-stalker

> **⚠️ Work in progress / concept.** This is an exploration, not a finished
> tool. The design is still moving and the video pipeline below has been proven
> end-to-end against synthetic recordings but not yet against a long real
> session. Expect breaking changes, unimplemented platforms, and sharp edges.
> Treat this as a lab notebook — a record of what has been tried and what was
> learned — rather than a stable API.

**Claude Code can watch itself use a browser. But can it watch *you*?**

That asymmetry is the whole idea. An agent driving a browser or a simulator sees
everything it does, because it caused all of it. The moment a *human* is the one
touching the screen, the agent goes blind — it can ask for a screenshot, and it
gets one picture of a moment it did not choose, after the moment it cared about
has passed.

device-stalker closes that gap. Every tap the human makes arrives on a local
socket the instant it happens, and the session is screen-recorded so the exact
frames around each tap can be lifted out afterwards. No video call, no screen
sharing, no asking anyone to narrate or send screenshots by hand.

It exists because some bugs only reproduce under a real person's hands. Scripted
taps hit the same coordinates every time with machine timing; humans hesitate,
overshoot, tap twice, and swipe when you assumed they would tap. If a bug needs
that, you need to watch it happen.

Named for what it does. This is the same trick creepy analytics SDKs (Firebase,
Mixpanel, Amplitude) use to silently track every tap — except local-only,
DEBUG-only, compiled out of release builds, and entirely in service of watching
a debugging session you are already part of.

> **Consent is the whole design.** This ships in DEBUG builds only and is absent
> from the shipped binary — not disabled in it, *absent* from it. It can start a
> screen recording on command from anything that connects to its socket. Do not
> use it to observe anyone who has not asked you to watch.

---

## The shape of it

1. **Instrument** — hook the platform's lowest-level interaction dispatch point
   and broadcast `(kind, coordinates, timestamp)` for every interaction.
2. **Transport** — a local socket. Not a log pipeline; those buffer for seconds,
   which destroys the liveness this exists for.
3. **Record** — screen-record the whole session rather than trying to photograph
   individual taps.
4. **Reconcile** — afterwards, place every tap on the video's clock and lift the
   frames around it.
5. **Strip** — the whole thing sits behind the platform's debug-only compile
   flag.

## Why a recording, and not a screenshot per tap

This is the second design. The first captured the screen on a short timer after
each touch, and every hard part of it came from one unfixable problem: **at the
instant a touch is dispatched, the thing you want to look at has not happened
yet.** Any fixed delay before capturing is a bet on how long this particular app
takes to show the result. Bet short and you photograph the pre-tap screen; bet
long and you photograph the screen after the animation you wanted to see. There
is no correct constant, because "how long until this tap's effect is visible" is
a property of the app, not of the tap.

A recording does not bet. Every frame is there, and which one you want is decided
afterwards on a machine where compute is free. You also get a *window* around
each tap instead of one gamble at one instant — which is the difference between
seeing a transition and seeing only its endpoints.

It also deletes most of the old implementation. The settle delay, the
capture-in-flight drop guard, the off-main JPEG encode, the reduced render scale,
and the delivery flash that told the human it was safe to tap again were all
machinery for making per-tap capture survivable. None of them exist any more.

**What it costs: pixels are no longer live.** Taps still stream in real time —
that half is as cheap as it ever was — but no imagery arrives until the recording
stops. If you need live pixels, this is the wrong tool, and the git history has
the old one.

## The clock problem, and the slate

Taps are timestamped by the device's clock. Frames are addressed by offset into a
video file. **Nothing intrinsically relates the two**, because a recorder does not
begin recording at the moment you ask it to. `RPScreenRecorder` takes a variable,
unadvertised moment to spin up; `xcrun simctl io recordVideo` is worse. Assuming
"video t=0 is when I sent the start command" is wrong by a few hundred
milliseconds, which at 60fps is tens of frames — comfortably enough to land on
the wrong side of the transition you were trying to see.

So do what film does: **put a slate in the recording.** The device paints the
whole screen pure magenta for a quarter second and reports the device timestamp
of the frame that did it. That single event is dated in both clocks at once — the
device's, and the video's, where it is found again by colour. One anchor gives an
offset:

```
video_time(tap) = slate_video_time + (tap_device_time - slate_device_time)
```

A second slate just before the recording stops also gives a *rate*, which catches
the recorder's timebase running fast or slow against the device clock over a long
session. That is a real effect, not a theoretical one: recorders drop frames under
load, and the resulting file's duration does not match wall time.

Three details that matter:

- **The slate is timestamped in a `CATransaction` completion block**, not when the
  view is added. What needs dating is when the pixels were committed for display,
  not when the code ran. Timestamping early biases the anchor by the render
  latency — a constant error smeared across every extracted frame in the session.
- **Pure magenta**, because both chroma channels are pinned at the extreme, so it
  survives h264 at any bitrate and any downscale the reader applies while hunting
  for it. Real interfaces essentially never fill a screen with it.
- **Detection requires a supermajority of magenta pixels, not a magenta average.**
  A full-screen slate is not entirely magenta in practice — the status bar, the
  notch cutout and the black rounded corners all survive on top of it.

**No host clock is involved anywhere in this.** Nothing depends on the device and
the watching machine agreeing about time, which over USB they do not.

## What it measures out at

Numbers from real Simulator sessions against [`testbench/`](testbench), a
wireframe app whose Clock screen renders `CADisplayLink.targetTimestamp` — so an
extracted frame *states its own device timestamp* and accuracy is arithmetic
rather than eyeballing.

| | Simulator (`simctl`) | Physical device (ReplayKit) |
|---|---|---|
| frame placement error | **+1 to +25ms** | **+29 to +46ms** |
| systematic bias | ~**+8ms** | ~**+39ms** |
| spread around the bias | ±8ms | ±8ms |
| recording | native 1206×2622, 60fps | downscaled 884×1920, ~46fps |
| slate detection | 2 of 2, every run | 2 of 2, once drawn in the right window |
| measured timebase drift | −7ms/41s · +4ms/15s · −4ms/301s | +2ms/58s |

On both, the **spread** is frame quantization — ±8ms is half a frame. What differs
is the bias. The Simulator's ~+8ms is just ffmpeg returning the frame at-or-after
the seek. The device's ~+39ms is that plus ReplayKit's capture pipeline lagging
the display commit that the slate timestamps. Both are under two frames, and both
are consistent enough to subtract if you need better.

Cross-checked a second way, against a clock the pipeline has no access to: for a
button that changes the screen 800ms after the touch, the app self-reported
firing 827ms after the wire's `TAP` timestamp, and the video's ARMED→FIRED
transition was bracketed between 0.80s and 0.85s. The pipeline agrees with the
app's own clock, not merely with itself.

**What a fixed capture delay would have done with the same data.** Four buttons
that change the screen 0/100/300/800ms after the tap, six offsets extracted from
one recording:

| button | −0.10 | +0.05 | +0.15 | +0.35 | +0.60 | +0.90 |
|---|---|---|---|---|---|---|
| **0 ms** | FIRED | ARMED | FIRED | FIRED | FIRED | FIRED |
| **100 ms** | FIRED | ARMED | FIRED | FIRED | FIRED | FIRED |
| **300 ms** | FIRED | ARMED | ARMED | FIRED | FIRED | FIRED |
| **800 ms** | ARMED | ARMED | ARMED | ARMED | ARMED | FIRED |

Read the diagonal: the offset at which FIRED *first* appears is each button's
actual latency, recovered from the video. A single screenshot gives you one cell
of that table and no way to know which. At +0.05 you would conclude nothing ever
fires; at +0.15, that two of the buttons are broken; at +0.90, that all four
behave identically.

The −0.10 column is the sharpest warning, and was not anticipated: it reads
FIRED for three of the four buttons, because the *previous* tap's state was still
on screen. **A single post-tap screenshot cannot distinguish "this tap caused it"
from "the last one did."** A window can.

## Quickstart (iOS / SwiftUI, the validated path)

Drop [`swift/DeviceStalker.swift`](swift/DeviceStalker.swift) into your app and
activate it once, early:

```swift
#if DEBUG
DeviceStalker.activate()
#endif
```

Live taps only, no recording, no dependencies beyond the stdlib:

```bash
python3 client/stalk.py
```

```
connected to localhost:51820 — live taps, Ctrl-C to stop
  screen 393x852pt @3x
  tap   1  (  196.7,   760.3)  t=48213.4471
  tap   2  (   41.0,   118.7)  t=48215.1902
```

Record a session and lift the frames (needs `ffmpeg`; `Pillow` optional, for the
touch marker):

```bash
# Simulator — the host records via simctl
python3 client/stalk.py --sim --out ./session

# Physical device — the app records via ReplayKit and sends the file back
iproxy 51820 51820 -u "$(idevice_id -l)"
python3 client/stalk.py --device --out ./session
```

Stop with Ctrl-C, or pass `--duration 60`. You end up with:

```
session/
  session.mp4
  session.json          # every tap: coordinates, device time, video time, frames
  frames/
    tap-001_-0.10s.png  # just before the tap — what was actually under the finger
    tap-001_+0.20s.png  # immediately after
    tap-001_+0.60s.png  # settled
    tap-002_-0.10s.png
    …
```

Change the window with `--offsets`. `--offsets -0.05,0.1,0.2,0.4,0.8` gives five
frames per tap; `--offsets 0.3` gives one and reproduces the old behaviour.

## Who records, and why it differs by target

| target | recorder | how the file gets here |
|---|---|---|
| **Simulator** | `xcrun simctl io booted recordVideo`, from the host | already local |
| **Physical device** | `RPScreenRecorder`, in-app | sent over the socket as a `VID` frame |

ReplayKit does not record in the Simulator, so this split is forced rather than
chosen — but it is also the better arrangement. On the Simulator, `simctl`
captures at native resolution and costs the app under test literally nothing.

### What a physical device taught us that the Simulator could not

Every one of these was invisible until the code ran on a real phone:

- **⚠️ ReplayKit does not capture a separate `UIWindow`.** The slate was drawn in
  an overlay window floated at `.alert + 1`, which works fine under `simctl`
  (it records the whole screen). On device it rendered — the `CATransaction`
  completion fired and `SYNC` went out — and a scan of the resulting 100s
  recording found **zero magenta pixels**. ReplayKit records the app's main
  window content, full stop. The slate now goes in the key window, and the
  overlay window is gone.
- **⚠️ The listener was never localhost-only**, despite the source saying so.
  `NWListener` binds every interface (`lsof` confirms `TCP *:51820`). On the
  Simulator that merely looks like the host's loopback; on a phone on Wi-Fi it
  means anyone on the network can take the tap stream and start a recording.
  Fixed by pinning `requiredLocalEndpoint` to `127.0.0.1` — note that
  `requiredInterfaceType = .loopback` does **not** do this, which was the first
  thing tried. `iproxy` is unaffected, since usbmuxd connects to the device's own
  loopback.
- **A phone rotates.** Mid-session the wire went `402x874` → `874x402` → back.
  Tap coordinates are in the point space current *at that moment*, so the client
  now keeps a `SCREEN` history and scales each tap by the geometry in force when
  it happened. Using only the last one silently misplaces every marker made in
  the other orientation.
- **A phone in a hand posts orientation notifications constantly**, including
  face-up/face-down, which change no layout. Dozens of identical `SCREEN` lines
  buried the tap stream. Now only genuine changes are announced.
- **`iproxy` needs USB.** `devicectl` will happily report a Wi-Fi-paired device as
  `connected` while `idevice_id -l` stays empty and `iproxy` cannot see it at all.

Two things about the device path specifically:

- **`stopRecording(withOutput:)` (iOS 14+) is what makes it viable at all.** The
  older API hands back an `RPPreviewViewController` for the *user* to save or
  share, which is useless when the point is to get the bytes to a machine
  automatically. With an output URL the file is simply on disk when the completion
  fires.
- **ReplayKit prompts for permission the first time**, and the recording is
  app-content only.

**`iproxy -u` wants the classic UDID, not the `devicectl` identifier.** They are
different formats and reusing the wrong one just fails:

| tool | identifier | looks like |
|---|---|---|
| `xcrun devicectl list devices` | modern UUID | `99440A85-66CB-5D38-…` |
| `idevice_id -l` / `iproxy -u` | classic UDID | `00008150-001A…` |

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

One subtlety worth keeping when porting: the tap's timestamp comes from
`UITouch.timestamp`, **not** from reading the clock inside the hook. Both are
seconds-since-boot and directly comparable with the slate's, but the touch
carries the moment the touch actually occurred, whereas reading the clock dates
the moment the framework got round to dispatching it. Under load those differ by
more than a frame, and a frame is the unit this whole design works in.

## Other platforms

The transport and the reader barely change. Three things are platform-specific:
where to hook dispatch, which local-socket primitive is idiomatic, and what can
record the screen.

| platform | hook | reach it from the host | recorder |
|---|---|---|---|
| **iOS / iPadOS** | swizzle `UIApplication.sendEvent(_:)` | direct (Simulator) · `iproxy` (device) | `simctl` · ReplayKit |
| **macOS** | swizzle `NSApplication.sendEvent(_:)` | direct | `ScreenCaptureKit` |
| **Android** | wrap `Window.Callback.dispatchTouchEvent` — forward first | `adb forward tcp:51820 tcp:51820` | `adb shell screenrecord` |
| **Web** | `addEventListener('pointerdown', h, { capture: true })` on `document` | a local WebSocket; readers attach directly | `MediaRecorder` + `getDisplayMedia` |

On Android use the `Window.Callback`, not a `View.OnTouchListener` on one view —
same reasoning as the swizzle. On web, capture-phase matters: it observes before
any element's own handler can `stopPropagation()`.

The slate is portable as-is to all of them; it only needs a way to fill the
screen with a colour and report when those pixels were committed.

## The wire protocol

Newline-delimited text in both directions, plus one length-prefixed binary frame.
The socket is bidirectional — the watcher has to be able to say "start
recording", because the alternative is an in-app record control, which then has
to be excluded from its own recording and has to live on a screen whose layout is
the thing under investigation.

```
device → watcher
  TAP x=<float> y=<float> t=<deviceTime>
  SYNC t=<deviceTime>
  SCREEN w=<points> h=<points> scale=<float> t=<deviceTime>
  REC STARTED t=<deviceTime> | REC STOPPED t=<deviceTime> | REC ERROR <text>
  VID <byteCount> <extension>\n<byteCount bytes>
  ERR <text>

watcher → device
  SYNC | REC START | REC STOP | SCREEN
```

`SCREEN` is volunteered on connect and re-sent on rotation. The watcher needs it
because tap coordinates are in screen *points* while the video is in pixels at
whatever resolution the recorder chose, and those never match. The scale factor
is derived from the extracted frame's own dimensions rather than from `ffprobe`,
because a file's stored dimensions can disagree with what ffmpeg actually emits
once display-rotation metadata is applied — and the pixels on disk are the ones
the marker has to land on.

**A text-mode line reader is only safe until a `VID` frame arrives.** `nc`, or
`socket.makefile('r')`, will try to decode video bytes as UTF-8.
[`client/stalk.py`](client/stalk.py) switches modes on the header and shares one
buffer between the two halves — necessary, because reading a line over-reads past
the newline and those surplus bytes are usually the first bytes of the video.

## The test bench

[`testbench/`](testbench) is a wireframe app built to be *measurable* rather than
pretty — the thing you point this at when changing the pipeline.

```bash
cd testbench && xcodegen generate
xcodebuild -project StalkerBench.xcodeproj -scheme StalkerBench \
  -destination "id=<udid>" -derivedDataPath ./build build
xcrun simctl install <udid> build/Build/Products/Debug-iphonesimulator/StalkerBench.app
SIMCTL_CHILD_DEVICE_STALKER_PORT=51821 xcrun simctl launch <udid> dev.devicestalker.bench
```

Three screens, each aimed at one thing the pipeline has to get right:

- **Clock** — renders `CADisplayLink.targetTimestamp`, so every frame states the
  time it was displayed. `targetTimestamp` and not `CACurrentMediaTime()` for the
  same reason the slate is stamped in a `CATransaction` completion: it dates the
  pixels, not the code. Without this the only way to check *when* an extracted
  frame was taken is to trust the pipeline being tested, which is circular.
- **Delays** — 0/100/300/800ms buttons; produces the table above.
- **Regression** — one of every control the swizzle could plausibly break, each
  with a counter. A counter that stops advancing while its control still looks
  tappable is the signal.

It has already earned its keep: the first human-driven session showed four
touches landing dead on a toggle that never flipped. `DEVICE_STALKER_DISABLE=1`
— which makes `activate()` a no-op so the *same build* can be A/B'd — showed the
toggle still dead with the swizzle and listener entirely absent, exonerating the
instrumentation. The real cause was `Toggle("", isOn:).labelsHidden()`, which
draws a perfectly normal switch whose interactive region has collapsed. That is
exactly the "looks tappable, isn't" failure a screenshot cannot show you.

## Tests

The half of this that needs no device is covered, and worth running after any
change to the reconciliation logic:

```bash
python3 tests/test_pipeline.py     # slate detection, clock alignment, extraction
python3 tests/test_integration.py  # the whole client flow vs. a fake device
```

Both build a synthetic "screen recording" with ffmpeg — every second a distinct
flat colour, with magenta slates at known times and a black bar standing in for
the status bar — then assert that a tap at a given device timestamp lifts the
frame that genuinely belongs to it. `test_integration.py` additionally runs the
real `stalk.py --device` against a fake device that speaks the wire protocol, so
the command sequence, the `VID` frame, the manifest and the marker placement are
all exercised without a phone.

They need `ffmpeg` and `Pillow`.

## Things already tried

Recorded so nobody re-treads them:

- **`os_log` + `log stream` instead of a socket.** Works, but several seconds of
  unified-logging buffering. Too slow to feel live.
- **⚠️ Delaying the forward call to `sendEvent`** — holding the `UIEvent` briefly
  to anchor a capture window. **Silently drops touches.** `UIEvent`/`UITouch`
  are recycled by UIKit between dispatch cycles and cannot be retained across an
  async gap and redelivered. A hard "don't", not a tuning problem. The video
  approach removes any reason to want it.
- **A screenshot per tap on a settle delay**, streamed as an `IMG` frame. The
  design this replaced; see above for why. Capturing on every touch also caused
  real main-thread contention — rapid tapping felt like a lockup, not merely
  laggy — which took an off-main encode, a drop-don't-queue guard, and a reduced
  render scale to make tolerable. All of that is now deleted rather than tuned.
- **Anchoring the video by timestamp arithmetic alone, with no slate.** Off by
  however long the recorder took to start, which is neither constant nor small.
  The slate exists because this did not work.
- **Two captures per tap, and an `RPScreenRecorder` frame buffer** matched
  against tap timestamps. The second of these was the right instinct — it is
  essentially what this design now does, except that buffering frames in-process
  is the expensive way to do it and writing a file is the cheap one.

## Verify before you rely on it

If you have input control — Simulator, emulator, headless browser — trigger one
interaction yourself and confirm an event arrives with plausible coordinates.
This catches a stale build, a port mismatch, or a listener that never started,
before someone else starts a session you cannot actually see.

**On a physical device you have no input control, so this only covers half the
pipeline — say so out loud.** Connecting proves the socket is reachable, not
that taps are being broadcast. Ask for one throwaway tap first and treat *that*
as the proof.

**Check the slate was found.** `stalk.py` reports how many slates the device
claimed versus how many it located in the video, and refuses to guess if it found
none. Zero found almost always means the recording had not actually started when
the slate was drawn — raise `--sync-delay`.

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
[Claude Code](https://claude.com/claude-code), where the agent drives the
recording and reads the extracted frames. It is one adapter, not the point —
everything above works from a plain terminal.

```bash
ln -s "$PWD/skills/device-stalker" ~/.claude/skills/device-stalker
```

## License

MIT — see [LICENSE](LICENSE).
