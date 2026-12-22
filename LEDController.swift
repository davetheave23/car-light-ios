import SwiftUI
import UIKit
import Foundation
import Combine
import CoreBluetooth
import AVFoundation
import CoreAudio

enum LightMode: String, CaseIterable, Identifiable {
    case solid, fade, switchMode, music

    var id: String { rawValue }

    var title: String {
        switch self {
        case .solid: return "Solid"
        case .fade: return "Fade"
        case .switchMode: return "Switch"
        case .music: return "Music"
        }
    }

    var hint: String {
        switch self {
        case .solid: return "One static color."
        case .fade: return "Smooth crossfade through your colors. With one color it breathes."
        case .switchMode: return "Hard jumps between your colors. No fading."
        case .music: return "Your color pulses with the music. Auto-tune adapts to the song and the volume."
        }
    }
}

enum MusicColorMode: String, CaseIterable, Identifiable {
    case solid, shift, dual

    var id: String { rawValue }

    var title: String {
        switch self {
        case .solid: return "Solid"
        case .shift: return "Shift"
        case .dual: return "Dual"
        }
    }

    var hint: String {
        switch self {
        case .solid: return "Brightness pulses, color stays put."
        case .shift: return "Hue drifts slowly toward a shifted color as the music gets louder. Saturation is kept, so peaks never wash out to white."
        case .dual: return "Vocals and mids blend the color toward the accent color. Bass and overall level still drive brightness."
        }
    }
}

enum CommandVariant: String, CaseIterable, Identifiable {
    case a, b, c

    var id: String { rawValue }
    var title: String { rawValue.uppercased() }

    var detail: String {
        switch self {
        case .a: return "7E 00 05 03 R G B 10 EF (default)"
        case .b: return "7E 07 05 03 R G B 10 EF"
        case .c: return "7E 00 05 03 R G B 00 EF"
        }
    }

    var byte1: UInt8 { return self == .b ? 0x07 : 0x00 }
    var byte7: UInt8 { return self == .c ? 0x00 : 0x10 }
}

private typealias RGBf = (r: Float, g: Float, b: Float)

private struct SavedSettings: Codable {
    var brightness: Double?
    var speed: Double?
    var mode: String?
    var color: [Double]?
    var palette: [[Double]]?
    var autoTune: Bool?
    var band: String?
    var vocalWeight: Double?
    var sensitivity: Double?
    var gateSetting: Double?
    var contrast: Double?
    var attackMs: Double?
    var releaseMs: Double?
    var musicColorMode: String?
    var hueShift: Double?
    var accent: [Double]?
    var ledGamma: Double?
    var normalizeColor: Bool?
    var variant: String?
}

final class LEDController: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {

    // MARK: - Constants
    private let serviceUUID = CBUUID(string: "0000fff0-0000-1000-8000-00805f9b34fb")
    private let charUUID    = CBUUID(string: "0000fff3-0000-1000-8000-00805f9b34fb")
    private static let settingsKey = "carlight.settings.v1"

    private let tickInterval: TimeInterval = 1.0 / 60.0   // timer rate; sending is paced separately below
    private let normalGap: TimeInterval = 0.05            // Solid/Fade/Switch: 20 Hz
    private let musicGap: TimeInterval = 0.033            // Music: about 30 Hz
    private let urgentGap: TimeInterval = 0.016           // Music onset: send as soon as BLE allows
    private let heartbeat: TimeInterval = 3.0             // resend an unchanged frame this often
    private let maxPalette = 8
    private let musicFloor: Float = 0.03                  // nearly dark between hits, never fully off

    // MARK: - UI state
    @Published var status = "Starting..."
    @Published var isConnected = false
    @Published var mode: LightMode = .solid
    @Published var isMusicMode = false              // true only while the microphone is actually running
    @Published var level: Float = 0
    @Published var seenNames: [String] = []
    @Published var brightness: Double = 1.0
    @Published var speed: Double = 50               // 0...100, pace of Fade and Switch
    @Published var pickerColor: Color = Color(red: 1.0, green: 0.0, blue: 0.4) {
        didSet { updateRGB() }
    }
    @Published var palette: [Color] = [.red, .green, .blue] {
        didSet { updatePaletteRGB() }
    }

