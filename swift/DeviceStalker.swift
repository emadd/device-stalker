//
//  DeviceStalker.swift
//  device-stalker — https://github.com/emadd/device-stalker
//
//  Drop this one file into an iOS/iPadOS app and call `DeviceStalker.activate()`
//  once, early. DEBUG-only: broadcasts every touch's coordinates *and its
//  timestamp* over a local TCP socket, and — on command from whoever is
//  watching — screen-records the session and ships the finished video back over
//  that same socket when it stops.
//
//  Someone watching (see `client/stalk.py`) ends up with a tap timeline and a
//  continuous video, and lifts the exact frames they want out of the video
//  afterwards. Nothing is captured per-tap and nothing is guessed at capture
//  time.
//
//  ── Why video, and not a screenshot per tap ────────────────────────────────
//
//  The previous design captured the screen on a timer after each touch. Every
//  hard part of it came from one unfixable problem: at the instant `sendEvent`
//  sees a touch, the thing you want to look at has not happened yet, and you
//  have to bet on a settle delay before it has. Bet short and you photograph the
//  pre-tap screen; bet long and you photograph the screen after the animation
//  you wanted to see. There is no correct constant, because "how long until this
//  tap's effect is visible" is a property of the app, not of the tap.
//
//  A recording does not bet. The frames are all there; which one you want is
//  decided later, on a machine with free compute, and you can take a *window*
//  around each tap rather than one gamble at one instant. That collapses the
//  whole capture path here — the settle delay, the in-flight drop guard, the
//  off-main JPEG encode, the delivery flash that told the human it was safe to
//  tap again — into "record, and send the file at the end."
//
//  What it costs: pixels are no longer live. Taps still stream in real time (see
//  `TAP` below, which is as cheap as it ever was), but you see no imagery until
//  the recording stops. If you need live pixels, this is the wrong tool and the
//  git history has the old one.
//
//  ── The clock problem, and the slate ───────────────────────────────────────
//
//  Taps are timestamped on the device. Frames are addressed by offset into a
//  video file. Nothing intrinsically relates the two: a recording does not begin
//  at the instant you ask it to. `RPScreenRecorder` takes a variable, unadvertised
//  moment to spin up; `xcrun simctl io recordVideo` is worse. Assuming
//  "video t=0 is when I sent the start command" is wrong by a few hundred
//  milliseconds, which at 60fps is tens of frames — more than enough to land on
//  the wrong side of the transition you were trying to see.
//
//  So do what film does: put a slate *in the recording*. `SYNC` paints the whole
//  screen a colour that does not occur in real UI (pure magenta) for a moment and
//  reports the device timestamp of the frame that did it. The watcher finds that
//  frame in the video by its colour, and now knows one (device time, video time)
//  pair. Every other tap is placed by simple arithmetic from that pair:
//
//      video_time(tap) = slate_video_time + (tap_device_time - slate_device_time)
//
//  This is deliberately immune to recording-start latency — the slate is an event
//  the *device* caused and the *video* observed, so it dates itself in both clocks
//  at once. It also means no host clock is ever involved, so nothing depends on
//  the device and the watching machine agreeing about time, which over USB they
//  do not.
//
//  The timestamp is taken in a `CATransaction` completion block rather than at
//  the moment the view is added, because what needs dating is when the pixels
//  were committed for display, not when the code ran. The residual error is
//  under one frame.
//
//  ── Threading contract ─────────────────────────────────────────────────────
//
//  **No wiring, event handling, or comms runs on the main thread.** One serial
//  queue (`device-stalker.socket`) owns the listener, every connection, the
//  inbound command buffer, all string formatting, and every byte sent. The main
//  thread is entered *only* for work that is physically impossible anywhere else
//  — reading a `UITouch`, painting the slate, driving `RPScreenRecorder`, reading
//  window bounds — and it is left again immediately.
//
//  This matters most in the touch path, which runs inside UIKit's own event
//  dispatch. Anything done there is done between the OS delivering a touch and
//  the app being able to react to it. So the swizzle extracts three `Double`s
//  from the `UITouch` (which must happen on main — `UITouch` is main-thread-only
//  and UIKit recycles it the moment dispatch returns) and hands *those* to the
//  socket queue. The formatting and the send happen there. An observer that
//  formats strings inside `sendEvent` is doing per-touch main-thread work in the
//  one place the whole design exists to keep clear.
//
//  The rule for anyone extending this: if you are about to add work to a
//  main-thread hop, ask whether it needs UIKit. If it does not, it belongs on
//  the socket queue.
//
//  ── Why the hook is a swizzle and not a SwiftUI gesture ────────────────────
//
//  The obvious approach — attach a passive `.simultaneousGesture(
//  SpatialTapGesture())` at the app-root view — is a trap. Even a gesture
//  declared "observe without consuming" can perturb hit-testing and gesture
//  resolution for unrelated elements elsewhere in the tree. Confirmed
//  empirically: a root-level `SpatialTapGesture` silently broke a tab-bar
//  button several layers away. No warning, no crash — the button just stopped
//  responding, and it came back the moment the gesture was removed.
//
//  Swizzling `UIApplication.sendEvent(_:)` — the same technique analytics SDKs
//  use for automatic tap tracking — observes every touch at the UIKit dispatch
//  level, unconditionally forwarding to the original implementation. It cannot
//  consume, redirect, or delay a touch; SwiftUI's gesture recognition never
//  knows the observer exists.
//
//  ── Things already tried, so nobody re-treads them ─────────────────────────
//
//  * `os_log` + `log stream` instead of a socket: works, but several seconds of
//    unified-logging buffering. Too slow to feel live.
//
//  * ⚠️ DELAYING the forward call to `sendEvent` (holding the `UIEvent` briefly
//    to anchor a capture window): **silently drops touches.** `UIEvent` and
//    `UITouch` are recycled by UIKit between dispatch cycles and are not safe
//    to retain across an async gap and redeliver. A hard "don't", not a tuning
//    problem. The video approach removes any reason to want this.
//
//  * A screenshot per tap, on a settle delay, streamed as an `IMG` frame. This
//    is what the video approach replaces; see the reasoning above. It also cost
//    real main-thread contention — rapid tapping felt like a lockup — which
//    took an off-main encode, a capture-in-flight drop guard, and a reduced
//    render scale to make tolerable. All of that is now gone rather than tuned.
//
//  * Anchoring the video by timestamp arithmetic alone, with no slate. Off by
//    however long the recorder took to start, which is neither constant nor
//    small. The slate exists because this did not work.
//

