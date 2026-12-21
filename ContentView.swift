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
                colorCard
                musicCard
                brightnessCard
            }
            .padding(16)
        }
        .background(Color(red: 0.04, green: 0.05, blue: 0.07).ignoresSafeArea())
        .preferredColorScheme(.dark)
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
    }

    // MARK: - Pieces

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

    private var musicCard: some View {
        card("Music") {
            Toggle("Music sync (mic)", isOn: Binding(
                get: { led.isMusicMode },
                set: { led.setMusicMode($0) }
            ))
            .font(.headline)
            .frame(minHeight: 44)

            if led.isMusicMode {
                ProgressView(value: Double(led.level))
                    .tint(.green)
            }

            sliderRow("Sensitivity", value: $led.sensitivity, range: 0...100, suffix: "%")
            sliderRow("Noise gate", value: $led.gateSetting, range: 0...100, suffix: "%")
        }
    }

    private var brightnessCard: some View {
        card("Brightness") {
            sliderRow("Brightness", value: $led.brightness, range: 0...1, suffix: nil)
        }
    }

    // MARK: - Helpers

    private func sliderRow(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, suffix: String?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).font(.subheadline)
                Spacer()
                if let suffix = suffix {
                    Text("\(Int(value.wrappedValue))\(suffix)")
                        .font(.subheadline.monospacedDigit())
                        .foregroundColor(.secondary)
                } else {
                    Text("\(Int(value.wrappedValue * 100))%")
                        .font(.subheadline.monospacedDigit())
                        .foregroundColor(.secondary)
                }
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
