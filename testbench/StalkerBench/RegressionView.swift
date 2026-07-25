//
//  RegressionView.swift
//  StalkerBench
//
//  The "have I broken anything?" screen.
//
//  Swizzling `UIApplication.sendEvent(_:)` is supposed to be undetectable to the
//  app — it forwards unconditionally and synchronously, and cannot consume,
//  redirect or delay a touch. That claim needs checking rather than trusting,
//  because the approach it replaced (a root-level non-consuming SwiftUI gesture)
//  looked equally harmless and silently killed a tab-bar button several layers
//  away.
//
//  So: one of each control that a broken event path would plausibly break, each
//  with its own visible counter. If a counter stops advancing while its control
//  looks tappable, the swizzle is interfering.
//
//  The keyboard cases are here specifically because the bug that originally
//  motivated device-stalker was a keyboard dismissing when it should not have.
//

import SwiftUI

struct RegressionView: View {
    @State private var buttonTaps = 0
    @State private var toggleOn = false
    @State private var toggleFlips = 0
    @State private var slider = 0.5
    @State private var text = ""
    @State private var longPresses = 0
    @State private var drags = 0
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    Panel(title: "button") {
                        HStack {
                            Button("TAP ME") { buttonTaps += 1 }
                                .font(.system(size: 16, weight: .bold, design: .monospaced))
                                .padding(.vertical, 10)
                                .padding(.horizontal, 18)
                                .overlay(Rectangle().stroke(Color.primary, lineWidth: 2))
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("regression.button")
                            Spacer()
                            Counter(buttonTaps)
                        }
                    }

                    Panel(title: "toggle") {
                        HStack {
                            Toggle("", isOn: $toggleOn)
                                .labelsHidden()
                                .onChange(of: toggleOn) { _, _ in toggleFlips += 1 }
                                .accessibilityIdentifier("regression.toggle")
                            Spacer()
                            Counter(toggleFlips)
                        }
                    }

                    Panel(title: "slider · continuous touches") {
                        Slider(value: $slider)
                            .accessibilityIdentifier("regression.slider")
                        Text(String(format: "%.2f", slider))
                            .font(.system(size: 14, design: .monospaced))
                    }

                    // The original bug's shape: a keyboard that dismissed when it
                    // should have stayed up. If the swizzle ever perturbs first
                    // responder handling, this is where it shows.
                    Panel(title: "text field · keyboard show/dismiss") {
                        TextField("type here", text: $text)
                            .textFieldStyle(.plain)
                            .font(.system(size: 16, design: .monospaced))
                            .padding(10)
                            .overlay(Rectangle().stroke(Color.primary, lineWidth: 1))
                            .focused($focused)
                            .accessibilityIdentifier("regression.textfield")
                        HStack {
                            Text(focused ? "FOCUSED" : "not focused")
                                .font(.system(size: 13, weight: .bold, design: .monospaced))
                            Spacer()
                            Button("DISMISS") { focused = false }
                                .font(.system(size: 13, design: .monospaced))
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("regression.dismiss")
                        }
                    }

                    Panel(title: "long press") {
                        HStack {
                            Rectangle()
                                .fill(Color.primary.opacity(0.08))
                                .frame(height: 46)
                                .overlay(Text("HOLD")
                                    .font(.system(size: 14, weight: .bold, design: .monospaced)))
                                .overlay(Rectangle().stroke(Color.primary, lineWidth: 1))
                                .onLongPressGesture { longPresses += 1 }
                                .accessibilityIdentifier("regression.longpress")
                            Counter(longPresses)
                        }
                    }

                    Panel(title: "drag · touches moved") {
                        HStack {
                            Rectangle()
                                .fill(Color.primary.opacity(0.08))
                                .frame(height: 46)
                                .overlay(Text("DRAG")
                                    .font(.system(size: 14, weight: .bold, design: .monospaced)))
                                .overlay(Rectangle().stroke(Color.primary, lineWidth: 1))
                                .gesture(DragGesture(minimumDistance: 8)
                                    .onEnded { _ in drags += 1 })
                                .accessibilityIdentifier("regression.drag")
                            Counter(drags)
                        }
                    }

                    Panel(title: "navigation push") {
                        NavigationLink("PUSH A SCREEN") {
                            VStack(spacing: 12) {
                                Text("PUSHED")
                                    .font(.system(size: 32, weight: .heavy, design: .monospaced))
                                Text("back-swipe from the left edge should work")
                                    .font(.system(size: 12, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                            .navigationTitle("Detail")
                        }
                        .font(.system(size: 15, weight: .bold, design: .monospaced))
                        .accessibilityIdentifier("regression.push")
                    }
                }
                .padding(16)
            }
            .navigationTitle("Regression")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}

private struct Counter: View {
    let value: Int
    init(_ value: Int) { self.value = value }

    var body: some View {
        Text("\(value)")
            .font(.system(size: 22, weight: .bold, design: .monospaced))
            .frame(minWidth: 54)
            .padding(.vertical, 6)
            .overlay(Rectangle().stroke(Color.primary.opacity(0.4), lineWidth: 1))
    }
}
