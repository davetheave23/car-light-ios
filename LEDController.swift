import SwiftUI
import UIKit
import Foundation
import CoreBluetooth
import AVFoundation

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
        case .music: return "Bass hits snap your color up, and it drops back between beats."
        }
    }
}

private typealias RGBf = (r: Float, g: Float, b: Float)

final class LEDController: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {

    // MARK: - Constants
    private let serviceUUID = CBUUID(string: "0000fff0-0000-1000-8000-00805f9b34fb")
    private let charUUID    = CBUUID(string: "0000fff3-0000-1000-8000-00805f9b34fb")

    private let sendInterval: TimeInterval = 0.05   // 20 Hz send cap
    private let heartbeat: TimeInterval = 3.0       // resend an unchanged frame this often
    private let maxPalette = 8
    private let musicFloor: Float = 0.03            // nearly dark between hits, never fully off
    private let decaySeconds: Float = 0.19          // quick drop so the light falls between beats
    private let contrast: Float = 1.5               // applied after normalizing to 0...1
    private let bassCutoffHz: Float = 180           // low-pass so the lights follow kick/bass, not vocals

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
    @Published var sensitivity: Double = 65 {       // 0...100 -> gain 1x...60x
        didSet { syncAudioParams() }
    }
    @Published var gateSetting: Double = 20 {       // 0...100 -> rms floor 0...0.08
        didSet { syncAudioParams() }
    }

    // MARK: - Bluetooth state
    private var centralManager: CBCentralManager!
    private var ledPeripheral: CBPeripheral?
    private var writeChar: CBCharacteristic?
    private var wantsConnection = true
    private var colorRGB: RGBf = (1.0, 0.0, 0.4)
    private var paletteRGB: [RGBf] = []
    private var lastFrame: [UInt8] = []
    private var lastSend: Date = .distantPast
    private var lastTick: Date = Date()
    private var phase: Double = 0                   // counted in "color steps" for Fade/Switch
    private var smoothB: Double = 1.0               // eased brightness (not used in live Music)
    private var timer: Timer?

    // MARK: - Audio state (audio thread <-> main thread, guarded by `lock`)
    private let audioEngine = AVAudioEngine()
    private let lock = NSLock()
    private var gainRT: Float = 14
    private var gateRT: Float = 0.016
    private var envRT: Float = 0
    private var peakRT: Float = 0
    private var lpState: Float = 0                  // touched only on the audio thread

