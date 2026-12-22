import Foundation

// MARK: - Public types

enum AudioBand: String, CaseIterable, Identifiable {
    case bass, vocal, full

    var id: String { rawValue }

    var title: String {
        switch self {
        case .bass: return "Bass"
        case .vocal: return "Vocal"
        case .full: return "Full"
        }
    }

    var hint: String {
        switch self {
        case .bass: return "Sub and bass, about 40 to 180 Hz. Best for kick-heavy tracks."
        case .vocal: return "Voice and body, about 250 Hz to 2.5 kHz. Best for vocals and melodies."
        case .full: return "Blends bass and vocal bands, so either one can drive the lights."
        }
    }
}

struct AnalyzerSettings {
    var band: AudioBand = .full
    var auto: Bool = true
    var sensitivity: Float = 65     // manual mode only, 0...100
    var gate: Float = 20            // manual mode only, 0...100
    var contrast: Float = 1.5       // power curve applied to the 0...1 level
    var attackMs: Float = 8
    var releaseMs: Float = 180
    var vocalBias: Float = 0.5      // Full band only: 0 = bass only, 0.5 = neutral, 1 = vocal only
}

struct AnalyzerFrame {
    var level: Float = 0            // 0...1, drives brightness
    var vocal: Float = 0            // 0...1, smoothed vocal-band level, drives color in Dual mode
    var urgent: Bool = false        // a sharp onset happened: send as soon as possible
}

struct AnalyzerDebug {
    var bassNow: Float = -100
    var bassFloor: Float = -100
    var bassPeak: Float = -100
    var vocalNow: Float = -100
    var vocalFloor: Float = -100
    var vocalPeak: Float = -100
    var fullPeak: Float = -100
    var gate: Float = 0             // 0 = silence gate closed, 1 = fully open
    var learning = false
    var blocks = 0                  // number of analysis blocks processed since prepare()
}

// MARK: - Filters

/// RBJ biquad, transposed direct form II. Butterworth Q.
struct Biquad {
    var b0: Float = 1, b1: Float = 0, b2: Float = 0
    var a1: Float = 0, a2: Float = 0
    var z1: Float = 0, z2: Float = 0

    static func lowpass(fc: Float, fs: Float) -> Biquad {
        let f = min(fc, fs * 0.45)
        let w0 = 2 * Float.pi * f / fs
        let cw = cos(w0)
        let alpha = sin(w0) / (2 * 0.70710678)
        let a0 = 1 + alpha
        var q = Biquad()
        q.b0 = (1 - cw) / 2 / a0
        q.b1 = (1 - cw) / a0
        q.b2 = (1 - cw) / 2 / a0
        q.a1 = -2 * cw / a0
        q.a2 = (1 - alpha) / a0
        return q
    }

    static func highpass(fc: Float, fs: Float) -> Biquad {
        let f = min(fc, fs * 0.45)
        let w0 = 2 * Float.pi * f / fs
        let cw = cos(w0)
        let alpha = sin(w0) / (2 * 0.70710678)
        let a0 = 1 + alpha
        var q = Biquad()
        q.b0 = (1 + cw) / 2 / a0
        q.b1 = -(1 + cw) / a0
        q.b2 = (1 + cw) / 2 / a0
        q.a1 = -2 * cw / a0
        q.a2 = (1 - alpha) / a0
        return q
    }

    @inline(__always)
    mutating func process(_ x: Float) -> Float {
        let y = b0 * x + z1
        z1 = b1 * x - a1 * y + z2
        z2 = b2 * x - a2 * y
        return y
    }
}

// MARK: - Per-band level tracker