#if DEBUG && canImport(UIKit)
import UIKit
import Network
import ReplayKit
import os

private let stalkerLog = Logger(
    subsystem: (Bundle.main.bundleIdentifier ?? "device-stalker") + ".devicestalker",
    category: "touch"
)

/// Four decimals — 0.1ms. Well under a frame at any capture rate, and short
/// enough to keep the wire lines readable by eye.
@inline(__always)
private func stalkerTime(_ value: TimeInterval) -> String {
    String(format: "%.4f", value)
}

/// One-shot activation for both halves (socket server + `sendEvent` swizzle).
/// Call once, early — `application(_:didFinishLaunchingWithOptions:)` or any
/// guaranteed-once startup hook.
///
/// `@MainActor` because activation installs a `UIApplication` swizzle and reads
/// window geometry. It also keeps `port` and the activation guard off the list
/// of things Swift 6 flags as unprotected global mutable state — both of the
/// callers this is designed for (`didFinishLaunchingWithOptions`, a SwiftUI
/// `App.init`) are already main-actor, so this costs nothing at the call site.
@MainActor
public enum DeviceStalker {
    private static var didActivate = false

    /// Port the listener binds. Change here *and* in whatever is reading.
    ///
    /// A stable default rather than something negotiated, because a discovered
    /// port is one more thing to go wrong in the reader. But it is genuinely
    /// only a *default*: **Simulator apps share the host's localhost**, so two
    /// instrumented apps on two different simulators collide on it — which is
    /// the normal case, not an exotic one, once there is a simulator per
    /// project or per agent.
    ///
    /// So `DEVICE_STALKER_PORT` overrides it, and a per-project number is the
    /// right answer when more than one instrumented app is alive at once:
    ///
    ///     xcrun simctl launch --console <udid> <bundle-id>   # inherits the env
    ///     SIMCTL_CHILD_DEVICE_STALKER_PORT=51821 xcrun simctl launch …
    ///
    /// If the port is already taken the bind fails, the app runs perfectly
    /// normally, and nothing broadcasts — so check the Console notice below
    /// before concluding the instrumentation is broken. `lsof -nP -iTCP:51820`
    /// names the squatter; kill it only after confirming it is a stale copy of
    /// *your* app rather than another project's live session.
    public static var port: UInt16 = {
        if let raw = ProcessInfo.processInfo.environment["DEVICE_STALKER_PORT"],
           let parsed = UInt16(raw) {
            return parsed
        }
        return 51820
    }()

