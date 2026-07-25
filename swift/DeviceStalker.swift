//
//  DeviceStalker.swift
//  device-stalker — https://github.com/emadd/device-stalker
//
//  Drop this one file into an iOS/iPadOS app and call `DeviceStalker.activate()`
//  once, early. DEBUG-only: broadcasts every touch's coordinates over a local
//  TCP socket, optionally streams the device's own on-screen pixels back over
//  that same socket a beat later, and flashes the screen once the capture has
//  actually been delivered — the cue that it is safe to make the next touch.
//
//  Someone watching (see `client/stalk.py`) gets a running trail of
//  (tap, resulting screen) pairs with nothing to request per event, instead of
//  guessing coordinates, triggering an external screenshot round-trip, or
//  asking the person driving to narrate what they just did.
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
//    unified-logging buffering. Too slow to feel live. A local TCP socket
//    delivers each tap in well under a second.
//
//  * ⚠️ DELAYING the forward call to `sendEvent` (holding the `UIEvent` briefly
//    to anchor the capture window): **silently drops touches.** `UIEvent` and
//    `UITouch` are recycled by UIKit between dispatch cycles and are not safe
//    to retain across an async gap and redeliver. This is a hard "don't", not a
//    tuning problem.
//
//  * Two captures per tap (immediate + settled), and a full `RPScreenRecorder`
//    frame buffer matched against tap timestamps: both technically sound, both
//    abandoned once their complexity (buffer management, a floating record
//    control that needed excluding from its own recording, ReplayKit's
//    permission prompt) outgrew the problem. The single-capture design below is
//    what shipped. If you ever need tighter tap-to-capture sync than a flat
//    settle delay gives, those are the documented starting points.
//
//  ── Performance ───────────────────────────────────────────────────────────
//
//  Capturing on every touch caused real, user-visible main-thread contention —
//  rapid tapping felt like a lockup, not merely laggy. Three things fix it, and
//  all three matter: `captureEnabled` defaults OFF so a coordinate-only session
//  costs nothing; JPEG encoding and the socket send are pushed off the main
//  thread (`drawHierarchy` itself cannot move — it touches live UIKit views);
//  and an in-flight guard DROPS a capture rather than queueing it, so a burst
//  of touches cannot pile up unbounded work.
//

#if DEBUG && canImport(UIKit)
import UIKit
import Network
import os

private let stalkerLog = Logger(
    subsystem: (Bundle.main.bundleIdentifier ?? "device-stalker") + ".simstalker",
    category: "touch"
)

/// One-shot activation for both halves (socket server + `sendEvent` swizzle).
/// Call once, early — `application(_:didFinishLaunchingWithOptions:)` or any
/// guaranteed-once startup hook.
public enum DeviceStalker {
    private static var didActivate = false

    /// Port the listener binds. Change here *and* in whatever is reading.
    /// Deliberately a stable constant rather than something negotiated: when a
    /// stale process squats it, the right move is to find and kill the squatter
    /// (`lsof -nP -iTCP:51820`), not to renumber around it.
    public static var port: UInt16 = 51820

    /// Screen capture specifically. The `TAP` broadcast is cheap and always on;
    /// a full `drawHierarchy` + JPEG encode on every touch is real per-tap CPU
    /// work. **Defaults to `false`** — turn it on only when the screenshots are
    /// actually wanted. The perf work described in this file's header is what
    /// makes `true` safe for a human-driven session and not just an automated
    /// one; this default is unchanged by it.
    public static var captureEnabled = false

    public static func activate() {
        guard !didActivate else { return }
        didActivate = true
        // `.notice` (not `.debug`) so this persists and shows in Console without
        // special log-level configuration. The point is that it stays
        // discoverable by someone who is not whoever turned it on — in case a
        // DEBUG build with this active gets handed around and forgotten.
        stalkerLog.notice(
            "device-stalker ACTIVE — sendEvent(_:) is swizzled and a TCP listener is starting on port \(port). DEBUG-only dev tooling; compiled out of release builds."
        )
        StalkerSocketServer.shared.start(port: port)
        UIApplication.stalker_installSendEventSwizzle()
    }
}

/// Minimal local TCP broadcaster — one line of text per tap, newline
/// terminated, to every connected reader. No handshake, no framing beyond
/// newlines, so any raw TCP client is a complete reader for the text half.
/// Only ever compiled into DEBUG, only ever bound to localhost.
final class StalkerSocketServer: @unchecked Sendable {
    static let shared = StalkerSocketServer()

