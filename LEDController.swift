import SwiftUI
import CoreBluetooth
import AVFoundation
import Accelerate

class LEDController: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    private let serviceUUID = CBUUID(string: "0000fff0-0000-1000-8000-00805f9b34fb")
    private let charUUID = CBUUID(string: "0000fff3-0000-1000-8000-00805f9b34fb")
    
    private var centralManager: CBCentralManager!
    private var ledPeripheral: CBPeripheral?
    private var writeChar: CBCharacteristic?
    
    private let audioEngine = AVAudioEngine()
    private var lastSendTime: Date = .distantPast
    private var envelope: Float = 0
    
    @Published var status = "Disconnected"
    @Published var isMusicMode = false
    @Published var selectedColor = (r: UInt8(255), g: UInt8(0), b: UInt8(100))
    @Published var gain: Float = 6.0
    @Published var gate: Float = 0.05
    
    override init() {
        super.init()
        centralManager = CBCentralManager(delegate: self, queue: nil)
    }
    
    // MARK: - Bluetooth (BLEDDM)
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn {
            status = "Scanning..."
            centralManager.scanForPeripherals(withServices: nil, options: nil)
        }
    }
    
    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String : Any], rssi RSSI: NSNumber) {
        if peripheral.name == "BLEDDM" {
            ledPeripheral = peripheral
            ledPeripheral?.delegate = self
            centralManager.stopScan()
            centralManager.connect(peripheral, options: nil)
            status = "Connecting to BLEDDM..."
        }
    }
    
    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        status = "Connected"
        peripheral.discoverServices([serviceUUID])
    }
    
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let services = peripheral.services else { return }
        for service in services where service.uuid == serviceUUID {
            peripheral.discoverCharacteristics([charUUID], for: service)
        }
    }
    
    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard let chars = service.characteristics else { return }
        for c in chars where c.uuid == charUUID {
            writeChar = c
            status = "Ready"
        }
    }
    
    func sendRGB(r: UInt8, g: UInt8, b: UInt8) {
        guard let p = ledPeripheral, let c = writeChar else { return }
        let now = Date()
        guard now.timeIntervalSince(lastSendTime) > 0.05 else { return } // ~20 Hz cap
        lastSendTime = now
        
        let bytes: [UInt8] = [0x7E, 0x00, 0x05, 0x03, r, g, b, 0x10, 0xEF]
        p.writeValue(Data(bytes), for: c, type: .withoutResponse)
    }
    
    // MARK: - Audio (Built-in Mic ONLY, No Car HFP Call Screen)
    func startMusicSync() {
        let session = AVAudioSession.sharedInstance()
        do {
            // .mixWithOthers keeps Brave playing over Bluetooth A2DP!
            // Omit .allowBluetooth so iOS does NOT switch the Accord to HFP "call" mode.
            try session.setCategory(.playAndRecord, mode: .measurement, options: [.mixWithOthers, .defaultToSpeaker])
            
            // Force input to iPhone built-in mic
            if let builtInMic = session.availableInputs?.first(where: { $0.portType == .builtInMic }) {
                try session.setPreferredInput(builtInMic)
            }
            try session.setActive(true)
        } catch {
            status = "Audio error: \(error.localizedDescription)"
            return
        }
        
        let inputNode = audioEngine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 512, format: format) { [weak self] buffer, _ in
            self?.processAudio(buffer: buffer)
        }
        
        do {
            try audioEngine.start()
            isMusicMode = true
            status = "Music Sync ON"
        } catch {
            status = "Engine failed"
        }
    }
    
    func stopMusicSync() {
        audioEngine.inputNode.removeTap(onBus: 0)
        audioEngine.stop()
        isMusicMode = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        status = "Connected"
    }
    
    private func processAudio(buffer: AVAudioPCMBuffer) {
        guard let channelData = buffer.floatChannelData?[0] else { return }
        let frameLength = vDSP_Length(buffer.frameLength)
        
        // Quick RMS loudness (punchy & low-latency)
        var rms: Float = 0
        vDSP_rmsqv(channelData, 1, &rms, frameLength)
        
        let energy = max(0, (rms - gate) * gain)
        let clamped = min(1.0, pow(energy, 1.4)) // Exaggerate hits
        
        // Fast attack, punchy decay
        if clamped > envelope {
            envelope = clamped
        } else {
            envelope = envelope * 0.72 + clamped * 0.28
        }
        
        let r = UInt8(Float(selectedColor.r) * envelope)
        let g = UInt8(Float(selectedColor.g) * envelope)
        let b = UInt8(Float(selectedColor.b) * envelope)
        
        DispatchQueue.main.async {
            self.sendRGB(r: r, g: g, b: b)
        }
    }
}