    /// Set `DEVICE_STALKER_DISABLE=1` to make `activate()` a no-op without
    /// rebuilding.
    ///
    /// This exists for one specific question, which will come up: *"is
    /// device-stalker breaking my app?"* The whole justification for the
    /// swizzle over a UI-framework gesture is that it cannot perturb event
    /// handling — but that is a claim, and the failure it replaced (a control
    /// several layers away silently ceasing to respond) is invisible until you
    /// look for it. A/B-ing the instrumentation on the *same build* is the only
    /// way to answer it cleanly; rebuilding changes too much at once.
    ///
    ///     SIMCTL_CHILD_DEVICE_STALKER_DISABLE=1 xcrun simctl launch <udid> <id>
    ///
    /// If a control misbehaves with it set as well as unset, the instrumentation
    /// is exonerated and the bug is the app's or the platform's.
    public static var isDisabled: Bool {
        ProcessInfo.processInfo.environment["DEVICE_STALKER_DISABLE"] == "1"
    }

    public static func activate() {
        guard !didActivate else { return }
        guard !isDisabled else {
            stalkerLog.notice("device-stalker DISABLED via DEVICE_STALKER_DISABLE=1 — no swizzle, no listener.")
            return
        }
        didActivate = true
        // `.notice` (not `.debug`) so this persists and shows in Console without
        // special log-level configuration. The point is that it stays
        // discoverable by someone who is not whoever turned it on — in case a
        // DEBUG build with this active gets handed around and forgotten.
        stalkerLog.notice(
            "device-stalker ACTIVE — sendEvent(_:) is swizzled and a TCP listener is starting on port \(port). Screen recording can be started remotely by anything that connects. DEBUG-only dev tooling; compiled out of release builds."
        )
        StalkerSocketServer.shared.start(port: port)
        UIApplication.stalker_installSendEventSwizzle()
        StalkerGeometry.startObserving()
    }
}

// MARK: - Transport

/// Minimal local TCP server — newline-delimited text out, newline-delimited
/// commands in, plus one length-prefixed binary frame for the finished video.
/// Only ever compiled into DEBUG, only ever bound to localhost.
///
/// This is bidirectional, which the screenshot-era version was not. The watcher
/// has to be able to say "start recording" and "stop recording": the alternative
/// is an in-app record control, which then has to be excluded from its own
/// recording and has to be reachable on a screen whose layout is the thing under
/// investigation. Driving it from the socket keeps the app's UI untouched.
final class StalkerSocketServer: @unchecked Sendable {
    static let shared = StalkerSocketServer()

    private let queue = DispatchQueue(label: "device-stalker.socket")
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    /// Per-connection inbound byte buffer. Commands are newline-delimited and a
    /// TCP read is not line-aligned, so a partial command has to survive between
    /// reads.
    private var inbound: [ObjectIdentifier: Data] = [:]

    private init() {}

