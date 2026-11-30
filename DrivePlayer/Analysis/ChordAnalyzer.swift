import Accelerate
import Foundation

/// Real-time chord recognition from the playing audio.
///
/// Audio arrives from the player's processing tap (`feed`, on the audio thread). Every hop (~90 ms) the last
/// 8192 samples are analysed on a background queue: FFT → chroma (12 pitch classes) and bass chroma →
/// smoothed → matched against chord templates. A chord is reported only after it has won a few hops in a row.
final class ChordAnalyzer: @unchecked Sendable {
    static let names = ["C", "Db", "D", "Eb", "E", "F", "F#", "G", "Ab", "A", "Bb", "B"]

    struct Quality { let suffix: String; let tones: [Int: Float]; let bias: Float }
    static let qualities: [Quality] = [
        .init(suffix: "", tones: [0: 1, 4: 1, 7: 0.8], bias: 1.0),
        .init(suffix: "m", tones: [0: 1, 3: 1, 7: 0.8], bias: 1.0),
        .init(suffix: "7", tones: [0: 1, 4: 1, 7: 0.7, 10: 0.9], bias: 0.97),
        .init(suffix: "maj7", tones: [0: 1, 4: 1, 7: 0.7, 11: 0.9], bias: 0.97),
        .init(suffix: "m7", tones: [0: 1, 3: 1, 7: 0.7, 10: 0.9], bias: 0.97),
        .init(suffix: "m7b5", tones: [0: 1, 3: 1, 6: 0.9, 10: 0.9], bias: 0.95),
        .init(suffix: "dim7", tones: [0: 1, 3: 1, 6: 0.9, 9: 0.9], bias: 0.93),
        .init(suffix: "sus4", tones: [0: 1, 5: 1, 7: 0.8], bias: 0.95),
        .init(suffix: "aug", tones: [0: 1, 4: 1, 8: 0.9], bias: 0.92),
    ]

    /// Called on the analysis queue: (label, key).
    var onChord: (@Sendable (String, String?) -> Void)?

    private let N = 8192, hop = 4096, ringSize = 16384
    private let lock = NSLock()
    private var ring: [Float]
    private var writeIdx = 0, sinceHop = 0, filled = 0
    private(set) var sampleRate: Double = 44100
    /// Set by the tap's prepare callback, read in process (audio thread).
    var tapStride = 1, tapIsFloat = true

    private let queue = DispatchQueue(label: "app.oursblanc.driveplayer.chords", qos: .userInitiated)
    private let fft: FFTSetup
    private let window: [Float]
    private var binPC: [Int] = [], binWeight: [Float] = [], bassBins: [Int] = []
    private var mapRate: Double = 0

    // analysis state (queue only)
    private var smooth = [Float](repeating: 0, count: 12)
    private var smoothBass = [Float](repeating: 0, count: 12)
    private var keyAcc = [Float](repeating: 0, count: 12)
    private var current = ""
    private var candidate = "", candidateCount = 0
    private var hopsSinceKey = 0
    private var key: String?