/// Turns a band level in dB into 0...1 by tracking that band's own noise floor and peak.
/// Auto mode: the floor follows the quiet moments, the peak follows the loud ones, so the same
/// song looks the same at any volume. Manual mode: fixed window from the Sensitivity/Gate sliders.
struct BandTracker {
    // Tuned in the Python prototype (see the delivered notes).
    static let minRange: Float = 8          // dB between floor+margin and peak, at least
    static let margin: Float = 3            // dB above the floor before anything lights up
    static let floorRise: Float = 1.5       // dB/s, normal
    static let learnFloorRise: Float = 12   // dB/s, while calibrating
    static let peakRise: Float = 25         // dB/s, normal
    static let learnPeakRise: Float = 90    // dB/s, while calibrating
    static let peakFall: Float = 2          // dB/s, normal
    static let peakFallFast: Float = 8      // dB/s, when the peak is far above the signal
    static let fastFallGap: Float = 18      // dB
    static let relearnGap: Float = 20       // dB above floor, sustained, means the music changed
    static let knee: Float = 0.05
    static let floorFollow: Float = 0.25    // s, how fast the floor drops to a new low

    var ready = false
    var floor: Float = -100
    var peak: Float = -100
    var gapT: Float = 0
    var learn: Float = 0
    var buckets = [Float](repeating: -100, count: 8)   // windowed minimum, 8 x 0.25 s
    var bi = 0
    var bt: Float = 0

    mutating func reset() {
        ready = false
        learn = 2
        gapT = 0
    }

    private static func shape(_ x: Float) -> Float {
        let c = min(1, max(0, x))
        return min(1, max(0, (c - knee) / (1 - knee)))
    }

    mutating func step(db: Float, dt: Float, auto: Bool, mFloor: Float, mRange: Float,
                       learningExt: Bool) -> Float {
        if !ready {
            for i in 0..<buckets.count { buckets[i] = db }
        }
        bt += dt
        if bt >= 0.25 {
            bt = 0
            bi = (bi + 1) % buckets.count
            buckets[bi] = db
        } else if db < buckets[bi] {
            buckets[bi] = db
        }
        var wmin = buckets[0]
        for v in buckets where v < wmin { wmin = v }

        if !auto {
            floor = mFloor
            peak = mFloor + mRange
            return BandTracker.shape((db - mFloor) / mRange)
        }

        if !ready {
            floor = db
            peak = db + BandTracker.margin + BandTracker.minRange
            ready = true
        }

        if db - floor > BandTracker.relearnGap { gapT += dt } else { gapT = 0 }
        if gapT > 0.3 { learn = max(learn, 2) }
        learn = max(0, learn - dt)
        let learning = learningExt || learn > 0

        if db < floor {
            floor += (db - floor) * min(1, dt / BandTracker.floorFollow)
        } else {
            let rise = learning ? BandTracker.learnFloorRise : BandTracker.floorRise
            floor = min(floor + rise * dt, wmin)
        }

        if db > peak {
            let rise = learning ? BandTracker.learnPeakRise : BandTracker.peakRise
            peak = min(db, peak + rise * dt)
        } else {
            let fall = (peak - db) > BandTracker.fastFallGap ? BandTracker.peakFallFast : BandTracker.peakFall
            peak = max(peak - fall * dt, db)
        }

        let lo = floor + BandTracker.margin
        if peak < lo + BandTracker.minRange { peak = lo + BandTracker.minRange }
        return BandTracker.shape((db - lo) / (peak - lo))
    }
}

// MARK: - Analyzer

/// Audio-thread DSP. `process` is called from the audio thread, everything else from the main thread.
/// Pipeline: three band filters (bass, vocal, high) -> leaky energy followers -> dB per 128-sample block
/// -> per-band tracker (auto or manual window) -> silence gate -> band mix -> contrast curve
/// -> separate attack/release envelope.
final class BandAnalyzer {
    private let blockSize = 128
    private let lock = NSLock()

    // Shared with the main thread, guarded by `lock`.
    private var settings = AnalyzerSettings()
    private var resetRequested = false
    private var envOut: Float = 0
    private var peakHold: Float = 0
    private var vocalOut: Float = 0
    private var urgentFlag = false
    private var debug = AnalyzerDebug()