    // Music tuning
    @Published var autoTune = true { didSet { syncAnalyzer() } }
    @Published var band: AudioBand = .full { didSet { syncAnalyzer() } }
    @Published var vocalWeight: Double = 50 { didSet { syncAnalyzer() } }     // Full band: 0 bass, 50 balanced, 100 vocal
    @Published var sensitivity: Double = 65 { didSet { syncAnalyzer() } }     // manual only
    @Published var gateSetting: Double = 20 { didSet { syncAnalyzer() } }     // manual only
    @Published var contrast: Double = 1.5 { didSet { syncAnalyzer() } }
    @Published var attackMs: Double = 8 { didSet { syncAnalyzer() } }
    @Published var releaseMs: Double = 180 { didSet { syncAnalyzer() } }

    // Music color and output
    @Published var musicColorMode: MusicColorMode = .solid
    @Published var hueShift: Double = 40            // degrees at full level
    @Published var accentColor: Color = Color(red: 0.0, green: 0.8, blue: 1.0) {
        didSet { updateAccentRGB() }
    }
    @Published var ledGamma: Double = 1.0           // 1 = linear, higher = darker lows, more visible swing
    @Published var normalizeColor = true            // Music: scale the color so its brightest channel is 100%
    @Published var commandVariant: CommandVariant = .a {
        didSet { lastFrame = [] }
    }

    @Published var calibrating = false
    @Published var debugText = ""

    // MARK: - Bluetooth state
    private var centralManager: CBCentralManager!
    private var ledPeripheral: CBPeripheral?
    private var writeChar: CBCharacteristic?
    private var wantsConnection = true
    private var colorRGB: RGBf = (1.0, 0.0, 0.4)
    private var accentRGB: RGBf = (0.0, 0.8, 1.0)
    private var paletteRGB: [RGBf] = []
    private var lastFrame: [UInt8] = []
    private var lastSend: Date = .distantPast
    private var lastTick: Date = Date()
    private var phase: Double = 0                   // counted in "color steps" for Fade/Switch
    private var smoothB: Double = 1.0               // eased brightness (not used in live Music)
    private var hueEnv: Float = 0                   // slow level follower for Shift mode
    private var timer: Timer?
    private var writeInFlight = false
    private var inFlightSince: Date = .distantPast
    private var testColor: RGBf?
    private var testUntil: Date = .distantPast
    private var lastLevelPublish: Date = .distantPast
    private var lastDebugPublish: Date = .distantPast

    // MARK: - Audio state
    private let audioEngine = AVAudioEngine()
    private let analyzer = BandAnalyzer()
    private var sinkNode: AVAudioSinkNode?
    private var triedTapFallback = false
    private var captureStartedAt: Date = .distantPast

    // MARK: - Persistence
    private var cancellables = Set<AnyCancellable>()
    private var lastSavedData: Data?

