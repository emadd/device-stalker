//
//  DelaysView.swift
//  StalkerBench
//
//  The settle-delay torture test — a direct demonstration of why the old
//  screenshot-per-tap design could not work.
//
//  Each button changes the screen a controlled number of milliseconds after the
//  touch that triggered it. A single fixed capture delay cannot be right for all
//  four: capture at +50ms and the 800ms button still reads ARMED; capture at
//  +900ms and the 0ms button's FIRED state has already timed out back to IDLE.
//  There is no constant that photographs all four correctly, which is the whole
//  argument for recording and choosing frames afterwards.
//
//  With `--offsets` covering the range, one recording answers for all of them.
//

import SwiftUI

enum FireState {
    case idle, armed, fired
}

struct DelaysView: View {
    private let delays: [Int] = [0, 100, 300, 800]

    @State private var state: FireState = .idle
    @State private var chosenDelay: Int = 0
    @State private var tappedAt: Double = 0
    @State private var firedAt: Double = 0
    @State private var pending: Task<Void, Never>?
    @StateObject private var clock = FrameClock()

    var body: some View {
        VStack(spacing: 14) {
            // Every screen that gets measured has to date its own frames.
            // Without this the only way to tell *when* an extracted frame was
            // taken is to trust the pipeline being tested, which is circular —
            // and it cost a genuinely confusing hour when the ARMED/FIRED
            // timeline in the video disagreed with the app's own numbers and
            // there was no way to tell which one was lying.
            Text(String(format: "%.3f", clock.displayTime))
                .font(.system(size: 26, weight: .bold, design: .monospaced))
                .monospacedDigit()
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("delays.clock")
            // The status band is deliberately enormous and high-contrast: an
            // extracted frame has to be classifiable at a glance, including in a
            // downscaled thumbnail, without reading any text.
            ZStack {
                Rectangle()
                    .fill(state == .fired ? Color.primary : Color.clear)
                Rectangle()
                    .stroke(Color.primary, lineWidth: state == .armed ? 6 : 2)
                Text(label)
                    .font(.system(size: 44, weight: .heavy, design: .monospaced))
                    .foregroundStyle(state == .fired ? Color(uiColor: .systemBackground)
                                                     : Color.primary)
            }
            .frame(height: 150)
            .accessibilityIdentifier("delays.status")

            Panel(title: "timing") {
                VStack(alignment: .leading, spacing: 3) {
                    Text("delay    \(chosenDelay) ms")
                    Text("tapped   \(tappedAt > 0 ? String(format: "%.3f", tappedAt) : "—")")
                    Text("fired    \(firedAt > 0 ? String(format: "%.3f", firedAt) : "—")")
                    Text("actual   \(firedAt > 0 ? String(format: "%.0f ms", (firedAt - tappedAt) * 1000) : "—")")
                }
                .font(.system(size: 15, design: .monospaced))
            }

            Panel(title: "fire after") {
                HStack(spacing: 8) {
                    ForEach(delays, id: \.self) { delay in
                        Button {
                            fire(after: delay)
                        } label: {
                            Text("\(delay)")
                                .font(.system(size: 18, weight: .bold, design: .monospaced))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 16)
                                .overlay(Rectangle().stroke(Color.primary, lineWidth: 2))
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("delays.fire.\(delay)")
                    }
                }
            }

            Text("ms after the tap before the band changes")
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(.secondary)

            Spacer()
        }
        .padding(16)
        .onAppear { clock.start() }
        .onDisappear { clock.stop() }
    }

    private var label: String {
        switch state {
        case .idle: return "IDLE"
        case .armed: return "ARMED"
        case .fired: return "FIRED"
        }
    }

    private func fire(after milliseconds: Int) {
        pending?.cancel()
        chosenDelay = milliseconds
        tappedAt = CACurrentMediaTime()
        firedAt = 0
        state = .armed

        pending = Task { @MainActor in
            if milliseconds > 0 {
                try? await Task.sleep(for: .milliseconds(milliseconds))
                if Task.isCancelled { return }
            }
            firedAt = CACurrentMediaTime()
            state = .fired

            // Return to idle so the next run starts from a known state — and so
            // that a capture taken too late is visibly *wrong* rather than
            // ambiguously right.
            try? await Task.sleep(for: .milliseconds(1500))
            if Task.isCancelled { return }
            state = .idle
        }
    }
}