    private let queue = DispatchQueue(label: "device-stalker.socket")
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NWConnection] = [:]

    private init() {}

    func start(port: UInt16) {
        queue.async { [self] in
            guard listener == nil, let nwPort = NWEndpoint.Port(rawValue: port) else { return }
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            guard let newListener = try? NWListener(using: params, on: nwPort) else {
                stalkerLog.error("device-stalker failed to bind port \(port) — is something already on it?")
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
        // A connected reader means something is actively watching every touch —
        // loud enough to notice in Console if that is live when it should not be.
        stalkerLog.notice("device-stalker: reader connected (\(self.connections.count + 1) active).")
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .cancelled, .failed:
                self?.queue.async { self?.connections[id] = nil }
            default:
                break
            }
        }
        connection.start(queue: queue)
        queue.async { self.connections[id] = connection }
    }

    /// Fire-and-forget to every connected reader. Safe from any thread.
    func broadcast(_ line: String) {
        queue.async { [connections] in
            let data = Data((line + "\n").utf8)
            for (_, connection) in connections {
                connection.send(content: data, completion: .contentProcessed { _ in })
            }
        }
    }

    /// The binary capture payload: an `IMG <byteCount> <pixelX> <pixelY>\n`
    /// text header (newline-delimited, so it composes with the line-based `TAP`
    /// protocol on one stream) followed by exactly `byteCount` JPEG bytes — no
    /// other delimiter needed since the length is explicit.
    ///
    /// The pixel coordinates are the touch point already converted into this
    /// image's own pixel scale. **The client draws the marker, not this file**:
    /// that is cheap, plentiful compute on the reading machine instead of the
    /// phone, and it keeps the coordinates travelling with the bytes they
    /// belong to rather than being inferred from a separately-arriving TAP.
    ///
    /// `completion` fires (on the main queue) only once every connected reader
    /// has been handed the full image — not when capture merely starts. That is
    /// what lets the flash mean "delivered, safe to tap again."
    func broadcastImage(_ data: Data, pixelPoint: CGPoint, completion: (@Sendable () -> Void)? = nil) {
        queue.async { [connections] in
            let header = Data(
                "IMG \(data.count) \(String(format: "%.1f", pixelPoint.x)) \(String(format: "%.1f", pixelPoint.y))\n".utf8
            )
            guard !connections.isEmpty else {
                if let completion { DispatchQueue.main.async(execute: completion) }
                return
            }
            let group = DispatchGroup()
            for (_, connection) in connections {
                group.enter()
                connection.send(content: header, completion: .contentProcessed { _ in })
                connection.send(content: data, completion: .contentProcessed { _ in group.leave() })
            }
            if let completion { group.notify(queue: .main, execute: completion) }
        }
    }
}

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
            // `location(in: nil)` — the touch's own window's coordinate space,
            // i.e. raw screen points, with no safe-area offset to account for.
            let point = touch.location(in: nil)
            StalkerSocketServer.shared.broadcast(
                "TAP x=\(String(format: "%.1f", point.x)) y=\(String(format: "%.1f", point.y))"
            )
            if DeviceStalker.captureEnabled {
                StalkerScreenCapture.captureAndSend(touchPoint: point)
            }
        }
    }
}

/// Passthrough overlay window for the flash — created once, floated above
/// everything including sheets and alerts, and permanently non-interactive so
/// it can never intercept a touch (the same non-interference contract the
/// swizzle honours). `isUserInteractionEnabled = false` on the *window* is what
/// makes UIKit's hit-testing skip it entirely; no `hitTest` override needed.
@MainActor
private enum StalkerOverlayWindow {
    private static var window: UIWindow?

    static func resolved() -> UIWindow? {
        if let window { return window }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
        else { return nil }
        let newWindow = UIWindow(windowScene: scene)
        newWindow.windowLevel = .alert + 1
        newWindow.backgroundColor = .clear
        newWindow.isUserInteractionEnabled = false
        newWindow.isHidden = false
        newWindow.rootViewController = UIViewController()
        newWindow.rootViewController?.view.backgroundColor = .clear
        window = newWindow
        return newWindow
    }
}

