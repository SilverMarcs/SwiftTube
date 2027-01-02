#if os(iOS)
import AVFoundation
import Observation
import SwiftMediaViewer

@MainActor
@Observable
final class ShortsFeed: SMVVideoFeed {
    private let loader: VideoLoader
    private var nextIndex = 1
    private var activeVideo: Video?
    private var activePlayback = ShortPlaybackModel()
    /// The player rendering the current Short, shared with its detail view.
    private(set) var currentPlayer: AVPlayer?
    private(set) var isPlaying = false
    private(set) var isReady = false
    @ObservationIgnored private var playbackObservation: NSKeyValueObservation?

    func togglePlayback() {
        guard isReady, let player = currentPlayer else { return }
        if player.timeControlStatus == .paused {
            player.play()
        } else {
            player.pause()
        }
    }

    @ObservationIgnored private let watchtime = WatchtimeReporter()
    @ObservationIgnored private weak var observedPlayer: AVPlayer?
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var statusObservation: NSKeyValueObservation?
    /// The Short after the current one, resolved ahead so a swipe starts
    /// playing without waiting on extraction.
    @ObservationIgnored private var prefetched: (id: String, playback: ShortPlaybackModel)?
    @ObservationIgnored private var prefetchTask: Task<Void, Never>?

    init(loader: VideoLoader) {
        self.loader = loader
    }

    static func item(for video: Video) -> SMVVideoItem {
        SMVVideoItem(id: video.id, thumbnailURL: video.thumbnailURL, title: video.channelTitle)
    }

    func nextVideos() async throws -> [SMVVideoItem] {
        while nextIndex >= loader.shortVideos.count, loader.hasMoreShorts {
            try Task.checkCancellation()
            try await loader.fetchMoreShorts()
        }
        try Task.checkCancellation()
        guard nextIndex < loader.shortVideos.count else { return [] }
        let batch = loader.shortVideos[nextIndex...].map(Self.item(for:))
        nextIndex = loader.shortVideos.count
        return batch
    }

    /// The Short on screen, filled in with its playback metadata once it resolves.
    var currentVideo: Video? {
        guard let activeVideo else { return nil }
        return activePlayback.source?.details.map(activeVideo.filling(from:)) ?? activeVideo
    }

    func playback(for id: String) -> ShortPlaybackModel? {
        activeVideo?.id == id ? activePlayback : nil
    }

    func activate(_ video: Video) async {
        if activeVideo?.id != video.id {
            if let prefetched, prefetched.id == video.id {
                activePlayback = prefetched.playback
                prefetchTask = nil
            } else {
                activePlayback = ShortPlaybackModel()
            }
            prefetched = nil
            activeVideo = video
        }
        if let expiry = activePlayback.source?.expiresAt, expiry <= .now {
            await activePlayback.retry(videoID: video.id)
        } else {
            await activePlayback.resolveIfNeeded(videoID: video.id)
        }
        guard activeVideo?.id == video.id else { return }
        prefetchShort(after: video.id)
    }

    private func prefetchShort(after id: String) {
        guard let index = loader.shortVideos.firstIndex(where: { $0.id == id }),
              loader.shortVideos.indices.contains(index + 1)
        else { return }
        let nextID = loader.shortVideos[index + 1].id
        guard prefetched?.id != nextID else { return }
        prefetchTask?.cancel()
        let playback = ShortPlaybackModel()
        prefetched = (nextID, playback)
        prefetchTask = Task { await playback.resolveIfNeeded(videoID: nextID) }
    }

    func playerChanged(id: String, player: AVPlayer?) {
        stopObservingPlayer()
        guard let player, let video = activeVideo, video.id == id,
              let playback = playback(for: id), let source = playback.source else { return }

        observedPlayer = player
        currentPlayer = player
        // The feed gestures and scrubber also control this player.
        playbackObservation = player.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] player, _ in
            Task { @MainActor [weak self, weak player] in
                guard let self, let player, self.currentPlayer === player else { return }
                self.isPlaying = player.timeControlStatus != .paused
            }
        }
        watchtime.begin(for: video)
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 1, preferredTimescale: 600), queue: .main
        ) { [weak self, weak player] time in
            MainActor.assumeIsolated {
                guard let self, let player, self.observedPlayer === player,
                      time.seconds.isFinite, time.seconds > 0,
                      player.timeControlStatus == .playing else { return }
                self.watchtime.report(videoId: id, position: time.seconds)
            }
        }

        statusObservation = player.currentItem?.observe(\.status, options: [.initial, .new]) {
            [weak self, weak player, weak playback] item, _ in
            Task { @MainActor in
                guard let self, let player, self.observedPlayer === player,
                      self.activeVideo?.id == id else { return }
                self.isReady = item.status == .readyToPlay
                guard item.status == .failed else { return }
                let message = item.error?.localizedDescription ?? "The video stopped playing unexpectedly."
                await playback?.playerFailed(message, source: source, videoID: id)
            }
        }
    }

    private func stopObservingPlayer() {
        playbackObservation = nil
        isPlaying = false
        isReady = false
        statusObservation?.invalidate()
        statusObservation = nil
        if let timeObserver {
            observedPlayer?.removeTimeObserver(timeObserver)
            self.timeObserver = nil
        }
        watchtime.finalize(playerPosition: observedPlayer?.currentTime().seconds)
        observedPlayer = nil
        currentPlayer = nil
    }
}
#endif