    init() {
        ring = [Float](repeating: 0, count: ringSize)
        fft = vDSP_create_fftsetup(13, FFTRadix(kFFTRadix2))!
        window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: 8192, isHalfWindow: false)
    }

    deinit { vDSP_destroy_fftsetup(fft) }

    func setSampleRate(_ sr: Double) { lock.lock(); sampleRate = sr; lock.unlock() }

    /// Audio thread. `stride` > 1 for interleaved input (first channel is used).
    func feed(_ p: UnsafePointer<Float>, count: Int, stride: Int) {
        var frame: [Float]?
        lock.lock()
        for i in 0..<count {
            ring[writeIdx] = p[i * stride]
            writeIdx = (writeIdx + 1) & (ringSize - 1)
        }
        filled = min(ringSize, filled + count)
        sinceHop += count
        if sinceHop >= hop && filled >= N {
            sinceHop = 0
            var f = [Float](repeating: 0, count: N)
            var r = (writeIdx - N + ringSize) & (ringSize - 1)
            for i in 0..<N { f[i] = ring[r]; r = (r + 1) & (ringSize - 1) }
            frame = f
        }
        let sr = sampleRate
        lock.unlock()
        if let frame { queue.async { self.analyze(frame, sr) } }
    }

    /// After a seek or track change: forget the smoothed state (and the key on a new track).
    func reset(newTrack: Bool) {
        lock.lock(); filled = 0; sinceHop = 0; lock.unlock()
        queue.async {
            self.smooth = .init(repeating: 0, count: 12); self.smoothBass = .init(repeating: 0, count: 12)
            self.current = ""; self.candidate = ""; self.candidateCount = 0
            if newTrack { self.keyAcc = .init(repeating: 0, count: 12); self.key = nil; self.hopsSinceKey = 0 }
        }
    }

    private func buildMap(_ sr: Double) {
        mapRate = sr
        binPC = .init(repeating: -1, count: N / 2); binWeight = .init(repeating: 0, count: N / 2); bassBins = []
        for k in 1..<(N / 2) {
            let f = Double(k) * sr / Double(N)
            let midi = 69 + 12 * log2(f / 440)
            let pc = (Int(midi.rounded()) % 12 + 12) % 12
            let detune = abs(midi - midi.rounded()) // 0 … 0.5
            if f >= 55 && f <= 2100 { binPC[k] = pc; binWeight[k] = Float(1 - detune) }
            if f >= 40 && f <= 220 { bassBins.append(k) }
        }
    }

    private func analyze(_ frame: [Float], _ sr: Double) {
        if sr != mapRate { buildMap(sr) }
        var rms: Float = 0
        vDSP_rmsqv(frame, 1, &rms, vDSP_Length(N))
        if rms < 0.004 { decide("N.C."); return }

        var x = [Float](repeating: 0, count: N)
        vDSP_vmul(frame, 1, window, 1, &x, 1, vDSP_Length(N))
        var re = [Float](repeating: 0, count: N / 2), im = [Float](repeating: 0, count: N / 2)
        var mags = [Float](repeating: 0, count: N / 2)
        re.withUnsafeMutableBufferPointer { rp in
            im.withUnsafeMutableBufferPointer { ip in
                var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                x.withUnsafeBufferPointer { xp in
                    xp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: N / 2) { vDSP_ctoz($0, 2, &split, 1, vDSP_Length(N / 2)) }
                }
                vDSP_fft_zrip(fft, &split, 1, 13, FFTDirection(FFT_FORWARD))
                vDSP_zvmags(&split, 1, &mags, 1, vDSP_Length(N / 2))
            }
        }

        var chroma = [Float](repeating: 0, count: 12), bass = [Float](repeating: 0, count: 12)
        for k in 1..<(N / 2) where binPC[k] >= 0 {
            chroma[binPC[k]] += log1pf(sqrtf(mags[k]) * 2) * binWeight[k]
        }
        for k in bassBins where binPC[k] >= 0 { bass[binPC[k]] += sqrtf(mags[k]) }
        normalize(&chroma); normalize(&bass)
        for i in 0..<12 {
            smooth[i] = smooth[i] * 0.6 + chroma[i] * 0.4
            smoothBass[i] = smoothBass[i] * 0.6 + bass[i] * 0.4
            keyAcc[i] += chroma[i]
        }

        // template match
        var best = "", bestScore: Float = -1, bestRoot = 0, bestQ = 0
        let norm = sqrtf(smooth.reduce(0) { $0 + $1 * $1 }) + 1e-6
        for root in 0..<12 {
            for (qi, q) in Self.qualities.enumerated() {
                var dot: Float = 0, tn: Float = 0
                for (iv, w) in q.tones { dot += smooth[(root + iv) % 12] * w; tn += w * w }
                var score = dot / (norm * sqrtf(tn)) * q.bias
                score += 0.12 * smoothBass[root]
                if score > bestScore { bestScore = score; best = Self.names[root] + q.suffix; bestRoot = root; bestQ = qi }
            }
        }
        if bestScore < 0.45 { decide("N.C."); return }
        // slash chord when the bass clearly sits on another chord tone
        if let bp = smoothBass.indices.max(by: { smoothBass[$0] < smoothBass[$1] }), bp != bestRoot, smoothBass[bp] > 0.8,
           smoothBass[bestRoot] < 0.5, Self.qualities[bestQ].tones[(bp - bestRoot + 12) % 12] != nil {
            best += "/" + Self.names[bp]
        }

        hopsSinceKey += 1
        if hopsSinceKey >= 20 { hopsSinceKey = 0; key = estimateKey() }
        decide(best)
    }

    private func decide(_ label: String) {
        if label == current { candidate = ""; candidateCount = 0; return }
        if label == candidate { candidateCount += 1 } else { candidate = label; candidateCount = 1 }
        if candidateCount >= 3 {
            current = label; candidate = ""; candidateCount = 0
            onChord?(label, key)
        }
    }

    private func normalize(_ v: inout [Float]) {
        let m = v.max() ?? 0
        if m > 0 { for i in v.indices { v[i] /= m } }
    }

    /// Krumhansl–Schmuckler key estimate from the chroma heard so far.
    private func estimateKey() -> String? {
        let major: [Float] = [6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88]
        let minor: [Float] = [6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17]
        guard keyAcc.reduce(0, +) > 0 else { return nil }
        func corr(_ a: [Float], _ b: [Float]) -> Float {
            let ma = a.reduce(0, +) / 12, mb = b.reduce(0, +) / 12
            var n: Float = 0, da: Float = 0, db: Float = 0
            for i in 0..<12 { n += (a[i] - ma) * (b[i] - mb); da += (a[i] - ma) * (a[i] - ma); db += (b[i] - mb) * (b[i] - mb) }
            return n / (sqrtf(da * db) + 1e-6)
        }
        var best: (Float, String) = (-2, "")
        for t in 0..<12 {
            let rot = (0..<12).map { keyAcc[($0 + t) % 12] }
            let cM = corr(rot, major), cm = corr(rot, minor)
            if cM > best.0 { best = (cM, Self.names[t] + " major") }
            if cm > best.0 { best = (cm, Self.names[t] + " minor") }
        }
        return best.1
    }
}
