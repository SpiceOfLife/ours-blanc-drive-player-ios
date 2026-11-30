import AVFoundation
import MediaPlayer
import UIKit

/// Plays a queue of tracks: local file if downloaded, otherwise streamed from Drive.
/// Lock screen / Control Center / headphone controls come from MPNowPlayingInfoCenter + MPRemoteCommandCenter.
@MainActor
final class Player: ObservableObject {
    static let shared = Player()

    @Published private(set) var queue: [Track] = []
    @Published private(set) var index = 0
    @Published private(set) var isPlaying = false
    @Published private(set) var position: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var loading = false
    @Published var shuffle = UserDefaults.standard.bool(forKey: "shuffle") { didSet { UserDefaults.standard.set(shuffle, forKey: "shuffle") } }
    @Published var repeatMode = UserDefaults.standard.integer(forKey: "repeat") { didSet { UserDefaults.standard.set(repeatMode, forKey: "repeat") } } // 0 off, 1 one, 2 all
    @Published private(set) var error: String?
    /// Playback speed (pitch is kept). 0.25 … 2.0
    @Published private(set) var rate: Float = 1.0
    /// A-B loop points in seconds.
    @Published private(set) var loopA: Double?
    @Published private(set) var loopB: Double?
    var loopActive: Bool { loopA != nil && loopB != nil }

    var current: Track? { queue.indices.contains(index) ? queue[index] : nil }

    private let player = AVPlayer()
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var statusObservation: NSKeyValueObservation?
    private var loadToken = 0
    private var boundaryObserver: Any?

