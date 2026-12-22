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

            Toggle("Auto-tune", isOn: $led.autoTune)
                .font(.headline)
            Text(led.autoTune
                 ? "Learns the noise floor and loudest level of each song, so it works at any volume."
                 : "Manual: you set Sensitivity and Noise gate yourself.")
                .font(.footnote)
                .foregroundColor(.secondary)

            Picker("Band", selection: $led.band) {
                ForEach(AudioBand.allCases) { b in
                    Text(b.title).tag(b)
                }
            }
            .pickerStyle(.segmented)
            Text(led.band.hint)
                .font(.footnote)
                .foregroundColor(.secondary)

            if led.band == .full {
                valueRow("Bass / vocal balance", value: $led.vocalWeight, range: 0...100) { v in
                    if v < 40 { return "Bass" }
                    if v > 60 { return "Vocal" }
                    return "Balanced"
                }
            }

            if led.autoTune {
                Button {
                    led.recalibrate()
                } label: {
                    Text(led.calibrating ? "Calibrating..." : "Recalibrate")
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .disabled(!led.isMusicMode || led.calibrating)
                Text("Tap when the song or the volume changes a lot. It takes about 2 seconds.")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            } else {
                sliderRow("Sensitivity", value: $led.sensitivity, range: 0...100, percentOfOne: false)
                sliderRow("Noise gate", value: $led.gateSetting, range: 0...100, percentOfOne: false)
            }

            Picker("Color response", selection: $led.musicColorMode) {
                ForEach(MusicColorMode.allCases) { m in
                    Text(m.title).tag(m)
                }
            }
            .pickerStyle(.segmented)
            Text(led.musicColorMode.hint)
                .font(.footnote)
                .foregroundColor(.secondary)

            if led.musicColorMode == .shift {
                valueRow("Hue shift", value: $led.hueShift, range: 0...90) { v in "\(Int(v.rounded())) deg" }
            }
            if led.musicColorMode == .dual {
                ColorPicker("Accent color", selection: $led.accentColor, supportsOpacity: false)
                    .font(.headline)
                    .frame(minHeight: 44)
            }

            DisclosureGroup("Advanced") {
                VStack(alignment: .leading, spacing: 12) {
                    valueRow("Contrast", value: $led.contrast, range: 1...2.5) { v in
                        String(format: "%.2f", v)
                    }
                    valueRow("Attack", value: $led.attackMs, range: 1...40) { v in
                        "\(Int(v.rounded())) ms"
                    }
                    valueRow("Release", value: $led.releaseMs, range: 80...500) { v in
                        "\(Int(v.rounded())) ms"
                    }
                    valueRow("LED curve", value: $led.ledGamma, range: 1...2.2) { v in
                        v < 1.05 ? "Linear" : String(format: "%.1f", v)
                    }
                    Toggle("Max out color in Music", isOn: $led.normalizeColor)
                    Text("Scales your color so its brightest channel is 100%. Brightness then does the dimming, so a dark color can still hit full intensity.")
                        .font(.footnote)
                        .foregroundColor(.secondary)

                    Text("LED command format")
                        .font(.subheadline)
                    Picker("Command format", selection: $led.commandVariant) {
                        ForEach(CommandVariant.allCases) { v in
                            Text(v.title).tag(v)
                        }
                    }
                    .pickerStyle(.segmented)
                    Text(led.commandVariant.detail)
                        .font(.footnote.monospaced())
                        .foregroundColor(.secondary)

                    HStack(spacing: 8) {
                        Button("Test red") { led.testColorOutput(0) }
                        Button("Test green") { led.testColorOutput(1) }
                        Button("Test blue") { led.testColorOutput(2) }
                    }
                    .buttonStyle(.bordered)
                    .disabled(!led.isConnected)

                    Button("Send power-on") { led.sendPowerOn() }
                        .buttonStyle(.bordered)
                        .disabled(!led.isConnected)

                    Text("If the test colors are wrong or nothing happens, try another format. Keep the one that shows red, green, blue correctly.")
                        .font(.footnote)
                        .foregroundColor(.secondary)

                    if !led.debugText.isEmpty && led.isMusicMode {
                        Text(led.debugText)
                            .font(.caption2.monospaced())
                            .foregroundColor(.secondary)
                    }
                }
                .padding(.top, 8)
            }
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

    private func valueRow(_ title: String, value: Binding<Double>, range: ClosedRange<Double>,
                          format: @escaping (Double) -> String) -> some View {
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).font(.subheadline)
                Spacer()
                Text(format(value.wrappedValue))
                    .font(.subheadline.monospacedDigit())
                    .foregroundColor(.secondary)
            }
            Slider(value: value, in: range)
        }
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
