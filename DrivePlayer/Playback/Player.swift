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

    var current: Track? { queue.indices.contains(index) ? queue[index] : nil }

    private let player = AVPlayer()
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var statusObservation: NSKeyValueObservation?
    private var loadToken = 0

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
        player.seek(to: CMTime(seconds: s, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        updateNowPlaying()
    }

    func seek(by d: Double) { seek(to: position + d) }

    func stop() {
        player.replaceCurrentItem(with: nil)
        queue = []; index = 0; position = 0; duration = 0
        setPlaying(false)
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    // MARK: loading

    private func load(_ i: Int, autoplay: Bool) {
        guard queue.indices.contains(i) else { return }
        index = i
        position = 0; duration = 0; error = nil
        let t = queue[i]
        loadToken += 1
        let token = loadToken
        updateNowPlaying()
        if let local = Downloads.shared.localURL(t) {
            start(AVPlayerItem(url: local), autoplay: autoplay)
            return
        }
        loading = true
        Task {
            do {
                let bearer = try await Auth.shared.token()
                guard token == self.loadToken else { return }
                let asset = AVURLAsset(url: Drive.mediaURL(t.id),
                                       options: ["AVURLAssetHTTPHeaderFieldsKey": ["Authorization": "Bearer \(bearer)"]])
                self.start(AVPlayerItem(asset: asset), autoplay: autoplay)
            } catch {
                guard token == self.loadToken else { return }
                self.loading = false
                self.error = "Offline — this song is not downloaded."
                self.setPlaying(false)
            }
        }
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
                    self.loading = false
                    let d = it.duration.seconds
                    if d.isFinite { self.duration = d }
                    self.updateNowPlaying()
                } else if it.status == .failed {
                    self.loading = false
                    self.error = it.error?.localizedDescription ?? "Can't play this file."
                    self.setPlaying(false)
                }
            }
        }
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
        guard !loading else { return }
        position = t.seconds.isFinite ? t.seconds : 0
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
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0,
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