    init() {
        player.automaticallyWaitsToMinimizeStalling = true
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main) { [weak self] t in
            MainActor.assumeIsolated { self?.tick(t) }
        }
        setupSession()
        setupRemote()
    }

    private func setupSession() {
        let s = AVAudioSession.sharedInstance()
        try? s.setCategory(.playback, mode: .default)
        NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] n in
            guard let raw = n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            MainActor.assumeIsolated {
                if type == .began { self?.setPlaying(false) }
                else if let o = n.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt,
                        AVAudioSession.InterruptionOptions(rawValue: o).contains(.shouldResume) { self?.play() }
            }
        }
        NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] n in
            guard let raw = n.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  AVAudioSession.RouteChangeReason(rawValue: raw) == .oldDeviceUnavailable else { return }
            MainActor.assumeIsolated { self?.pause() } // headphones unplugged
        }
    }

    // MARK: queue control

    func play(_ tracks: [Track], at i: Int = 0, shuffled: Bool = false) {
        guard !tracks.isEmpty else { return }
        var q = tracks, start = max(0, min(i, tracks.count - 1))
        if shuffled || shuffle {
            let first = q.remove(at: start)
            q.shuffle()
            if !shuffled { q.insert(first, at: 0) }
            start = 0
        }
        queue = q
        load(start, autoplay: true)
    }

    func toggle() { isPlaying ? pause() : play() }

    func play() {
        guard current != nil else { return }
        if player.currentItem == nil { load(index, autoplay: true); return }
        try? AVAudioSession.sharedInstance().setActive(true)
        player.play(); setPlaying(true)
    }

    func pause() { player.pause(); setPlaying(false) }

    func next() {
        guard !queue.isEmpty else { return }
        if index + 1 < queue.count { load(index + 1, autoplay: isPlaying || loading) }
        else if repeatMode == 2 { load(0, autoplay: isPlaying || loading) }
    }

    func previous() {
        if position > 3 || index == 0 { seek(to: 0); return }
        load(index - 1, autoplay: isPlaying || loading)
    }

    func seek(to s: Double) {
        let s = max(0, min(s, max(0, duration - 0.5)))
        position = s
        ChordStore.shared.didSeek()
        player.seek(to: CMTime(seconds: s, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        updateNowPlaying()
    }

    func seek(by d: Double) { seek(to: position + d) }

    @Published private(set) var scrubbing = false
    private var scrubTask: Task<Void, Never>?

    /// Wheel scrubbing: the playhead follows the wheel at once; the actual seek happens when the wheel pauses,
    /// so fast turning doesn't queue up dozens of seeks (which made streaming stutter).
    func scrub(steps: Int) {
        guard current != nil, duration > 0 else { return }
        let step = max(1, min(10, duration / 120)) // ~2 turns across the whole song
        position = max(0, min(duration - 0.5, position + Double(steps) * step))
        scrubbing = true
        scrubTask?.cancel()
        scrubTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 220_000_000)
            guard let self, !Task.isCancelled else { return }
            let target = self.position
            ChordStore.shared.didSeek()
            await self.player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                                   toleranceBefore: CMTime(seconds: 0.1, preferredTimescale: 600), toleranceAfter: .zero)
            if !Task.isCancelled { self.scrubbing = false; self.updateNowPlaying() }
        }
    }

    func stop() {
        player.replaceCurrentItem(with: nil)
        queue = []; index = 0; position = 0; duration = 0
        setPlaying(false)
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    // MARK: stems

    private var pendingSeek: Double?

    /// Re-opens the current song (e.g. to switch between stems and the original) at the same spot.
    func reloadCurrent() {
        guard current != nil else { return }
        let pos = position, a = loopA, b = loopB, wasPlaying = isPlaying
        load(index, autoplay: wasPlaying)
        pendingSeek = pos
        loopA = a; loopB = b; armLoop()
    }

    func applyStemMix() {
        guard let item = player.currentItem, let mix = StemStore.shared.mix(for: item.asset) else { return }
        item.audioMix = mix
    }

    var playingStems: Bool { player.currentItem?.asset is AVComposition }

    // MARK: ear-copy tools

    func setRate(_ r: Float) {
        let v = (max(0.25, min(2.0, r)) * 20).rounded() / 20 // 5 % steps
        rate = v
        player.defaultRate = v
        if isPlaying { player.rate = v }
        updateNowPlaying()
    }

    func setA() {
        guard current != nil else { return }
        loopA = position
        if let b = loopB, b <= position + 0.2 { loopB = nil }
        armLoop()
    }

    func setB() {
        guard current != nil else { return }
        let a = loopA ?? 0
        guard position > a + 0.2 else { return }
        loopA = a
        loopB = position
        armLoop()
        seek(to: a)
    }

    /// Fine-tunes the loop end (or start, while only A is set) by 0.1 s per step.
    func nudgeLoop(_ steps: Int) {
        let d = Double(steps) * 0.1
        if let b = loopB, let a = loopA {
            loopB = min(max(a + 0.2, b + d), max(a + 0.2, duration))
        } else if let a = loopA {
            loopA = max(0, min(a + d, max(0, duration - 0.5)))
            seek(to: loopA!)
        }
        armLoop()
    }

    func clearLoop() { loopA = nil; loopB = nil; armLoop() }

    private func armLoop() {
        if let o = boundaryObserver { player.removeTimeObserver(o); boundaryObserver = nil }
        guard let a = loopA, let b = loopB, b > a else { return }
        boundaryObserver = player.addBoundaryTimeObserver(forTimes: [NSValue(time: CMTime(seconds: b, preferredTimescale: 600))],
                                                          queue: .main) { [weak self] in
            MainActor.assumeIsolated { self?.seek(to: a) }
        }
    }

    // MARK: loading

    private func load(_ i: Int, autoplay: Bool) {
        guard queue.indices.contains(i) else { return }
        index = i
        position = 0; duration = 0; error = nil
        loopA = nil; loopB = nil; armLoop()
        ChordStore.shared.trackChanged(queue[i].id)
        let t = queue[i]
        loadToken += 1
        updateNowPlaying()
        if StemStore.shared.mixerOn && StemStore.shared.hasStems(t.id) {
            loading = true
            let token = loadToken
            Task {
                if let item = await StemStore.shared.playerItem(for: t), token == self.loadToken {
                    self.start(item, autoplay: autoplay)
                } else if token == self.loadToken {
                    self.loading = false; self.error = "Can't open the stems."
                }
            }
            return
        }
        if let local = Downloads.shared.localURL(t) ?? Library.shared.localURL(t) {
            start(AVPlayerItem(url: local), autoplay: autoplay)
            return
        }
        guard Auth.shared.isSignedIn else {
            error = "Offline — this song is not downloaded."
            setPlaying(false)
            return
        }
        loading = true
        start(AVPlayerItem(asset: DriveResourceLoader.shared.asset(for: t)), autoplay: autoplay)
    }

    private func start(_ item: AVPlayerItem, autoplay: Bool) {
        if let e = endObserver { NotificationCenter.default.removeObserver(e) }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.finished() }
        }
        statusObservation = item.observe(\.status) { [weak self] it, _ in
            Task { @MainActor in
                guard let self else { return }
                if it.status == .readyToPlay {
                    if it.audioMix == nil { ChordStore.shared.attach(to: it) }
                    self.loading = false
                    if let p = self.pendingSeek { self.pendingSeek = nil; self.seek(to: p) }
                    let d = it.duration.seconds
                    if d.isFinite { self.duration = d }
                    self.updateNowPlaying()
                } else if it.status == .failed {
                    self.loading = false
                    let e = it.error as NSError?
                    let offline = (e?.underlyingErrors ?? []).contains { ($0 as NSError).domain == NSURLErrorDomain } || e?.domain == NSURLErrorDomain
                    self.error = offline ? "Can't reach Google Drive — check the connection." : "Can't play this file (\(self.current.map { $0.ext.isEmpty ? $0.mime : $0.ext.uppercased() } ?? ""))."
                    self.setPlaying(false)
                }
            }
        }
        item.audioTimePitchAlgorithm = .spectral
        player.replaceCurrentItem(with: item)
        if autoplay {
            try? AVAudioSession.sharedInstance().setActive(true)
            player.play(); setPlaying(true)
        } else { setPlaying(false) }
        prefetchNext()
    }

    /// Downloads nothing, but warms the token so the next stream starts quickly.
    private func prefetchNext() { Task { _ = try? await Auth.shared.token() } }

    private func finished() {
        if repeatMode == 1 { seek(to: 0); player.play(); return }
        if index + 1 < queue.count { load(index + 1, autoplay: true) }
        else if repeatMode == 2 { load(0, autoplay: true) }
        else { setPlaying(false); seek(to: 0) }
    }

    private func tick(_ t: CMTime) {
        guard !loading, !scrubbing else { return }
        position = t.seconds.isFinite ? t.seconds : 0
        if let a = loopA, let b = loopB, isPlaying, position > b + 0.3 || position < a - 0.3 { seek(to: a) }
        if duration == 0, let d = player.currentItem?.duration.seconds, d.isFinite { duration = d; updateNowPlaying() }
    }

    private func setPlaying(_ p: Bool) {
        isPlaying = p
        updateNowPlaying()
    }

    // MARK: lock screen

    private func setupRemote() {
        let c = MPRemoteCommandCenter.shared()
        c.playCommand.addTarget { [weak self] _ in MainActor.assumeIsolated { self?.play() }; return .success }
        c.pauseCommand.addTarget { [weak self] _ in MainActor.assumeIsolated { self?.pause() }; return .success }
        c.togglePlayPauseCommand.addTarget { [weak self] _ in MainActor.assumeIsolated { self?.toggle() }; return .success }
        c.nextTrackCommand.addTarget { [weak self] _ in MainActor.assumeIsolated { self?.next() }; return .success }
        c.previousTrackCommand.addTarget { [weak self] _ in MainActor.assumeIsolated { self?.previous() }; return .success }
        c.changePlaybackPositionCommand.addTarget { [weak self] e in
            guard let e = e as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            MainActor.assumeIsolated { self?.seek(to: e.positionTime) }; return .success
        }
    }

    private var artKeyShown: String?
    private var artwork: MPMediaItemArtwork?

    func updateNowPlaying() {
        guard let t = current else { MPNowPlayingInfoCenter.default().nowPlayingInfo = nil; return }
        let album = Library.shared.albums.first { $0.id == t.albumKey }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: t.displayTitle,
            MPMediaItemPropertyArtist: t.displayArtist,
            MPMediaItemPropertyAlbumTitle: album?.title ?? t.album ?? "",
            MPNowPlayingInfoPropertyElapsedPlaybackTime: position,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? Double(rate) : 0.0,
            MPNowPlayingInfoPropertyPlaybackQueueIndex: index,
            MPNowPlayingInfoPropertyPlaybackQueueCount: queue.count,
        ]
        if artKeyShown != t.albumKey {
            artKeyShown = t.albumKey
            artwork = ArtStore.shared.image(t.albumKey).map { img in MPMediaItemArtwork(boundsSize: img.size) { _ in img } }
        }
        if let artwork { info[MPMediaItemPropertyArtwork] = artwork }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
}
