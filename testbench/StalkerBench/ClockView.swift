//
//  ClockView.swift
//  StalkerBench
//
//  The measurement screen, and the reason this app exists.
//
//  It renders `CADisplayLink.targetTimestamp` — the time the frame currently
//  being prepared is expected to actually appear on the display — in large
//  monospaced digits. That is the same clock `DeviceStalker` timestamps taps
//  with (`UITouch.timestamp`, `CACurrentMediaTime()`, both seconds since boot),
//  so a frame lifted out of the recording literally states its own device
//  timestamp.
//
//  Which turns "is the frame extraction accurate?" from something you squint at
//  into arithmetic:
//
//      error = number_printed_in_frame - (tap_device_t + requested_offset)
//
//  `targetTimestamp` rather than `CACurrentMediaTime()` matters here. The latter
//  is when the display-link callback ran, roughly a frame before those pixels
//  reach the screen. Printing it would bake a constant one-frame lie into every
//  measurement — precisely the class of error the slate's CATransaction
//  timestamp exists to avoid on the other side.
//

import SwiftUI
import QuartzCore

@MainActor
final class FrameClock: NSObject, ObservableObject {
    /// Expected display time of the frame being drawn right now.
    @Published var displayTime: Double = CACurrentMediaTime()
    @Published var frameCount: Int = 0
    @Published var fps: Double = 0

    private var link: CADisplayLink?
    private var windowStart: Double = CACurrentMediaTime()
    private var windowFrames: Int = 0

    func start() {
        guard link == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stop() {
        link?.invalidate()
        link = nil
    }

    @objc private func tick(_ link: CADisplayLink) {
        displayTime = link.targetTimestamp
        frameCount += 1

        // A rolling frame rate, mostly as a health signal: if the Simulator is
        // dropping frames the recording's timebase is the next thing to doubt.
        windowFrames += 1
        let elapsed = link.targetTimestamp - windowStart
        if elapsed >= 0.5 {
            fps = Double(windowFrames) / elapsed
            windowFrames = 0
            windowStart = link.targetTimestamp
        }
    }
}

struct TapRecord: Identifiable {
    let id: Int
    let deviceTime: Double
}

struct ClockView: View {
    @StateObject private var clock = FrameClock()
    @State private var taps: [TapRecord] = []

    var body: some View {
        VStack(spacing: 14) {
            Panel(title: "display clock · CACurrentMediaTime") {
                Text(String(format: "%.3f", clock.displayTime))
                    .font(.system(size: 42, weight: .bold, design: .monospaced))
                    .monospacedDigit()
                    .minimumScaleFactor(0.5)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("clock.readout")
            }

            // A block that marches across the width once per second. The digits
            // above are authoritative, but a position is legible in a thumbnail
            // or a heavily compressed frame where small text is not — useful for
            // spotting a gross misalignment at a glance before doing any maths.
            Panel(title: "sweep · one pass per second") {
                GeometryReader { geo in
                    let phase = clock.displayTime.truncatingRemainder(dividingBy: 1.0)
                    Rectangle()
                        .fill(Color.primary)
                        .frame(width: 26)
                        .offset(x: (geo.size.width - 26) * phase)
                }
                .frame(height: 26)
                .overlay(Rectangle().stroke(Color.primary.opacity(0.25), lineWidth: 1))
            }

            Panel(title: "frames") {
                Text("#\(clock.frameCount)   \(String(format: "%.1f", clock.fps)) fps")
                    .font(.system(size: 15, design: .monospaced))
            }

            Panel(title: "taps · the app's own view") {
                if taps.isEmpty {
                    Text("tap the button below")
                        .font(.system(size: 13, design: .monospaced))
                        .foregroundStyle(.secondary)
                } else {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(taps.prefix(5)) { tap in
                            Text("\(tap.id)   \(String(format: "%.3f", tap.deviceTime))")
                                .font(.system(size: 14, design: .monospaced))
                        }
                    }
                }
            }

            // Deliberately an ordinary Button. Whatever the app records here
            // should match the `TAP t=` line that arrives on the socket for the
            // same touch — a cross-check on the wire timestamp itself, quite
            // separate from the video question.
            Button {
                taps.insert(TapRecord(id: taps.count + 1, deviceTime: CACurrentMediaTime()),
                            at: 0)
            } label: {
                Text("MARK")
                    .font(.system(size: 20, weight: .bold, design: .monospaced))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 18)
                    .overlay(Rectangle().stroke(Color.primary, lineWidth: 2))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("clock.mark")

            Spacer()
        }
        .padding(16)
        .onAppear { clock.start() }
        .onDisappear { clock.stop() }
    }
}