    func start(port: UInt16) {
        queue.async { [self] in
            guard listener == nil, let nwPort = NWEndpoint.Port(rawValue: port) else { return }
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            // **Loopback only.** Without this `NWListener` binds every
            // interface (`lsof` shows `TCP *:51820`), which on the Simulator
            // merely looks like the host's localhost — but on a physical device
            // on Wi-Fi it means anyone on the network can connect, receive every
            // touch coordinate, and start a screen recording. For a tool whose
            // entire premise is consent that is not a footnote, it is a hole.
            //
            // Costs nothing: `iproxy` reaches the device through usbmuxd, which
            // connects to 127.0.0.1 *on the device*, so the documented physical-
            // device path works unchanged. Anything that genuinely needs to
            // reach this from another machine should be forwarding a port, not
            // finding it exposed.
            //
            // `requiredInterfaceType = .loopback` does NOT do this — it was
            // tried first and `lsof` still reported `TCP *:51820`. It constrains
            // which interface traffic may use, not which address is bound.
            // Pinning `requiredLocalEndpoint` is what actually restricts the
            // bind, and the port then comes from the endpoint rather than from
            // `NWListener(on:)`.
            params.requiredLocalEndpoint = NWEndpoint.hostPort(
                host: .ipv4(.loopback), port: nwPort
            )
            guard let newListener = try? NWListener(using: params) else {
                // Worth being wordy: a failed bind is invisible from the reader's
                // side, where it looks exactly like instrumentation that was
                // never compiled in. On the Simulator the usual cause is another
                // instrumented app — possibly on a *different* simulator, since
                // they all share the host's localhost — already holding it.
                stalkerLog.error(
                    "device-stalker FAILED to bind port \(port); no taps will be broadcast. Something else is on it — `lsof -nP -iTCP:\(port)`. Simulators share the host's localhost, so this may be another project's app on another simulator; set DEVICE_STALKER_PORT to a different number rather than killing it."
                )
                return
            }
            newListener.newConnectionHandler = { [weak self] connection in
                self?.accept(connection)
            }
            newListener.start(queue: queue)
            listener = newListener
            stalkerLog.notice("device-stalker listening on port \(port).")
        }
    }

    private func accept(_ connection: NWConnection) {
        let id = ObjectIdentifier(connection)
        // A connected reader means something is actively watching every touch
        // and can start a screen recording at will — loud enough to notice in
        // Console if that is live when it should not be.
        stalkerLog.notice("device-stalker: reader connected (\(self.connections.count + 1) active).")
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .cancelled, .failed:
                self.queue.async {
                    self.connections[id] = nil
                    self.inbound[id] = nil
                }
            default:
                break
            }
        }
        connection.start(queue: queue)
        queue.async {
            self.connections[id] = connection
            self.receive(on: connection, id: id)
            // Coordinates are meaningless to the watcher without knowing the
            // space they are in — it has to scale points onto video pixels, and
            // it cannot ask. Volunteer it on connect, and again whenever it
            // changes. Hops to main because reading window geometry is UIKit.
            DispatchQueue.main.async { StalkerGeometry.announce(force: true) }
        }
    }

    /// Callbacks arrive on `queue` (the queue the connection was started on), so
    /// touching `inbound` here needs no further hop.
    private func receive(on connection: NWConnection, id: ObjectIdentifier) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.inbound[id, default: Data()].append(data)
                self.drainCommands(id)
            }
            guard !isComplete, error == nil else {
                self.connections[id] = nil
                self.inbound[id] = nil
                return
            }
            self.receive(on: connection, id: id)
        }
    }

    private func drainCommands(_ id: ObjectIdentifier) {
        guard var buffer = inbound[id] else { return }
        while let newline = buffer.firstIndex(of: UInt8(ascii: "\n")) {
            let line = String(decoding: buffer[buffer.startIndex..<newline], as: UTF8.self)
            buffer.removeSubrange(buffer.startIndex...newline)
            let command = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !command.isEmpty else { continue }
            DispatchQueue.main.async { StalkerCommands.handle(command) }
        }
        inbound[id] = buffer
    }

    /// The touch path's entry point. Takes primitives rather than a formatted
    /// line specifically so that **no string formatting happens on the main
    /// thread**: the caller is inside UIKit's event dispatch and has already
    /// done the only part that cannot move (reading the recycled `UITouch`).
    /// Everything from here — formatting, encoding, sending — is the socket
    /// queue's problem.
    func broadcastTouch(x: CGFloat, y: CGFloat, at timestamp: TimeInterval) {
        queue.async { [connections] in
            guard !connections.isEmpty else { return }
            let line = "TAP x=\(String(format: "%.1f", x)) y=\(String(format: "%.1f", y))"
                + " t=\(String(format: "%.4f", timestamp))\n"
            let data = Data(line.utf8)
            for (_, connection) in connections {
                connection.send(content: data, completion: .contentProcessed { _ in })
            }
        }
    }

    /// Same contract as `broadcastTouch`: primitives in, formatting off-main.
    func broadcastScreen(width: CGFloat, height: CGFloat,
                         scale: CGFloat, at timestamp: TimeInterval) {
        queue.async { [connections] in
            guard !connections.isEmpty else { return }
            let line = "SCREEN w=\(String(format: "%.1f", width))"
                + " h=\(String(format: "%.1f", height))"
                + " scale=\(String(format: "%.1f", scale))"
                + " t=\(String(format: "%.4f", timestamp))\n"
            let data = Data(line.utf8)
            for (_, connection) in connections {
                connection.send(content: data, completion: .contentProcessed { _ in })
            }
        }
    }

    /// Fire-and-forget to every connected reader. Safe from any thread; the
    /// send itself always happens on the socket queue, never the caller's.
    func broadcast(_ line: String) {
        queue.async { [connections] in
            let data = Data((line + "\n").utf8)
            for (_, connection) in connections {
                connection.send(content: data, completion: .contentProcessed { _ in })
            }
        }
    }

    /// A length-prefixed binary payload behind a newline-terminated text header,
    /// so it composes with the line protocol on the same stream. Used for the
    /// finished recording: `VID <byteCount> <extension>\n<byteCount bytes>`.
    ///
    /// The whole file is sent as one `Data`. A long session's mp4 is tens of
    /// megabytes, which is a real but survivable memory spike on a modern device,
    /// and it happens exactly once at the end of a session rather than per tap.
    /// Chunking it would be strictly better and is deliberately not done yet.
    func broadcastBinary(header: String, payload: Data) {
        queue.async { [connections] in
            let headerData = Data((header + "\n").utf8)
            for (_, connection) in connections {
                connection.send(content: headerData, completion: .contentProcessed { _ in })
                connection.send(content: payload, completion: .contentProcessed { _ in })
            }
        }
    }
}