    // Audio-thread state.
    private var fs: Float = 48000
    private var bassHP = Biquad(), bassLP1 = Biquad(), bassLP2 = Biquad()
    private var vocHP = Biquad(), vocLP = Biquad()
    private var hiHP = Biquad(), hiLP = Biquad()
    private var eB: Float = 0, eV: Float = 0, eH: Float = 0, eF: Float = 0
    private var kB: Float = 0.001, kV: Float = 0.001, kH: Float = 0.001, kF: Float = 0.001
    private var blockCount = 0
    private var blocks = 0
    private var tB = BandTracker(), tV = BandTracker(), tH = BandTracker()
    private var learnT: Float = 2
    private var fpk: Float = -100
    private var env: Float = 0
    private var venv: Float = 0
    private var lastAuto = true

    // MARK: Main-thread API

    func update(_ s: AnalyzerSettings) {
        lock.lock()
        settings = s
        lock.unlock()
    }

    /// Call while capture is stopped. Sets the filters for the real sample rate and clears all state.
    func prepare(sampleRate: Double) {
        lock.lock()
        defer { lock.unlock() }
        let f = Float(max(8000, sampleRate))
        fs = f
        bassHP = Biquad.highpass(fc: 40, fs: f)
        bassLP1 = Biquad.lowpass(fc: 180, fs: f)
        bassLP2 = Biquad.lowpass(fc: 180, fs: f)
        vocHP = Biquad.highpass(fc: 250, fs: f)
        vocLP = Biquad.lowpass(fc: 2500, fs: f)
        hiHP = Biquad.highpass(fc: 2500, fs: f)
        hiLP = Biquad.lowpass(fc: 9000, fs: f)
        kB = 1 - exp(-1 / (f * 0.030))
        kV = 1 - exp(-1 / (f * 0.020))
        kH = 1 - exp(-1 / (f * 0.010))
        kF = 1 - exp(-1 / (f * 0.030))
        eB = 0; eV = 0; eH = 0; eF = 0
        blockCount = 0
        blocks = 0
        env = 0; venv = 0
        envOut = 0; peakHold = 0; vocalOut = 0; urgentFlag = false
        debug = AnalyzerDebug()
        resetRequested = true
    }

    /// Re-learn the noise floor and peak. Takes about 2 seconds.
    func recalibrate() {
        lock.lock()
        resetRequested = true
        lock.unlock()
    }

    /// Latest level (the larger of the live envelope and the peak held since the last consumePeak call).
    func frame() -> AnalyzerFrame {
        lock.lock()
        let f = AnalyzerFrame(level: max(envOut, peakHold), vocal: vocalOut, urgent: urgentFlag)
        lock.unlock()
        return f
    }

    /// Clears the held peak. Call it once a frame has actually been sent (or is already represented).
    func consumePeak() {
        lock.lock()
        peakHold = 0
        urgentFlag = false
        lock.unlock()
    }

    func debugSnapshot() -> AnalyzerDebug {
        lock.lock()
        let d = debug
        lock.unlock()
        return d
    }

    // MARK: Audio thread

