import AVFoundation
import Observation
#if os(iOS)
import UIKit
#endif

/// Owns one radio session. The radio chooses track order, while AVQueuePlayer
/// owns the handoff between the playing item and its buffered successor.
@MainActor @Observable
final class MusicPlaybackEngine {
    typealias Resolver = @Sendable (String, Int?) async throws -> MusicAudioSource

    @MainActor private final class Entry {
        let track: MusicItem
        let source: MusicAudioSource
        let item: AVPlayerItem
        var status: NSKeyValueObservation?
        var artwork: Task<Void, Never>?

        init(_ track: MusicItem, _ source: MusicAudioSource) {
            self.track = track
            self.source = source
            item = source.makeItem()
        }

        isolated deinit { artwork?.cancel() }
    }

    private(set) weak var radio: MusicRadio?
    private(set) var isSetting = true
    private(set) var playbackError: String?
    private var wantsPlayback = true
    private var interrupted = false
    private let resolve: Resolver
    private let player = AVQueuePlayer()
    private var current: Entry?
    private var next: Entry?
    private var resumeAt: Double = 0
    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored private var preparing: Task<Void, Never>?
    @ObservationIgnored private var stallRecovery: Task<Void, Never>?
    @ObservationIgnored private var playbackObservation: NSKeyValueObservation?
    @ObservationIgnored private var queueObservation: NSKeyValueObservation?
    @ObservationIgnored private var notifications: [NSObjectProtocol] = []
    #if !os(macOS)
    @ObservationIgnored private var controls: MusicRemoteControls?
    #endif

    var isPlaying: Bool { wantsPlayback && !interrupted && playbackError == nil && !isSetting }
    var position: Double { player.currentTime().seconds }
    var duration: Double { current?.source.duration ?? current?.item.duration.seconds ?? 0 }

