//
//  StalkerBenchApp.swift
//  StalkerBench — the test bench for device-stalker
//
//  A deliberately plain wireframe app whose only job is to be *measurable*.
//  Three screens, each aimed at one thing the recording pipeline has to get
//  right:
//
//    Clock       — every frame states its own display timestamp, in the same
//                  clock device-stalker timestamps taps with. A frame lifted
//                  out of the video therefore says what time it is, so the
//                  end-to-end error is readable off the image in milliseconds
//                  rather than eyeballed.
//    Delays      — state changes on a controlled delay after the tap, which is
//                  the exact thing a single settle delay cannot cope with.
//    Regression  — the controls the swizzle is most likely to have broken.
//
//  Wireframe on purpose: monochrome, monospaced, hard edges. Nothing here
//  should be pretty enough to distract from whether the numbers line up.
//

import SwiftUI

@main
struct StalkerBenchApp: App {
    init() {
        #if DEBUG
        DeviceStalker.activate()
        #endif
    }

    var body: some Scene {
        WindowGroup {
            RootView()
        }
    }
}

struct RootView: View {
    var body: some View {
        TabView {
            ClockView()
                .tabItem { Label("Clock", systemImage: "clock") }
                .accessibilityIdentifier("tab.clock")
            DelaysView()
                .tabItem { Label("Delays", systemImage: "timer") }
                .accessibilityIdentifier("tab.delays")
            RegressionView()
                .tabItem { Label("Regression", systemImage: "checklist") }
                .accessibilityIdentifier("tab.regression")
        }
        // The tab bar is itself part of the test. The documented failure mode
        // of the naive gesture-based approach was a tab-bar button several
        // layers away from the observer silently ceasing to respond — so the
        // bench must have one, and it must be exercised.
        .tint(.primary)
    }
}

// MARK: - Wireframe furniture

/// A hard-edged bordered panel. No shadows, no rounding beyond a hairline —
/// anything soft makes it harder to tell one extracted frame from the next.
struct Panel<Content: View>: View {
    var title: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title.uppercased())
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(.secondary)
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .overlay(Rectangle().stroke(Color.primary.opacity(0.35), lineWidth: 1))
    }
}