    func process(_ x: UnsafePointer<Float>, count n: Int, stride: Int) {
        guard n > 0, stride > 0 else { return }

        lock.lock()
        let s = settings
        let doReset = resetRequested
        resetRequested = false
        lock.unlock()

        if doReset || s.auto != lastAuto {
            tB.reset(); tV.reset(); tH.reset()
            learnT = 2
            fpk = -100
            lastAuto = s.auto
        }

        // Local copies keep the per-sample loop free of class-property exclusivity checks.
        var bHP = bassHP, bLP1 = bassLP1, bLP2 = bassLP2
        var vHP = vocHP, vLP = vocLP
        var hHP = hiHP, hLP = hiLP
        var lB = eB, lV = eV, lH = eH, lF = eF
        let kb = kB, kv = kV, kh = kH, kf = kF
        let tiny: Float = 1e-20                  // keeps filters out of denormal territory in digital silence

        var i = 0
        var idx = 0
        while i < n {
            let v = x[idx] + tiny
            idx += stride
            i += 1

            let b = bLP2.process(bLP1.process(bHP.process(v)))
            lB += kb * (b * b + 1e-15 - lB)
            let vv = vLP.process(vHP.process(v))
            lV += kv * (vv * vv + 1e-15 - lV)
            let h = hLP.process(hHP.process(v))
            lH += kh * (h * h + 1e-15 - lH)
            lF += kf * (v * v + 1e-15 - lF)

            blockCount += 1
            if blockCount >= blockSize {
                blockCount = 0
                runBlock(s: s, eBass: lB, eVocal: lV, eHigh: lH, eFull: lF)
            }
        }

        bassHP = bHP; bassLP1 = bLP1; bassLP2 = bLP2
        vocHP = vHP; vocLP = vLP
        hiHP = hHP; hiLP = hLP
        eB = lB; eV = lV; eH = lH; eF = lF
    }

    private func dB(_ e: Float) -> Float {
        return max(-100, 10 * log10(e + 1e-12))
    }

    private func runBlock(s: AnalyzerSettings, eBass: Float, eVocal: Float, eHigh: Float, eFull: Float) {
        let dt = Float(blockSize) / fs
        learnT = max(0, learnT - dt)
        let learning = learnT > 0

        let mFloor = -75 + s.gate * 0.55
        let mRange = max(6, 42 - s.sensitivity * 0.34)

        let dbB = dB(eBass), dbV = dB(eVocal), dbH = dB(eHigh), dbF = dB(eFull)
        var nB = tB.step(db: dbB, dt: dt, auto: s.auto, mFloor: mFloor, mRange: mRange, learningExt: learning)
        var nV = tV.step(db: dbV, dt: dt, auto: s.auto, mFloor: mFloor, mRange: mRange, learningExt: learning)
        var nH = tH.step(db: dbH, dt: dt, auto: s.auto, mFloor: mFloor, mRange: mRange, learningExt: learning)

        // Absolute silence gate (auto only): the wideband level must clear room noise, otherwise
        // per-band normalization would stretch hiss up to full scale.
        fpk = max(dbF, fpk - 6 * dt)
        var gate: Float = 1
        if s.auto {
            gate = min(1, max(0, (fpk + 54) / 8))
            nB *= gate; nV *= gate; nH *= gate
        }

        let raw: Float
        switch s.band {
        case .bass:
            raw = nB
        case .vocal:
            raw = nV
        case .full:
            let gb = min(1, 2 * (1 - s.vocalBias))
            let gv = min(1, 2 * s.vocalBias)
            raw = max(nB * gb, max(nV * gv, 0.5 * nH * gv))
        }

        let target = pow(max(0, min(1, raw)), max(0.5, s.contrast))
        var urgent = false
        if target > env {
            urgent = (target - env) > 0.3
            env += (target - env) * (1 - exp(-dt / max(0.001, s.attackMs / 1000)))
        } else {
            env += (target - env) * (1 - exp(-dt / max(0.02, s.releaseMs / 1000)))
        }
        let tau: Float = nV > venv ? 0.04 : 0.30
        venv += (nV - venv) * (1 - exp(-dt / tau))

        blocks += 1
        lock.lock()
        envOut = env
        if env > peakHold { peakHold = env }
        vocalOut = venv
        if urgent { urgentFlag = true }
        debug.bassNow = dbB; debug.bassFloor = tB.floor; debug.bassPeak = tB.peak
        debug.vocalNow = dbV; debug.vocalFloor = tV.floor; debug.vocalPeak = tV.peak
        debug.fullPeak = fpk
        debug.gate = gate
        debug.learning = learning
        debug.blocks = blocks
        lock.unlock()
    }
}