// MARK: - Commands

/// The watcher's half of the conversation. Everything here runs on the main
/// actor because all of it touches UIKit or ReplayKit.
@MainActor
private enum StalkerCommands {
    static func handle(_ command: String) {
        switch command.uppercased() {
        case "SYNC":
            StalkerSlate.flash()
        case "REC START":
            StalkerRecorder.start()
        case "REC STOP":
            StalkerRecorder.stop()
        case "SCREEN":
            StalkerGeometry.announce()
        default:
            StalkerSocketServer.shared.broadcast("ERR unknown command \(command)")
        }
    }
}

// MARK: - Geometry

/// Broadcasts the coordinate space taps are reported in. The watcher needs this
/// to place a tap onto a video frame, because the video's pixel dimensions are
/// its own business — `simctl` records at native device resolution, ReplayKit
/// picks its own, and neither matches the point space `location(in: nil)` uses.
/// Re-announced on rotation, since that changes the mapping mid-session.
@MainActor
private enum StalkerGeometry {
    static func startObserving() {
        NotificationCenter.default.addObserver(
            forName: UIDevice.orientationDidChangeNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated { announce() }
        }
    }

    /// Last size announced, so unchanged repeats can be dropped.
    private static var lastAnnounced: CGSize?

    /// Reads the geometry on main because that is the only place UIKit will
    /// hand it over, then leaves immediately — the formatting and the send are
    /// the socket queue's, same as every other line.
    ///
    /// `force` is for the connect-time announce, which must go out even though
    /// nothing has changed — a reader that just attached has no geometry at all.
    static func announce(force: Bool = false) {
        guard let window = StalkerWindows.keyWindow() else { return }
        let size = window.bounds.size
        // A phone in someone's hand posts `orientationDidChangeNotification`
        // constantly, including face-up and face-down, which do not change the
        // layout at all. Measured on a real device: dozens of identical SCREEN
        // lines in a one-minute session, burying the tap stream they share with.
        // Only a genuine change is worth a line.
        if !force, let last = lastAnnounced, last == size { return }
        lastAnnounced = size
        StalkerSocketServer.shared.broadcastScreen(
            width: size.width, height: size.height,
            scale: window.screen.scale, at: CACurrentMediaTime()
        )
    }
}