    // MARK: - Init
    override init() {
        super.init()
        loadSettings()
        updateRGB()
        updateAccentRGB()
        updatePaletteRGB()
        syncAnalyzer()
        centralManager = CBCentralManager(delegate: self, queue: nil)

        let t = Timer(timeInterval: tickInterval, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t

        // Save settings about once a second after any change. objectWillChange fires BEFORE the
        // value changes, so the actual save is deferred to the next main-queue turn.
        objectWillChange
            .throttle(for: .seconds(1), scheduler: DispatchQueue.main, latest: true)
            .sink { [weak self] _ in
                DispatchQueue.main.async { self?.saveSettings() }
            }
            .store(in: &cancellables)

        NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self = self, self.isMusicMode,
                  let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .ended else { return }
            self.restartCapture()
        }

        // Fires when the audio route changes (headphones, car Bluetooth, etc.) and the engine stops itself.
        NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: audioEngine,
            queue: .main
        ) { [weak self] _ in
            guard let self = self, self.isMusicMode,
                  Date().timeIntervalSince(self.captureStartedAt) > 0.5 else { return }
            self.restartCapture()
        }
    }

    // MARK: - Public controls
    func connect() {
        wantsConnection = true
        if ledPeripheral == nil { startScan() }
    }

    func disconnect() {
        wantsConnection = false
        centralManager.stopScan()
        if isMusicMode { stopMusicSync() }
        if let p = ledPeripheral {
            centralManager.cancelPeripheralConnection(p)
        } else {
            status = "Disconnected"
        }
    }

    func setMode(_ newMode: LightMode) {
        guard newMode != mode else { return }
        if mode == .music { stopMusicSync() }
        mode = newMode
        phase = 0
        lastFrame = []
        if newMode == .music { startMusic() }
    }

    /// Starts (or retries) the microphone while in Music mode. Safe to call repeatedly.
    func startMusic() {
        guard mode == .music, !isMusicMode else { return }
        requestMicThen { [weak self] in self?.startMusicSync() }
    }

    /// Re-learns the noise floor and peak level (about 2 seconds).
    func recalibrate() {
        analyzer.recalibrate()
        calibrating = true
    }

    func addPaletteColor() {
        guard palette.count < maxPalette else { return }
        palette.append(pickerColor)
    }

    func removePaletteColor(at index: Int) {
        guard palette.indices.contains(index) else { return }
        palette.remove(at: index)
    }

    var canAddPaletteColor: Bool { palette.count < maxPalette }

    /// Shows pure red, green or blue for about 1.5 s, ignoring mode and brightness curve.
    /// If the colors come out wrong (or the strip does not react), try another command variant.
    func testColorOutput(_ index: Int) {
        let colors: [RGBf] = [(1, 0, 0), (0, 1, 0), (0, 0, 1)]
        guard colors.indices.contains(index) else { return }
        testColor = colors[index]
        testUntil = Date().addingTimeInterval(1.5)
    }

    /// Reported ELK-BLEDOM "power on" frame. Some controllers ignore it.
    func sendPowerOn() {
        sendRaw([0x7E, 0x00, 0x04, 0xF0, 0x00, 0x01, 0xFF, 0x00, 0xEF])
    }

    private func sendRaw(_ bytes: [UInt8]) {
        guard let p = ledPeripheral, let c = writeChar else {
            status = "Connect first"
            return
        }
        let noResponse = c.properties.contains(.writeWithoutResponse)
        p.writeValue(Data(bytes), for: c, type: noResponse ? .withoutResponse : .withResponse)
        lastFrame = []
    }

    // MARK: - Bluetooth
    private func startScan() {
        guard centralManager.state == .poweredOn else { return }
        seenNames = []
        status = "Scanning..."
        centralManager.scanForPeripherals(withServices: nil, options: nil)
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            if wantsConnection { startScan() } else { status = "Disconnected" }
        case .unauthorized:
            status = "Bluetooth permission denied. Enable it in Settings."
        case .poweredOff:
            status = "Bluetooth is off"
        case .unsupported:
            status = "Bluetooth is not supported on this device"
        default:
            status = "Bluetooth unavailable"
        }
    }

    func centralManager(_ central: CBCentralManager,
                        didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any],
                        rssi RSSI: NSNumber) {
        let name = peripheral.name
            ?? (advertisementData[CBAdvertisementDataLocalNameKey] as? String)
            ?? ""
        if !name.isEmpty && !seenNames.contains(name) && seenNames.count < 12 {
            seenNames.append(name)
        }
        // Matches BLEDOM, BLEDDM, ELK-BLEDOM, ELK-BLEDDM, etc.
        let upper = name.uppercased()
        guard upper.contains("BLED") || upper.contains("ELK") else { return }

        ledPeripheral = peripheral
        peripheral.delegate = self
        central.stopScan()
        status = "Connecting to \(name)..."
        central.connect(peripheral, options: nil)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        status = "Discovering services..."
        peripheral.discoverServices([serviceUUID])
    }

    func centralManager(_ central: CBCentralManager,
                        didFailToConnect peripheral: CBPeripheral,
                        error: Error?) {
        ledPeripheral = nil
        status = "Connection failed. Force-close LotusLanternX and try again."
        isConnected = false
    }

    func centralManager(_ central: CBCentralManager,
                        didDisconnectPeripheral peripheral: CBPeripheral,
                        error: Error?) {
        writeChar = nil
        ledPeripheral = nil
        isConnected = false
        writeInFlight = false
        lastFrame = []
        status = "Disconnected"
        if wantsConnection { startScan() }      // auto-reconnect
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil, let services = peripheral.services,
              let service = services.first(where: { $0.uuid == serviceUUID }) else {
            status = "Service FFF0 not found on this device"
            return
        }
        peripheral.discoverCharacteristics([charUUID], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didDiscoverCharacteristicsFor service: CBService,
                    error: Error?) {
        guard error == nil, let c = service.characteristics?.first(where: { $0.uuid == charUUID }) else {
            status = "Characteristic FFF3 not found"
            return
        }
        writeChar = c
        writeInFlight = false
        lastFrame = []
        isConnected = true
        status = isMusicMode ? "Music sync ON" : "Ready"
    }

    /// Only used when the characteristic does not support write-without-response.
    func peripheral(_ peripheral: CBPeripheral,
                    didWriteValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        writeInFlight = false
    }

    // MARK: - Color engine
    /// Seconds per color step. Exponential, so the slider feels even.
    private func stepSeconds() -> Double {
        let slow: Double = (mode == .fade) ? 8.0 : 4.0
        let fast: Double = (mode == .fade) ? 0.6 : 0.2
        return slow * pow(fast / slow, min(100, max(0, speed)) / 100.0)
    }

    private func activePalette() -> [RGBf] {
        return paletteRGB.isEmpty ? [colorRGB] : paletteRGB
    }

    private func baseColor() -> RGBf {
        switch mode {
        case .solid, .music:
            return colorRGB

        case .switchMode:
            let pal = activePalette()
            return pal[Int(floor(phase)) % pal.count]          // hard jump, never blends

        case .fade:
            let pal = activePalette()
            if pal.count == 1 {                                  // breathing: never fully dark
                let k = 0.5 + 0.5 * cos(phase * Double.pi)
                let m = Float(0.1 + 0.9 * k)
                return (pal[0].r * m, pal[0].g * m, pal[0].b * m)
            }
            let i = Int(floor(phase)) % pal.count
            let f = Float(phase - floor(phase))
            let e = f * f * (3 - 2 * f)                          // smoothstep crossfade, straight RGB blend
            let a = pal[i]
            let b = pal[(i + 1) % pal.count]
            return (a.r + (b.r - a.r) * e,
                    a.g + (b.g - a.g) * e,
                    a.b + (b.b - a.b) * e)
        }
    }

    /// Music color: Solid, Shift (hue drift, saturation held) or Dual (blend toward the accent by vocal level).
    /// Brightness is applied separately, so color never moves toward white.
    private func musicColor(level: Float, vocal: Float, dt: Float) -> RGBf {
        hueEnv += (level - hueEnv) * (1 - exp(-dt / 0.35))      // slow, so hue never flickers with the beat
        var c = colorRGB
        switch musicColorMode {
        case .solid:
            break
        case .shift:
            let hsv = rgbToHSV(colorRGB)
            c = hsvToRGB(h: hsv.h + Float(hueShift) / 360 * hueEnv, s: hsv.s, v: hsv.v)
        case .dual:
            let t = max(0, min(1, vocal))
            c = (colorRGB.r + (accentRGB.r - colorRGB.r) * t,
                 colorRGB.g + (accentRGB.g - colorRGB.g) * t,
                 colorRGB.b + (accentRGB.b - colorRGB.b) * t)
        }
        if normalizeColor {
            let m = max(c.r, max(c.g, c.b))
            if m > 0.001 { c = (c.r / m, c.g / m, c.b / m) }
        }
        return c
    }

    // MARK: - Sending (main thread, 60 Hz timer, paced writes)
    private func tick() {
        let now = Date()
        let dt = min(now.timeIntervalSince(lastTick), 0.5)
        lastTick = now

        if mode == .fade || mode == .switchMode {
            phase = (phase + dt / stepSeconds()).truncatingRemainder(dividingBy: 1_000_000)
        } else {
            phase = 0
        }

        let live = (mode == .music && isMusicMode)
        var af = AnalyzerFrame()
        if live {
            smoothB = brightness                                 // no easing in Music
            af = analyzer.frame()
            housekeepMusic(now: now, level: af.level)
        } else {
            smoothB += (brightness - smoothB) * (1 - exp(-dt / 0.12))
            if abs(brightness - smoothB) < 0.0005 { smoothB = brightness }
            if calibrating { calibrating = false }
        }

        guard isConnected, let p = ledPeripheral, let c = writeChar else {
            if live { analyzer.consumePeak() }
            return
        }

        // Pick the color and the brightness multiplier.
        let out: RGBf
        if now < testUntil, let t = testColor {
            out = t
        } else if live {
            let mc = musicColor(level: af.level, vocal: af.vocal, dt: Float(dt))
            let intensity = Float(brightness) * (musicFloor + (1 - musicFloor) * af.level)
            let duty = pow(max(0, min(1, intensity)), Float(max(0.5, ledGamma)))
            out = (mc.r * duty, mc.g * duty, mc.b * duty)
        } else {
            let base = baseColor()
            let mul = Float(pow(smoothB, 1.8))
            out = (base.r * mul, base.g * mul, base.b * mul)
        }

        let frame: [UInt8] = [
            0x7E, commandVariant.byte1, 0x05, 0x03,
            byte(out.r * 255),
            byte(out.g * 255),
            byte(out.b * 255),
            commandVariant.byte7, 0xEF
        ]

        let sinceSend = now.timeIntervalSince(lastSend)
        if frame == lastFrame && sinceSend < heartbeat {
            if live { analyzer.consumePeak() }                  // already represented by the last frame
            return
        }

        // Pacing. Music allows a faster send right after a sharp onset so transients are not starved.
        let gap: TimeInterval = live ? (af.urgent ? urgentGap : musicGap) : normalGap
        if sinceSend < gap { return }

        let canNoResponse = c.properties.contains(.writeWithoutResponse)
        if canNoResponse {
            if !p.canSendWriteWithoutResponse { return }        // radio queue is full, keep the peak for the next tick
        } else {
            if writeInFlight && now.timeIntervalSince(inFlightSince) < 0.5 { return }
            writeInFlight = true
            inFlightSince = now
        }

        p.writeValue(Data(frame), for: c, type: canNoResponse ? .withoutResponse : .withResponse)
        lastFrame = frame
        lastSend = now
        if live { analyzer.consumePeak() }
    }

    /// Meter, calibration flag, debug text, and the "no audio frames" watchdog. Main thread.
    private func housekeepMusic(now: Date, level lvl: Float) {
        if now.timeIntervalSince(lastLevelPublish) > 0.066 {
            lastLevelPublish = now
            if abs(lvl - level) > 0.01 { level = lvl }
        }
        if now.timeIntervalSince(lastDebugPublish) > 0.25 {
            lastDebugPublish = now
            let d = analyzer.debugSnapshot()
            if calibrating != d.learning { calibrating = d.learning }
            let text = String(format: "bass %.0f / floor %.0f / peak %.0f dB\nvocal %.0f / floor %.0f / peak %.0f dB\nsilence gate %.0f%%   blocks %ld",
                              d.bassNow, d.bassFloor, d.bassPeak,
                              d.vocalNow, d.vocalFloor, d.vocalPeak,
                              d.gate * 100, d.blocks)
            if text != debugText { debugText = text }

            // If the low-latency capture path delivers nothing, fall back to the classic tap once.
            let age = now.timeIntervalSince(captureStartedAt)
            if d.blocks == 0 && age > 2.5 {
                if sinkNode != nil && !triedTapFallback {
                    triedTapFallback = true
                    restartCapture()
                } else if age > 4 {
                    status = "No audio data from the microphone"
                }
            }
        }
    }

    private func byte(_ v: Float) -> UInt8 {
        guard v.isFinite else { return 0 }
        return UInt8(max(0, min(255, v.rounded())))
    }

    // MARK: - Color helpers
    private func rgb(of color: Color) -> RGBf {
        let ui = UIColor(color)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        if ui.getRed(&r, green: &g, blue: &b, alpha: &a) {
            return (Float(r), Float(g), Float(b))
        }
        if let comps = ui.cgColor.components {
            if comps.count >= 3 { return (Float(comps[0]), Float(comps[1]), Float(comps[2])) }
            if comps.count == 2 { return (Float(comps[0]), Float(comps[0]), Float(comps[0])) }   // grayscale
        }
        return (1, 0, 0)
    }

    private func rgbToHSV(_ c: RGBf) -> (h: Float, s: Float, v: Float) {
        let mx = max(c.r, max(c.g, c.b))
        let mn = min(c.r, min(c.g, c.b))
        let d = mx - mn
        var h: Float = 0
        if d > 0 {
            if mx == c.r {
                h = (c.g - c.b) / d
                if h < 0 { h += 6 }
            } else if mx == c.g {
                h = (c.b - c.r) / d + 2
            } else {
                h = (c.r - c.g) / d + 4
            }
            h /= 6
        }
        return (h, mx > 0 ? d / mx : 0, mx)
    }

    private func hsvToRGB(h: Float, s: Float, v: Float) -> RGBf {
        let hh = (h - floor(h)) * 6
        let sector = Int(hh)
        let f = hh - Float(sector)
        let p = v * (1 - s)
        let q = v * (1 - s * f)
        let t = v * (1 - s * (1 - f))
        switch sector {
        case 0: return (v, t, p)
        case 1: return (q, v, p)
        case 2: return (p, v, t)
        case 3: return (p, q, v)
        case 4: return (t, p, v)
        default: return (v, p, q)
        }
    }

    private func updateRGB() {
        colorRGB = rgb(of: pickerColor)
    }

    private func updateAccentRGB() {
        accentRGB = rgb(of: accentColor)
    }

    private func updatePaletteRGB() {
        paletteRGB = palette.map { rgb(of: $0) }
        phase = 0
    }

    private func syncAnalyzer() {
        var s = AnalyzerSettings()
        s.band = band
        s.auto = autoTune
        s.sensitivity = Float(sensitivity)
        s.gate = Float(gateSetting)
        s.contrast = Float(contrast)
        s.attackMs = Float(attackMs)
        s.releaseMs = Float(releaseMs)
        s.vocalBias = Float(max(0, min(100, vocalWeight)) / 100)
        analyzer.update(s)
    }

    // MARK: - Persistence
    private func colorArray(_ c: Color) -> [Double] {
        let v = rgb(of: c)
        return [Double(v.r), Double(v.g), Double(v.b)]
    }

    private func color(from a: [Double]?) -> Color? {
        guard let a = a, a.count == 3 else { return nil }
        return Color(red: a[0], green: a[1], blue: a[2])
    }

    func saveSettings() {
        var s = SavedSettings()
        s.brightness = brightness
        s.speed = speed
        s.mode = (mode == .music) ? LightMode.solid.rawValue : mode.rawValue   // never auto-start the microphone
        s.color = colorArray(pickerColor)
        s.palette = palette.map { colorArray($0) }
        s.autoTune = autoTune
        s.band = band.rawValue
        s.vocalWeight = vocalWeight
        s.sensitivity = sensitivity
        s.gateSetting = gateSetting
        s.contrast = contrast
        s.attackMs = attackMs
        s.releaseMs = releaseMs
        s.musicColorMode = musicColorMode.rawValue
        s.hueShift = hueShift
        s.accent = colorArray(accentColor)
        s.ledGamma = ledGamma
        s.normalizeColor = normalizeColor
        s.variant = commandVariant.rawValue

        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(s) else { return }
        if data == lastSavedData { return }
        lastSavedData = data
        UserDefaults.standard.set(data, forKey: LEDController.settingsKey)
    }

    private func loadSettings() {
        guard let data = UserDefaults.standard.data(forKey: LEDController.settingsKey),
              let s = try? JSONDecoder().decode(SavedSettings.self, from: data) else { return }
        lastSavedData = data

        if let v = s.brightness { brightness = max(0, min(1, v)) }
        if let v = s.speed { speed = max(0, min(100, v)) }
        if let m = s.mode, let lm = LightMode(rawValue: m), lm != .music { mode = lm }
        if let c = color(from: s.color) { pickerColor = c }
        if let p = s.palette {
            let colors = p.compactMap { color(from: $0) }
            if !colors.isEmpty { palette = Array(colors.prefix(maxPalette)) }
        }
        if let v = s.autoTune { autoTune = v }
        if let b = s.band, let bb = AudioBand(rawValue: b) { band = bb }
        if let v = s.vocalWeight { vocalWeight = max(0, min(100, v)) }
        if let v = s.sensitivity { sensitivity = max(0, min(100, v)) }
        if let v = s.gateSetting { gateSetting = max(0, min(100, v)) }
        if let v = s.contrast { contrast = max(1, min(3, v)) }
        if let v = s.attackMs { attackMs = max(1, min(60, v)) }
        if let v = s.releaseMs { releaseMs = max(60, min(600, v)) }
        if let m = s.musicColorMode, let mm = MusicColorMode(rawValue: m) { musicColorMode = mm }
        if let v = s.hueShift { hueShift = max(0, min(120, v)) }
        if let c = color(from: s.accent) { accentColor = c }
        if let v = s.ledGamma { ledGamma = max(1, min(2.5, v)) }
        if let v = s.normalizeColor { normalizeColor = v }
        if let v = s.variant, let cv = CommandVariant(rawValue: v) { commandVariant = cv }
    }

    // MARK: - Audio (built-in mic only; no car HFP "call" screen)
    private func requestMicThen(_ granted: @escaping () -> Void) {
        let handler: (Bool) -> Void = { [weak self] ok in
            DispatchQueue.main.async {
                if ok {
                    granted()
                } else {
                    self?.isMusicMode = false
                    self?.status = "Microphone access denied. Showing a steady color. Enable it in Settings."
                }
            }
        }
        if #available(iOS 17.0, *) {
            AVAudioApplication.requestRecordPermission(completionHandler: handler)
        } else {
            AVAudioSession.sharedInstance().requestRecordPermission(handler)
        }
    }

    private func startMusicSync() {
        guard mode == .music else { return }            // user switched away while the permission prompt was open
        let session = AVAudioSession.sharedInstance()
        do {
            // .mixWithOthers keeps other apps playing over Bluetooth A2DP.
            // .allowBluetooth is omitted so iOS does NOT switch the car to HFP "call" mode.
            try session.setCategory(.playAndRecord, mode: .measurement,
                                    options: [.mixWithOthers, .defaultToSpeaker])
            if let builtInMic = session.availableInputs?.first(where: { $0.portType == .builtInMic }) {
                try session.setPreferredInput(builtInMic)
            }
            try? session.setPreferredIOBufferDuration(0.005)     // small hardware buffers: lower latency
            try session.setActive(true)
        } catch {
            status = "Audio error: \(error.localizedDescription). Showing a steady color."
            isMusicMode = false
            return
        }

        audioEngine.stop()
        removeCapture()

        let inputNode = audioEngine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        // With no mic permission or no input, the format is empty and installing a tap would crash the app.
        guard format.sampleRate > 0, format.channelCount > 0,
              format.commonFormat == .pcmFormatFloat32 else {
            status = "No usable microphone input. Showing a steady color."
            isMusicMode = false
            return
        }

        analyzer.prepare(sampleRate: format.sampleRate)
        installCapture(format: format, useSink: !triedTapFallback)
        audioEngine.prepare()
        do {
            try audioEngine.start()
            captureStartedAt = Date()
            isMusicMode = true
            calibrating = true
            status = "Music sync ON"
        } catch {
            removeCapture()
            status = "Audio engine failed: \(error.localizedDescription). Showing a steady color."
            isMusicMode = false
        }
    }

    /// Low-latency path: an AVAudioSinkNode gets a callback for every hardware I/O buffer.
    /// Fallback path: the classic input tap.
    private func installCapture(format: AVAudioFormat, useSink: Bool) {
        let an = analyzer                                  // capture the analyzer only, never `self`, on the audio thread
        let inputNode = audioEngine.inputNode
        if useSink {
            let sink = AVAudioSinkNode { _, frameCount, bufferList -> OSStatus in
                let first = bufferList.pointee.mBuffers          // first (usually only) buffer
                guard let data = first.mData else { return noErr }
                let channels = max(1, Int(first.mNumberChannels))
                let available = Int(first.mDataByteSize) / (MemoryLayout<Float>.size * channels)
                let n = min(Int(frameCount), available)
                if n > 0 {
                    an.process(UnsafePointer(data.assumingMemoryBound(to: Float.self)), count: n, stride: channels)
                }
                return noErr
            }
            audioEngine.attach(sink)
            audioEngine.connect(inputNode, to: sink, format: format)
            sinkNode = sink
        } else {
            inputNode.installTap(onBus: 0, bufferSize: 256, format: format) { buffer, _ in
                guard let channels = buffer.floatChannelData else { return }
                an.process(UnsafePointer(channels[0]), count: Int(buffer.frameLength), stride: 1)
            }
        }
    }

    private func removeCapture() {
        audioEngine.inputNode.removeTap(onBus: 0)
        if let s = sinkNode {
            audioEngine.detach(s)
            sinkNode = nil
        }
    }

    private func restartCapture() {
        guard mode == .music else { return }
        audioEngine.stop()
        removeCapture()
        isMusicMode = false
        startMusicSync()
    }

    private func stopMusicSync() {
        audioEngine.stop()
        removeCapture()
        isMusicMode = false
        calibrating = false
        level = 0
        analyzer.consumePeak()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        status = isConnected ? "Ready" : "Disconnected"
    }
}