/// A brief full-screen flash, fired only once a captured frame has actually
/// been *sent* — the "safe to tap again" cue, not a "capture starting" one. It
/// fades fast and is never meant to land inside a captured image; nothing
/// schedules a capture around when this fires.
@MainActor
private enum StalkerFlash {
    static func fire() {
        guard let window = StalkerOverlayWindow.resolved() else { return }
        let overlay = UIView(frame: window.bounds)
        overlay.backgroundColor = UIColor.red.withAlphaComponent(0.35)
        overlay.isUserInteractionEnabled = false
        overlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        window.addSubview(overlay)
        UIView.animate(withDuration: 0.2, delay: 0, options: [.curveEaseOut],
                       animations: { overlay.alpha = 0 },
                       completion: { _ in overlay.removeFromSuperview() })
    }
}

/// Captures the app's own on-screen pixels in-process — not an external
/// `simctl`/`devicectl` screenshot — and streams them over the same socket.
/// Triggering a screenshot from the host after each tap round-trips through
/// process spawn, USB/network transfer and a disk write, on the order of a
/// second. Rendering the window hierarchy to a `UIImage` and JPEG-encoding it
/// is tens of milliseconds.
@MainActor
private enum StalkerScreenCapture {
    /// Settle delay after the touch begins, before snapshotting. The tap's own
    /// state change — the entire reason to capture — has not been processed at
    /// the instant `sendEvent` sees the touch; capturing immediately would show
    /// the pre-tap screen. Long enough for the next several run-loop turns and
    /// the first frame of a normal transition, while staying far faster than
    /// the external screenshot path it replaces.
    private static let settleDelay: TimeInterval = 0.3

    /// Capped below the device's native scale (often 3x). A smaller buffer both
    /// rasterizes faster in `drawHierarchy` — the one step stuck on the main
    /// thread — and produces less to encode and transfer. This feed needs to be
    /// legible, not pixel-perfect.
    private static let maxRenderScale: CGFloat = 2.0

    /// Lower than a naive default for the same legibility-only reasoning.
    /// `nonisolated` because it is read from the background encode queue; safe
    /// since it is an immutable constant.
    private nonisolated static let jpegCompressionQuality: CGFloat = 0.45

    /// Pile-up guard: **drop the newer capture outright, never queue it.** Every
    /// touch still broadcasts its `TAP` coordinate unconditionally; this only
    /// throttles the expensive half. An unbounded backlog of pending captures is
    /// exactly the pile-up that caused the felt "lockup" this prevents.
    ///
    /// Coalescing to the latest touch instead was considered and rejected: under
    /// a rapid burst the settle windows already overlap, so a coalesced capture
    /// would not reliably correspond to any *one* tap. Cancelling the in-flight
    /// capture in favour of the newer one was also rejected — it may already be
    /// past the expensive `drawHierarchy`, so cancelling wastes main-thread work
    /// already spent rather than the encode/send work still ahead.
    private static var captureInFlight = false

    static func captureAndSend(touchPoint: CGPoint) {
        guard !captureInFlight else { return }
        captureInFlight = true

        DispatchQueue.main.asyncAfter(deadline: .now() + settleDelay) {
            guard let (image, scale) = renderKeyWindowImage() else {
                captureInFlight = false
                return
            }
            let pixelPoint = CGPoint(x: touchPoint.x * scale, y: touchPoint.y * scale)

            // Nothing from here down needs UIKit or the main thread — `image` is
            // already fully rendered. Encoding here on the main queue would
            // re-extend exactly the window this exists to shrink.
            DispatchQueue.global(qos: .utility).async {
                guard let data = image.jpegData(compressionQuality: jpegCompressionQuality) else {
                    DispatchQueue.main.async { captureInFlight = false }
                    return
                }
                StalkerSocketServer.shared.broadcastImage(data, pixelPoint: pixelPoint) {
                    DispatchQueue.main.async {
                        StalkerFlash.fire()
                        captureInFlight = false
                    }
                }
            }
        }
    }

    /// Renders the app's key window, returning the image alongside the scale the
    /// renderer used so the caller can convert the touch point into pixel space.
    /// Encoding is deliberately the caller's job, so it can happen off-main.
    private static func renderKeyWindowImage() -> (UIImage, CGFloat)? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first,
              let window = scene.windows.first(where: \.isKeyWindow) ?? scene.windows.first
        else { return nil }
        let scale = min(window.screen.scale, maxRenderScale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        let renderer = UIGraphicsImageRenderer(bounds: window.bounds, format: format)
        let image = renderer.image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        return (image, scale)
    }
}
#endif