// MARK: - Windows

@MainActor
private enum StalkerWindows {
    static func scene() -> UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
    }

    static func keyWindow() -> UIWindow? {
        guard let scene = scene() else { return nil }
        return scene.windows.first(where: \.isKeyWindow) ?? scene.windows.first
    }
}

// MARK: - Slate

/// The clapperboard. Paints the screen a colour real UI does not contain, and
/// timestamps the frame that did it — see this file's header for why the whole
/// approach depends on this.
@MainActor
private enum StalkerSlate {
    /// Pure magenta: both chroma channels pinned at the extreme, which is why it
    /// survives h264 at any bitrate and any downscale the watcher applies while
    /// hunting for it. Real interfaces essentially never fill a screen with it.
    /// Must stay in step with `SLATE_RGB` in `client/stalk.py`.
    private static let colour = UIColor(red: 1, green: 0, blue: 1, alpha: 1)

    /// Long enough that no plausible capture rate can miss it (15 frames at
    /// 60fps, 7 at 30) and that a dropped frame or two costs nothing. Short
    /// enough to read as a blink.
    private static let duration: TimeInterval = 0.25

    static func flash() {
        // **The app's own key window, not a separate overlay window.**
        //
        // Measured on a physical iPhone: `RPScreenRecorder` does not capture a
        // `UIWindow` the app floats above its own at `.alert + 1`. The slate
        // rendered — the CATransaction completion fired and `SYNC` went out —
        // and a scan of the resulting 100s recording found zero magenta pixels
        // anywhere. ReplayKit records the app's main window content, and an
        // extra window is simply not in it. The whole clock-sync scheme depends
        // on the slate being *in the file*, so it has to go where the recorder
        // is looking.
        //
        // The overlay window survives for nothing else now and is gone. Adding
        // the slate as a plain subview of the key window is inert: an explicit
        // frame rather than autolayout, so it cannot disturb the app's own
        // layout, and `isUserInteractionEnabled = false` so it cannot take a
        // touch — the same non-interference contract the swizzle honours.
        guard let window = StalkerWindows.keyWindow() else {
            StalkerSocketServer.shared.broadcast("ERR no window to draw the slate on")
            return
        }
        let view = UIView(frame: window.bounds)
        view.backgroundColor = colour
        view.isUserInteractionEnabled = false
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]

        // Date the *pixels*, not the code. The completion block runs after the
        // transaction this `addSubview` belongs to has been committed for
        // display, so it corresponds to the frame the recorder actually saw.
        // Timestamping before the commit would bias the anchor early by the
        // render latency — a constant error smeared across every extracted
        // frame in the session.
        CATransaction.begin()
        CATransaction.setCompletionBlock {
            StalkerSocketServer.shared.broadcast("SYNC t=\(stalkerTime(CACurrentMediaTime()))")
        }
        window.addSubview(view)
        CATransaction.commit()

        DispatchQueue.main.asyncAfter(deadline: .now() + duration) {
            view.removeFromSuperview()
        }
    }
}

// MARK: - Recorder

/// In-app screen recording via ReplayKit, driven from the socket.
///
/// `stopRecording(withOutput:)` (iOS 14+) is what makes this viable at all: the
/// older API hands you an `RPPreviewViewController` for the *user* to save or
/// share, which is useless when the point is to get the bytes to a machine
/// automatically. With an output URL the file is simply on disk when the
/// completion fires.
@MainActor
private enum StalkerRecorder {
    static func start() {
        let recorder = RPScreenRecorder.shared()
        guard recorder.isAvailable else {
            // The Simulator is the overwhelmingly common cause: ReplayKit does
            // not record there. That is not a failure to work around in the app
            // — the host can record the Simulator directly, and far better.
            StalkerSocketServer.shared.broadcast(
                "REC ERROR unavailable — ReplayKit does not record in the Simulator; record from the host with `xcrun simctl io booted recordVideo` (stalk.py --sim does this)"
            )
            return
        }
        guard !recorder.isRecording else {
            StalkerSocketServer.shared.broadcast("REC ERROR already recording")
            return
        }
        recorder.isMicrophoneEnabled = false
        recorder.startRecording { error in
            DispatchQueue.main.async {
                if let error {
                    StalkerSocketServer.shared.broadcast("REC ERROR \(error.localizedDescription)")
                    return
                }
                StalkerSocketServer.shared.broadcast("REC STARTED t=\(stalkerTime(CACurrentMediaTime()))")
                // Slate immediately, from inside the start completion — the
                // recorder is running by the time this fires, so the slate is
                // guaranteed to be inside the file rather than racing its first
                // frame.
                StalkerSlate.flash()
            }
        }
    }

