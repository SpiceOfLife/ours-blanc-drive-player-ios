import AVFoundation
import MediaPlayer
import SwiftUI

/// System volume, read via AVAudioSession and set through a hidden MPVolumeView slider
/// (the only supported way for an app to change the device volume).
@MainActor
final class Volume: ObservableObject {
    static let shared = Volume()

    @Published private(set) var level: Float = AVAudioSession.sharedInstance().outputVolume
    fileprivate weak var slider: UISlider?
    private var observation: NSKeyValueObservation?

    init() {
        try? AVAudioSession.sharedInstance().setActive(true)
        observation = AVAudioSession.sharedInstance().observe(\.outputVolume) { [weak self] s, _ in
            let v = s.outputVolume
            Task { @MainActor in self?.level = v }
        }
    }

    func step(_ steps: Int) {
        let v = max(0, min(1, (slider?.value ?? level) + Float(steps) / 32))
        level = v
        slider?.value = v
        slider?.sendActions(for: .valueChanged)
    }
}

/// Invisible MPVolumeView that also suppresses the system volume HUD while the app is in front.
struct HiddenVolumeView: UIViewRepresentable {
    func makeUIView(context: Context) -> MPVolumeView {
        let v = MPVolumeView(frame: CGRect(x: -200, y: -200, width: 100, height: 40))
        v.alpha = 0.011
        v.isUserInteractionEnabled = false
        Task { @MainActor in
            Volume.shared.slider = v.subviews.compactMap { $0 as? UISlider }.first
        }
        return v
    }
    func updateUIView(_ uiView: MPVolumeView, context: Context) {}
}
