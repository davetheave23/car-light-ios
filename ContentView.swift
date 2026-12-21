import SwiftUI
import UIKit

struct ContentView: View {
    @EnvironmentObject var led: LEDController

    private let presets: [Color] = [
        .red,
        Color(red: 1.0, green: 0.42, blue: 0.0),
        .yellow,
        .green,
        .cyan,
        .blue,
        .purple,
        Color(red: 1.0, green: 0.0, blue: 0.5),
        .white
    ]

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                statusRow
                connectCard
                modeCard
                colorCard
                if led.mode == .fade || led.mode == .switchMode {
                    paletteCard
                }
                if led.mode == .music {
                    musicCard
                }
                if led.mode == .fade || led.mode == .switchMode {
                    speedCard
                }
                brightnessCard
            }
            .padding(16)
        }
        .background(Color(red: 0.04, green: 0.05, blue: 0.07).ignoresSafeArea())
        .preferredColorScheme(.dark)
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
    }

    // MARK: - Cards

    private var statusRow: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(led.isConnected ? Color.green : Color.orange)
                .frame(width: 12, height: 12)
            Text(led.status)
                .font(.subheadline)
            Spacer()
        }
        .padding(.horizontal, 4)
    }

    private var connectCard: some View {
        card("Connection") {
            Button {
                if led.isConnected { led.disconnect() } else { led.connect() }
            } label: {
                Text(led.isConnected ? "Disconnect" : "Connect")
                    .font(.title3.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 56)
            }
            .buttonStyle(.borderedProminent)
            .tint(led.isConnected ? Color.red : Color.accentColor)

            Text("Force-close LotusLanternX first. The light kit only accepts one connection at a time.")
                .font(.footnote)
                .foregroundColor(.secondary)

            if !led.isConnected && !led.seenNames.isEmpty {
                Text("Nearby: " + led.seenNames.joined(separator: ", "))
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
        }
    }

    private var modeCard: some View {
        card("Mode") {
            Picker("Mode", selection: Binding(
                get: { led.mode },
                set: { led.setMode($0) }
            )) {
                ForEach(LightMode.allCases) { m in
                    Text(m.title).tag(m)
                }
            }
            .pickerStyle(.segmented)

            Text(led.mode.hint)
                .font(.footnote)
                .foregroundColor(.secondary)
        }
    }

    private var colorCard: some View {
        card("Color") {
            ColorPicker("Pick a color", selection: $led.pickerColor, supportsOpacity: false)
                .font(.headline)
                .frame(minHeight: 44)

            HStack(spacing: 8) {
                ForEach(0..<presets.count, id: \.self) { i in
                    Button {
                        led.pickerColor = presets[i]
                    } label: {
                        Circle()
                            .fill(presets[i])
                            .aspectRatio(1, contentMode: .fit)
                            .overlay(Circle().stroke(Color.white.opacity(0.3), lineWidth: 2))
                    }
                }
            }
        }
    }

    private var paletteCard: some View {
        card("Colors in loop  \(led.palette.count)/8") {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 4), spacing: 10) {
                ForEach(Array(led.palette.enumerated()), id: \.offset) { pair in
                    Button {
                        led.removePaletteColor(at: pair.offset)
                    } label: {
                        Circle()
                            .fill(pair.element)
                            .frame(height: 52)
                            .overlay(Circle().stroke(Color.white.opacity(0.3), lineWidth: 2))
                            .overlay(
                                Text("\u{00D7}")
                                    .font(.title3.weight(.bold))
                                    .foregroundColor(.white)
                                    .shadow(radius: 2)
                            )
                    }
                }
            }

            Button {
                led.addPaletteColor()
            } label: {
                Text("+ Add current color")
                    .font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 50)
            }
            .buttonStyle(.bordered)
            .disabled(!led.canAddPaletteColor)

            Text(paletteHint)
                .font(.footnote)
                .foregroundColor(.secondary)
        }
    }

    private var musicCard: some View {
        card("Music") {
            if led.isMusicMode {
                ProgressView(value: Double(led.level))
                    .tint(.green)
            } else {
                Button {
                    led.startMusic()
                } label: {
                    Text("Start microphone")
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: 50)
                }
                .buttonStyle(.borderedProminent)

                Text("Microphone is off, so the lights hold a steady color. Tap to start or retry.")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }

            sliderRow("Sensitivity", value: $led.sensitivity, range: 0...100, percentOfOne: false)
            sliderRow("Noise gate", value: $led.gateSetting, range: 0...100, percentOfOne: false)
        }
    }

    private var speedCard: some View {
        card("Speed") {
            sliderRow("Speed", value: $led.speed, range: 0...100, percentOfOne: false)
        }
    }

    private var brightnessCard: some View {
        card("Brightness") {
            sliderRow("Brightness", value: $led.brightness, range: 0...1, percentOfOne: true)
        }
    }

    // MARK: - Helpers

    private var paletteHint: String {
        let n = led.palette.count
        if led.mode == .switchMode {
            return n < 2 ? "Add at least 2 colors to switch between." : "Tap a color to remove it."
        }
        if n == 0 { return "Empty: the current color will breathe." }
        if n == 1 { return "One color: it will breathe." }
        return "Tap a color to remove it."
    }

    private func sliderRow(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, percentOfOne: Bool) -> some View {
        let shown = percentOfOne ? Int((value.wrappedValue * 100).rounded()) : Int(value.wrappedValue.rounded())
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).font(.subheadline)
                Spacer()
                Text("\(shown)%")
                    .font(.subheadline.monospacedDigit())
                    .foregroundColor(.secondary)
            }
            Slider(value: value, in: range)
        }
    }

    private func card<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title.uppercased())
                .font(.footnote.weight(.semibold))
                .foregroundColor(.secondary)
            content()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(red: 0.08, green: 0.10, blue: 0.14))
        .cornerRadius(18)
    }
}