    init(resolve: @escaping Resolver = MusicAudioSource.resolve) {
        self.resolve = resolve
        player.actionAtItemEnd = .advance
        #if os(iOS)
        player.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
        #endif
        queueObservation = player.observe(\.currentItem, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.queueChanged() }
        }
        playbackObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.notePlayback() }
        }
        observeEvents()
    }

    isolated deinit {
        loading?.cancel()
        preparing?.cancel()
        stallRecovery?.cancel()
        for observer in notifications { NotificationCenter.default.removeObserver(observer) }
    }

    func stop() {
        radio = nil
        wantsPlayback = false
        queueObservation = nil
        playbackObservation = nil
        for observer in notifications { NotificationCenter.default.removeObserver(observer) }
        notifications.removeAll()
        clearQueue()
        #if !os(macOS)
        controls = nil
        #endif
    }

    private func clearQueue() {
        loading?.cancel()
        preparing?.cancel()
        stallRecovery?.cancel()
        preparing = nil
        current = nil
        next = nil
        player.pause()
        player.removeAllItems()
    }

    func play(_ radio: MusicRadio, automatic: Bool = false) {
        self.radio = radio
        guard !radio.current.isPlaylist else { return }
        if !automatic { wantsPlayback = true }
        playbackError = nil
        resumeAt = 0
        #if !os(macOS)
        if controls == nil { controls = MusicRemoteControls(player: player, engine: self) }
        #endif
        if let next, next.track.id == radio.current.id, !next.source.isExpiring,
           next.item.status != .failed, player.items().contains(next.item) {
            self.next = nil
            current = next
            if player.currentItem !== next.item { player.advanceToNextItem() }
            isSetting = next.item.status != .readyToPlay
            notePlayback()
            if wantsPlayback && !interrupted && player.rate == 0 { player.play() }
            prepareNext()
        } else {
            load(radio.current)
        }
    }

    private func load(_ track: MusicItem, avoiding failed: Int? = nil) {
        clearQueue()
        isSetting = true
        playbackError = nil
        loading = Task { [weak self, resolve] in
            #if os(iOS)
            let task = UIApplication.shared.beginBackgroundTask(withName: "Start music track")
            defer { if task != .invalid { UIApplication.shared.endBackgroundTask(task) } }
            #endif
            do {
                let source = try await resolve(track.id, failed)
                guard !Task.isCancelled, let self, radio?.current.id == track.id else { return }
                let entry = makeEntry(track, source)
                current = entry
                player.insert(entry.item, after: nil)
                if resumeAt > 0 {
                    await entry.item.seek(to: CMTime(seconds: resumeAt, preferredTimescale: 600))
                    guard !Task.isCancelled, current === entry else { return }
                }
                if wantsPlayback && !interrupted { player.play() }
                prepareNext()
            } catch {
                guard !Task.isCancelled, let self else { return }
                isSetting = false
                playbackError = error.localizedDescription
            }
        }
    }

    func prepareNext(avoiding failed: Int? = nil) {
        guard let current, current.item.status == .readyToPlay,
              let track = radio?.upcoming.first, next == nil, preparing == nil else { return }
        preparing = Task { [weak self, weak current, resolve] in
            let source = try? await resolve(track.id, failed)
            guard !Task.isCancelled, let self, let current, self.current === current else { return }
            preparing = nil
            guard let source, radio?.upcoming.first?.id == track.id,
                  player.currentItem === current.item else { return }
            let entry = makeEntry(track, source)
            guard player.canInsert(entry.item, after: current.item) else { return }
            next = entry
            player.insert(entry.item, after: current.item)
        }
    }

    private func makeEntry(_ track: MusicItem, _ source: MusicAudioSource) -> Entry {
        let entry = Entry(track, source)
        entry.status = entry.item.observe(\.status, options: [.initial, .new]) { [weak self, weak entry] _, _ in
            Task { @MainActor [weak self, weak entry] in
                guard let self, let entry else { return }
                if entry.item.status == .failed {
                    self.failed(entry.item)
                } else if entry === self.current, entry.item.status == .readyToPlay {
                    self.isSetting = false
                    self.prepareNext()
                }
            }
        }
        #if !os(macOS)
        controls?.update(item: entry.item, track: track, artwork: nil)
        entry.artwork = Task { [weak self, weak entry] in
            let artwork = await PlayerMetadataBuilder.loadArtwork(from: track.playerArtwork)
            guard !Task.isCancelled, let entry, let artwork else { return }
            self?.controls?.update(item: entry.item, track: track, artwork: artwork)
        }
        #endif
        return entry
    }

    private func notePlayback() {
        guard let current, player.currentItem === current.item, player.timeControlStatus == .playing else { return }
        LibraryStore.shared.musicDidPlay(current.track)
    }

    private func queueChanged() {
        guard let next, player.currentItem === next.item, radio?.upcoming.first?.id == next.track.id else { return }
        radio?.advance(automatic: true)
    }

    private func ended(_ item: AVPlayerItem) {
        guard item === current?.item else { return }
        if let next, player.currentItem === next.item {
            queueChanged()
        } else if next == nil {
            isSetting = true
            radio?.advance(automatic: true)
        }
    }

    private func failed(_ item: AVPlayerItem) {
        if let queued = next, item === queued.item {
            next = nil
            player.remove(item)
            if queued.source.lease == nil { prepareNext(avoiding: queued.source.itag) }
            return
        }
        guard let current, item === current.item else { return }
        let time = item.currentTime().seconds
        if time.isFinite && time > 0 { resumeAt = time }
        if current.source.lease == nil {
            load(current.track, avoiding: current.source.itag)
        } else {
            clearQueue()
            isSetting = false
            playbackError = "Couldn’t play this track."
        }
    }

    // Give AVFoundation a chance to refill. Only an actual stall notification
    // can start recovery, never the app returning to the foreground.
    private func stalled(_ item: AVPlayerItem) {
        guard current?.item === item, wantsPlayback, !interrupted else { return }
        stallRecovery?.cancel()
        let start = position
        stallRecovery = Task { [weak self, weak item] in
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            guard let self, let item, current?.item === item, wantsPlayback, !interrupted,
                  player.timeControlStatus == .waitingToPlayAtSpecifiedRate,
                  abs(position - start) < 0.1 else { return }
            failed(item)
        }
    }

    func retryPlayback() {
        guard let track = radio?.current, !track.isPlaylist else { return }
        wantsPlayback = true
        load(track)
    }

    func seek(to seconds: Double) {
        guard seconds.isFinite, !isSetting else { return }
        player.seek(to: CMTime(seconds: max(0, seconds), preferredTimescale: 600))
    }

    func togglePlayPause() { setPlaying(playbackError != nil || !wantsPlayback) }

    func setPlaying(_ playing: Bool) {
        wantsPlayback = playing
        guard playing, !interrupted else {
            stallRecovery?.cancel()
            player.pause()
            return
        }
        if playbackError != nil { retryPlayback(); return }
        if let current, current.source.isExpiring {
            resumeAt = max(0, position)
            load(current.track)
        } else if current != nil {
            player.play()
        }
    }

    func didBecomeActive() {
        guard let current, current.source.lease != nil else { return }
        Task { [weak self, weak current] in
            guard let current else { return }
            let restored = await HLSManifestService.shared.restoreIfNeeded(at: current.source.url)
            guard let self, self.current === current, !restored else { return }
            resumeAt = max(0, position)
            load(current.track)
        }
    }

    private func observeEvents() {
        let center = NotificationCenter.default
        for name in [AVPlayerItem.didPlayToEndTimeNotification, AVPlayerItem.failedToPlayToEndTimeNotification,
                     AVPlayerItem.playbackStalledNotification] {
            notifications.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                guard let item = note.object as? AVPlayerItem else { return }
                MainActor.assumeIsolated {
                    if name == AVPlayerItem.didPlayToEndTimeNotification { self?.ended(item) }
                    else if name == AVPlayerItem.playbackStalledNotification { self?.stalled(item) }
                    else { self?.failed(item) }
                }
            })
        }
        #if !os(macOS)
        let session = AVAudioSession.sharedInstance()
        notifications.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: .main) { [weak self] note in
            guard let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt else { return }
            let options = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            MainActor.assumeIsolated {
                guard let self else { return }
                if type == AVAudioSession.InterruptionType.began.rawValue {
                    self.interrupted = true
                    self.player.pause()
                } else if type == AVAudioSession.InterruptionType.ended.rawValue {
                    self.interrupted = false
                    let resume = AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume)
                    if self.wantsPlayback && resume { try? session.setActive(true) }
                    self.setPlaying(self.wantsPlayback && resume)
                }
            }
        })
        notifications.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: session, queue: .main) { [weak self] note in
            guard let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue else { return }
            MainActor.assumeIsolated { self?.setPlaying(false) }
        })
        #endif
    }
}