    // MARK: - Init
    override init() {
        super.init()
        updateRGB()
        updatePaletteRGB()
        syncAudioParams()
        centralManager = CBCentralManager(delegate: self, queue: nil)

        let t = Timer(timeInterval: sendInterval, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t

        NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self = self, self.isMusicMode,
                  let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .ended else { return }
            try? AVAudioSession.sharedInstance().setActive(true)
            try? self.audioEngine.start()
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

    func addPaletteColor() {
        guard palette.count < maxPalette else { return }
        palette.append(pickerColor)
    }

    func removePaletteColor(at index: Int) {
        guard palette.indices.contains(index) else { return }
        palette.remove(at: index)
    }

    var canAddPaletteColor: Bool { palette.count < maxPalette }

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
        lastFrame = []
        isConnected = true
        status = isMusicMode ? "Music sync ON" : "Ready"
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

    // MARK: - Sending (main thread, 20 Hz)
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
        if live {
            smoothB = brightness                                 // no easing in Music
        } else {
            smoothB += (brightness - smoothB) * (1 - exp(-dt / 0.12))
            if abs(brightness - smoothB) < 0.0005 { smoothB = brightness }
        }

        guard isConnected, let p = ledPeripheral, let c = writeChar else { return }

        let base = baseColor()
        let mul: Float
        if live {
            lock.lock()
            let lvl = max(envRT, peakRT)        // peak since last send, so quick hits aren't missed
            peakRT = 0
            lock.unlock()
            mul = Float(brightness) * (musicFloor + (1 - musicFloor) * lvl)   // linear, no gamma
            if abs(lvl - level) > 0.01 { level = lvl }
        } else {
            mul = Float(pow(smoothB, 1.8))
        }

        let frame: [UInt8] = [
            0x7E, 0x00, 0x05, 0x03,
            byte(base.r * 255 * mul),
            byte(base.g * 255 * mul),
            byte(base.b * 255 * mul),
            0x10, 0xEF
        ]

        if frame == lastFrame && now.timeIntervalSince(lastSend) < heartbeat { return }

        let canNoResponse = c.properties.contains(.writeWithoutResponse)
        if canNoResponse && !p.canSendWriteWithoutResponse { return }   // previous write still in flight

        p.writeValue(Data(frame), for: c, type: canNoResponse ? .withoutResponse : .withResponse)
        lastFrame = frame
        lastSend = now
    }

    private func byte(_ v: Float) -> UInt8 {
        guard v.isFinite else { return 0 }
        return UInt8(max(0, min(255, v.rounded())))
    }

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

    private func updateRGB() {
        colorRGB = rgb(of: pickerColor)
    }

    private func updatePaletteRGB() {
        paletteRGB = palette.map { rgb(of: $0) }
        phase = 0
    }

    private func syncAudioParams() {
        lock.lock()
        gainRT = Float(pow(60.0, sensitivity / 100.0))
        gateRT = Float(gateSetting / 100.0 * 0.08)
        lock.unlock()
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
            try session.setActive(true)
        } catch {
            status = "Audio error: \(error.localizedDescription). Showing a steady color."
            isMusicMode = false
            return
        }

        let inputNode = audioEngine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        // With no mic permission or no input, the format is empty and installTap would crash the app.
        guard format.sampleRate > 0, format.channelCount > 0 else {
            status = "No microphone input available. Showing a steady color."
            isMusicMode = false
            return
        }

        inputNode.removeTap(onBus: 0)
        lpState = 0
        lock.lock(); envRT = 0; peakRT = 0; lock.unlock()

        inputNode.installTap(onBus: 0, bufferSize: 512, format: format) { [weak self] buffer, _ in
            self?.processAudio(buffer)
        }
        audioEngine.prepare()
        do {
            try audioEngine.start()
            isMusicMode = true
            status = "Music sync ON"
        } catch {
            inputNode.removeTap(onBus: 0)
            status = "Audio engine failed: \(error.localizedDescription). Showing a steady color."
            isMusicMode = false
        }
    }

    private func stopMusicSync() {
        audioEngine.inputNode.removeTap(onBus: 0)
        audioEngine.stop()
        isMusicMode = false
        level = 0
        lock.lock(); envRT = 0; peakRT = 0; lock.unlock()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        status = isConnected ? "Ready" : "Disconnected"
    }

    // Runs on the audio thread. Never touch @Published properties here.
    private func processAudio(_ buffer: AVAudioPCMBuffer) {
        guard let samples = buffer.floatChannelData?[0] else { return }
        let n = Int(buffer.frameLength)
        guard n > 0 else { return }
        let fs = Float(buffer.format.sampleRate)

        // One-pole low-pass (~180 Hz), then RMS: follows kick/bass instead of overall loudness.
        let alpha = 1 - exp(-2 * Float.pi * bassCutoffHz / fs)
        var y = lpState
        var sumSq: Float = 0
        for i in 0..<n {
            y += alpha * (samples[i] - y)
            sumSq += y * y
        }
        lpState = y
        let rms = (sumSq / Float(n)).squareRoot()

        lock.lock()
        let gain = gainRT
        let gate = gateRT
        lock.unlock()

        // Gate is the floor, boost what's left, clamp to 0...1, then apply the contrast curve.
        let norm = min(1, max(0, rms - gate) * gain)
        let target = pow(norm, contrast)
        let dt = Float(n) / fs

        lock.lock()
        if target > envRT {
            envRT = target                                          // instant attack: kicks snap up
        } else {
            envRT += (target - envRT) * (1 - exp(-dt / decaySeconds))   // ~190 ms decay
        }
        if envRT > peakRT { peakRT = envRT }
        lock.unlock()
    }
}
