import AVFoundation
import UIKit

/// The click-wheel "clicker": a short synthesized tick plus a light haptic.
@MainActor
final class Feedback {
    static let shared = Feedback()

    var clicker: Bool {
        get { UserDefaults.standard.object(forKey: "clicker") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "clicker") }
    }
    var haptics: Bool {
        get { UserDefaults.standard.object(forKey: "haptics") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "haptics") }
    }

    private var tickPlayers: [AVAudioPlayer] = []
    private var clickPlayers: [AVAudioPlayer] = []
    private var nextTick = 0, nextClick = 0
    private let selection = UISelectionFeedbackGenerator()
    private let impact = UIImpactFeedbackGenerator(style: .light)

    init() {
        let tick = Self.wav(freq: 2600, length: 0.012, decay: 600, noise: 0.5, gain: 0.35)
        let click = Self.wav(freq: 1400, length: 0.03, decay: 250, noise: 0.6, gain: 0.4)
        tickPlayers = (0..<4).compactMap { _ in try? AVAudioPlayer(data: tick) }
        clickPlayers = (0..<2).compactMap { _ in try? AVAudioPlayer(data: click) }
        (tickPlayers + clickPlayers).forEach { $0.prepareToPlay() }
        selection.prepare(); impact.prepare()
    }

    func tick() {
        if haptics { selection.selectionChanged(); selection.prepare() }
        guard clicker, !tickPlayers.isEmpty else { return }
        let p = tickPlayers[nextTick % tickPlayers.count]; nextTick += 1
        p.currentTime = 0; p.play()
    }

    func click() {
        if haptics { impact.impactOccurred(); impact.prepare() }
        guard clicker, !clickPlayers.isEmpty else { return }
        let p = clickPlayers[nextClick % clickPlayers.count]; nextClick += 1
        p.currentTime = 0; p.play()
    }

    private static func wav(freq: Double, length: Double, decay: Double, noise: Double, gain: Double) -> Data {
        let sr = 44100, n = Int(length * Double(sr))
        var samples = [Int16](repeating: 0, count: n)
        var seed: UInt32 = 12345
        for i in 0..<n {
            let t = Double(i) / Double(sr)
            seed = seed &* 1103515245 &+ 12345
            let r = Double(Int32(bitPattern: seed) >> 8) / Double(1 << 23)
            let v = (sin(2 * .pi * freq * t) * (1 - noise) + r * noise) * exp(-t * decay) * gain
            samples[i] = Int16(max(-1, min(1, v)) * 32767)
        }
        var d = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        d.append(contentsOf: Array("RIFF".utf8)); u32(UInt32(36 + n * 2)); d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(1); u32(UInt32(sr)); u32(UInt32(sr * 2)); u16(2); u16(16)
        d.append(contentsOf: Array("data".utf8)); u32(UInt32(n * 2))
        samples.withUnsafeBytes { d.append(contentsOf: $0) }
        return d
    }
}
