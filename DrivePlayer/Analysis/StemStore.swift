import AVFoundation
import DemucsMLX
import MLX

/// AI stem separation (HTDemucs, on device via MLX) and the stem mixer.
///
/// Separation writes vocals / drums / bass / other as AAC files per track. When stems exist and the mixer is
/// on, the player plays an AVComposition of the four files in sync, and each stem's level is an audio-mix
/// volume — so mute/solo changes are instant and speed, A-B loop and seeking keep working.
@MainActor
final class StemStore: ObservableObject {
    static let shared = StemStore()
    static let stems = ["vocals", "drums", "bass", "other"]
    static let labels = ["vocals": "Vocals", "drums": "Drums", "bass": "Bass", "other": "Other"]

    @Published private(set) var jobTrack: String?
    @Published private(set) var progress: Float = 0
    @Published private(set) var stage = ""
    @Published private(set) var lastError: String?
    /// Stem name → audible.
    @Published private(set) var enabledStems: Set<String> = Set(stems)
    /// Play the stems (mixer) instead of the original file, when stems exist.
    @Published private(set) var mixerOn = true

    private var token: DemucsCancelToken?
    private let root: URL = {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("stems")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        var u = d; var rv = URLResourceValues(); rv.isExcludedFromBackup = true; try? u.setResourceValues(rv)
        return d
    }()

    private func dir(_ id: String) -> URL {
        root.appendingPathComponent(id.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_"), isDirectory: true)
    }

    func hasStems(_ id: String) -> Bool {
        Self.stems.allSatisfy { FileManager.default.fileExists(atPath: dir(id).appendingPathComponent("\($0).m4a").path) }
    }

    var isWorking: Bool { jobTrack != nil }

    // MARK: separation

    func separate(_ t: Track) {
        guard jobTrack == nil else { return }
        jobTrack = t.id; progress = 0; stage = "Preparing…"; lastError = nil
        let out = dir(t.id)
        Task {
            do {
                let input = try await sourceFile(for: t)
                stage = UserDefaults.standard.bool(forKey: "demucsModelReady")
                    ? "Loading AI model…" : "Downloading AI model (first time only)…"
                Memory.cacheLimit = 2 * 1024 * 1024 // keeps peak memory near 1.3 GB on iPhone
                let separator = try await Task.detached(priority: .userInitiated) {
                    try DemucsSeparator(modelName: "htdemucs",
                                        parameters: DemucsSeparationParameters(shifts: 1, overlap: 0.25, batchSize: 1))
                }.value
                UserDefaults.standard.set(true, forKey: "demucsModelReady")
                let token = DemucsCancelToken()
                self.token = token
                let result: DemucsSeparationResult = try await withCheckedThrowingContinuation { cont in
                    separator.separate(fileAt: input, cancelToken: token, progress: { p in
                        Task { @MainActor in
                            StemStore.shared.progress = p.fraction
                            StemStore.shared.stage = p.stage
                        }
                    }, completion: { cont.resume(with: $0) })
                }
                stage = "Saving stems…"
                try await Task.detached(priority: .userInitiated) {
                    try? FileManager.default.removeItem(at: out)
                    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
                    for (name, audio) in result.stems where StemStore.stems.contains(name) {
                        try AudioIO.writeAudio(audio, to: out.appendingPathComponent("\(name).m4a"), format: .aac(bitRate: 192_000))
                    }
                }.value
                if input.path.hasPrefix(FileManager.default.temporaryDirectory.path) { try? FileManager.default.removeItem(at: input) }
                finish(nil)
                if Player.shared.current?.id == t.id { mixerOn = true; Player.shared.reloadCurrent() }
            } catch {
                finish((error as? DemucsError).map { "\($0)" } ?? error.localizedDescription)
            }
        }
    }

    func cancel() { token?.cancel() }

    private func finish(_ error: String?) {
        jobTrack = nil; token = nil; progress = 0; stage = ""
        lastError = error
    }

    /// A local copy of the track: downloaded / on-iPhone file, or fetched from Drive into a temp file.
    private func sourceFile(for t: Track) async throws -> URL {
        if let u = Downloads.shared.localURL(t) ?? Library.shared.localURL(t) { return u }
        stage = "Fetching the song…"
        let data = try await Drive.get(Drive.mediaURL(t.id))
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(t.id + "." + (t.ext.isEmpty ? "mp3" : t.ext))
        try data.write(to: tmp, options: .atomic)
        return tmp
    }

    func deleteStems(_ id: String) {
        try? FileManager.default.removeItem(at: dir(id))
        if Player.shared.current?.id == id { Player.shared.reloadCurrent() }
        objectWillChange.send()
    }

    // MARK: mixer

    func toggle(_ stem: String) {
        if enabledStems.contains(stem) { enabledStems.remove(stem) } else { enabledStems.insert(stem) }
        Player.shared.applyStemMix()
    }

    func solo(_ stem: String) {
        enabledStems = enabledStems == [stem] ? Set(Self.stems) : [stem]
        Player.shared.applyStemMix()
    }

    func allOn() { enabledStems = Set(Self.stems); Player.shared.applyStemMix() }

    func setMixer(_ on: Bool) {
        guard on != mixerOn else { return }
        mixerOn = on
        Player.shared.reloadCurrent()
    }

    /// The four stems as one composition, plus a mix that sets each stem's level. Nil when there are no stems.
    func playerItem(for t: Track) async -> AVPlayerItem? {
        guard mixerOn, hasStems(t.id) else { return nil }
        let comp = AVMutableComposition()
        var trackIDs: [String: CMPersistentTrackID] = [:]
        for name in Self.stems {
            let asset = AVURLAsset(url: dir(t.id).appendingPathComponent("\(name).m4a"))
            guard let src = try? await asset.loadTracks(withMediaType: .audio).first,
                  let range = try? await src.load(.timeRange),
                  let dst = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else { return nil }
            try? dst.insertTimeRange(range, of: src, at: .zero)
            trackIDs[name] = dst.trackID
        }
        let item = AVPlayerItem(asset: comp)
        compositionTracks = trackIDs
        item.audioMix = mix(for: comp)
        return item
    }

    private var compositionTracks: [String: CMPersistentTrackID] = [:]

    func mix(for asset: AVAsset) -> AVAudioMix? {
        guard let comp = asset as? AVComposition else { return nil }
        let params: [AVMutableAudioMixInputParameters] = compositionTracks.compactMap { name, id in
            guard let track = comp.track(withTrackID: id) else { return nil }
            let p = AVMutableAudioMixInputParameters(track: track)
            p.setVolume(enabledStems.contains(name) ? 1 : 0, at: .zero)
            return p
        }
        let m = AVMutableAudioMix()
        m.inputParameters = params
        return m
    }
}
