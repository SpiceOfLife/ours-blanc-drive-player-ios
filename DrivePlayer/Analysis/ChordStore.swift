import AVFoundation
import MediaToolbox

/// Connects the player to the chord analyzer and keeps a chord chart (time → chord) per track.
@MainActor
final class ChordStore: ObservableObject {
    static let shared = ChordStore()

    struct Entry: Codable, Hashable { var time: Double; var chord: String }

    @Published private(set) var chord: String?
    @Published private(set) var key: String?
    @Published private(set) var chart: [Entry] = []

    var enabled: Bool {
        get { UserDefaults.standard.object(forKey: "chords") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "chords"); objectWillChange.send() }
    }

    let analyzer = ChordAnalyzer()
    private var trackID: String?
    private let dir: URL = {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("chords")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    init() {
        analyzer.onChord = { label, key in
            Task { @MainActor in ChordStore.shared.report(label, key) }
        }
    }

    // MARK: player hooks

    func trackChanged(_ id: String) {
        trackID = id
        chord = nil; key = nil
        chart = (try? JSONDecoder().decode([Entry].self, from: Data(contentsOf: file(id)))) ?? []
        analyzer.reset(newTrack: true)
    }

    func didSeek() {
        chord = nil
        analyzer.reset(newTrack: false)
    }

    /// Installs the audio tap on a ready item (or removes it when analysis is off).
    func attach(to item: AVPlayerItem) {
        guard enabled else { item.audioMix = nil; return }
        Task {
            guard let track = try? await item.asset.loadTracks(withMediaType: .audio).first,
                  let tap = AudioTap.make(analyzer) else { return }
            let params = AVMutableAudioMixInputParameters(track: track)
            params.audioTapProcessor = tap
            let mix = AVMutableAudioMix()
            mix.inputParameters = [params]
            item.audioMix = mix
        }
    }

    // MARK: chart

    private func report(_ label: String, _ key: String?) {
        if let key { self.key = key }
        chord = label == "N.C." ? nil : label
        let player = Player.shared
        guard let id = trackID, id == player.current?.id, player.isPlaying, label != "N.C." else { return }
        // the analysis window + confirmation hops lag the audio by ~0.4 s
        let t = max(0, player.position - 0.4 * Double(player.rate))
        chart.removeAll { abs($0.time - t) < 1.0 }
        let i = chart.firstIndex { $0.time > t } ?? chart.count
        if i > 0, chart[i - 1].chord == label { return } // same chord continues
        chart.insert(Entry(time: t, chord: label), at: i)
        save()
    }

    func clearChart() {
        chart = []
        if let id = trackID { try? FileManager.default.removeItem(at: file(id)) }
    }

    /// The chord at a given time, from the chart.
    func chartChord(at t: Double) -> String? { chart.last { $0.time <= t }?.chord }

    private func file(_ id: String) -> URL {
        dir.appendingPathComponent(id.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_") + ".json")
    }

    private var saveTask: Task<Void, Never>?
    private func save() {
        guard let id = trackID else { return }
        let data = try? JSONEncoder().encode(chart), url = file(id)
        saveTask?.cancel()
        saveTask = Task.detached(priority: .background) {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            if !Task.isCancelled { try? data?.write(to: url, options: .atomic) }
        }
    }
}

/// MTAudioProcessingTap that hands the decoded audio to the analyzer and passes it through untouched.
enum AudioTap {
    static func make(_ analyzer: ChordAnalyzer) -> MTAudioProcessingTap? {
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: UnsafeMutableRawPointer(Unmanaged.passRetained(analyzer).toOpaque()),
            init: { _, clientInfo, storageOut in storageOut.pointee = clientInfo },
            finalize: { tap in
                Unmanaged<ChordAnalyzer>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release()
            },
            prepare: { tap, _, format in
                let a = Unmanaged<ChordAnalyzer>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                a.setSampleRate(format.pointee.mSampleRate)
                let interleaved = format.pointee.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
                let isFloat = format.pointee.mFormatFlags & kAudioFormatFlagIsFloat != 0
                a.tapStride = interleaved ? Int(format.pointee.mChannelsPerFrame) : 1
                a.tapIsFloat = isFloat
            },
            unprepare: nil,
            process: { tap, frames, _, bufferList, framesOut, flagsOut in
                guard MTAudioProcessingTapGetSourceAudio(tap, frames, bufferList, flagsOut, nil, framesOut) == noErr else { return }
                let a = Unmanaged<ChordAnalyzer>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                guard a.tapIsFloat else { return }
                let stride = a.tapStride
                let abl = UnsafeMutableAudioBufferListPointer(bufferList)
                guard let buf = abl.first, let data = buf.mData else { return }
                a.feed(data.assumingMemoryBound(to: Float.self), count: Int(framesOut.pointee), stride: stride)
            })
        var tap: MTAudioProcessingTap? // Xcode 26 SDK: the out-parameter is no longer Unmanaged
        guard MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PostEffects, &tap) == noErr else {
            return nil
        }
        return tap
    }
}