    static func stop() {
        let recorder = RPScreenRecorder.shared()
        guard recorder.isRecording else {
            StalkerSocketServer.shared.broadcast("REC ERROR not recording")
            return
        }
        // Fresh UUID every time: `stopRecording(withOutput:)` fails rather than
        // overwrites if something is already at the URL.
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("device-stalker-\(UUID().uuidString).mp4")
        recorder.stopRecording(withOutput: url) { error in
            DispatchQueue.main.async {
                if let error {
                    StalkerSocketServer.shared.broadcast("REC ERROR \(error.localizedDescription)")
                    return
                }
                StalkerSocketServer.shared.broadcast("REC STOPPED t=\(stalkerTime(CACurrentMediaTime()))")
                // Reading and sending tens of megabytes has no business on the
                // main thread, and by here nothing left to do touches UIKit.
                DispatchQueue.global(qos: .utility).async {
                    defer { try? FileManager.default.removeItem(at: url) }
                    guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else {
                        StalkerSocketServer.shared.broadcast("REC ERROR could not read the finished recording")
                        return
                    }
                    StalkerSocketServer.shared.broadcastBinary(
                        header: "VID \(data.count) mp4",
                        payload: data
                    )
                }
            }
        }
    }
}

// MARK: - The hook

extension UIApplication {
    /// `method_exchangeImplementations` makes each selector's IMP call the
    /// *other* one — so `stalker_sendEvent`'s own call to
    /// `self.stalker_sendEvent(event)` invokes the ORIGINAL `sendEvent` after
    /// the swap. The idempotency guard lives in `DeviceStalker.activate()`.
    fileprivate static func stalker_installSendEventSwizzle() {
        guard
            let original = class_getInstanceMethod(UIApplication.self, #selector(sendEvent(_:))),
            let swizzled = class_getInstanceMethod(UIApplication.self, #selector(stalker_sendEvent(_:)))
        else { return }
        method_exchangeImplementations(original, swizzled)
    }

    @objc private func stalker_sendEvent(_ event: UIEvent) {
        // Post-swizzle this call is the real `sendEvent` — always forwarded,
        // unconditionally and synchronously. Observation never blocks or delays
        // delivery. (A delayed-forward variant was tried and reverted; see this
        // file's header. Do not reintroduce a delay here.)
        self.stalker_sendEvent(event)
        guard let touches = event.allTouches else { return }
        for touch in touches where touch.phase == .began {
            // Read the three values off the touch and get out. `UITouch` is
            // main-thread-only and UIKit recycles it as soon as dispatch
            // returns, so this much genuinely cannot move — but it is also all
            // that cannot move. Formatting and sending happen on the socket
            // queue; see the threading contract in this file's header.
            //
            // `location(in: nil)` — the touch's own window's coordinate space,
            // i.e. raw screen points, with no safe-area offset to account for.
            //
            // `touch.timestamp`, not `CACurrentMediaTime()`. Both are seconds
            // since boot and directly comparable — including with the slate's —
            // but the touch carries the moment the touch actually occurred,
            // whereas reading the clock here dates the moment UIKit got round to
            // dispatching it. Under load those differ by more than a frame, and
            // a frame is the unit this whole design works in.
            let point = touch.location(in: nil)
            StalkerSocketServer.shared.broadcastTouch(
                x: point.x, y: point.y, at: touch.timestamp
            )
        }
    }
}
#endif
