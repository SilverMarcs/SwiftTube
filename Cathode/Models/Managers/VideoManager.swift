//
//  VideoManager.swift
//  Cathode
//

import AVFoundation
import AVKit
import Foundation

@MainActor
@Observable
final class VideoManager {
    private(set) var currentVideo: Video?
    private(set) var player: AVPlayer?

    private(set) var radio: MusicRadio?
    var miniPlayerVideo: Video? { radio?.current.video ?? currentVideo }
    var isExpanded = false
    var showUpNext = false
    var showTipPrompt = false

    private var playbackSession: PlaybackSession?
    @ObservationIgnored private var logObservers: [NSObjectProtocol] = []
    @ObservationIgnored private weak var loggedItem: AVPlayerItem?
    @ObservationIgnored private var lastProgressLog: Double?

    #if DEBUG && !os(tvOS)
    func hasPlaybackLog(for id: String) -> Bool { playbackSession?.videoID == id }

    func playbackReport(for id: String) -> String? {
        guard let session = playbackSession, session.videoID == id, let log = session.log else { return nil }
        var lines = [log.report()]
        if let player, let item = loggedItem, item === player.currentItem {
            lines.append("Now " + VideoPlaybackLog.snapshot(player, item: item))
            lines.append(VideoPlaybackLog.metrics(item))
        }
        return lines.filter { !$0.isEmpty }.joined(separator: "\n")
    }
    #endif

    var isSetting: Bool {
        playbackSession?.phase.isLoading ?? false
    }

    var playbackError: String? {
        guard case .failed(let failure) = playbackSession?.phase else { return nil }
        return failure.errorDescription
    }

    private(set) var upNextVideos: [Video] = []
    private(set) var isLoadingUpNext = false

    let sponsor = SponsorTracker()

    @ObservationIgnored
    private let watchtime = WatchtimeReporter()

    @ObservationIgnored
    private var loadingTask: Task<Void, Never>?

    @ObservationIgnored
    private var loadingWatchdogTask: Task<Void, Never>?

    @ObservationIgnored
    private var resumeWatchdogTask: Task<Void, Never>?

    @ObservationIgnored
    private var loadWasInterruptedByBackground = false

    @ObservationIgnored
    private var isAppInBackground = false

    @ObservationIgnored
    private var manifestServerRecoveryToken: PlaybackLoadToken?

    @ObservationIgnored
    private var manifestBackedItemNeedsRecovery = false

    @ObservationIgnored
    private var watchtimeNeedsRestartAfterBackground = false

    @ObservationIgnored
    private var upNextTask: Task<Void, Never>?

    /// The current video was restored at launch and its stream isn't loaded yet.
    @ObservationIgnored
    private var currentVideoIsStaged = false

    @ObservationIgnored
    private var timeObserverToken: Any?

    @ObservationIgnored
    private var endObserver: NSObjectProtocol?

    @ObservationIgnored
    private var statusObservation: NSKeyValueObservation?

    @ObservationIgnored
    private var failObserver: NSObjectProtocol?

    @ObservationIgnored
    private var timeJumpObserver: NSObjectProtocol?

    @ObservationIgnored
    private var timeControlObservation: NSKeyValueObservation?

    #if !os(macOS)
    /// The long-lived `AVPlayerViewController` that Picture in Picture, Now
    /// Playing, and remote commands depend on. It outlives the player UI.
    @ObservationIgnored
    let playerHost = PlayerViewControllerHost()
    #endif

    var sponsorSegments: [SponsorSegment] { sponsor.segments }
    var currentSponsorSegment: SponsorSegment? { sponsor.currentSegment }

    init() {
        #if !os(macOS)
        playerHost.onPresentationRequest = { [weak self] expanded in
            self?.isExpanded = expanded
        }
        #endif
    }

    isolated deinit {
        loadingTask?.cancel()
        loadingWatchdogTask?.cancel()
        upNextTask?.cancel()
        resumeWatchdogTask?.cancel()
        if let timeObserverToken {
            player?.removeTimeObserver(timeObserverToken)
        }
        removeEndObserver()
        removeHealthObservers()
        timeControlObservation?.invalidate()
    }

    // MARK: - Player observation

    /// The single place a player is installed or removed, so observers and
    /// the shared player view controller always follow `player`.
    private func installPlayer(_ newPlayer: AVPlayer?) {
        if let timeObserverToken {
            player?.removeTimeObserver(timeObserverToken)
            self.timeObserverToken = nil
        }
        timeControlObservation?.invalidate()
        timeControlObservation = nil

        player = newPlayer
        #if !os(macOS)
        playerHost.setPlayer(newPlayer)
        #endif
        guard let newPlayer else { return }

        let interval = CMTime(seconds: 1, preferredTimescale: 600)
        timeObserverToken = newPlayer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handlePeriodicPlaybackUpdate()
            }
        }
        timeControlObservation = newPlayer.observe(\.timeControlStatus, options: [.old, .new]) { [weak self] player, change in
            let wasPaused = change.oldValue == .paused
            Task { @MainActor [weak self] in
                self?.handleTimeControlChange(player, wasPaused: wasPaused)
            }
        }
    }

    /// A Play from the lock screen or Control Center can arrive after the app
    /// was suspended, when the localhost manifest listener is gone. Recover
    /// right away rather than waiting for the scene to become active.
    private func handleTimeControlChange(_ player: AVPlayer, wasPaused: Bool) {
        if self.player === player, let item = loggedItem, item === player.currentItem {
            playbackSession?.log?.record(VideoPlaybackLog.snapshot(player, item: item))
        }
        guard isAppInBackground,
              wasPaused,
              self.player === player,
              player.timeControlStatus != .paused,
              var session = playbackSession
        else { return }
        session.intent = .playing
        playbackSession = session
        startPlaybackRecovery()
    }

    private func handlePeriodicPlaybackUpdate() {
        guard let player,
              let item = player.currentItem,
              item.status == .readyToPlay,
              var session = playbackSession,
              session.videoID == currentVideo?.id,
              case .ready = session.phase
        else { return }

        let seconds = player.currentTime().seconds
        guard seconds.isFinite else { return }
        if (!isAppInBackground && manifestServerRecoveryToken != session.currentToken)
            || player.timeControlStatus == .playing {
            session.position.recordStablePosition(seconds)
        }
        if session.log != nil, player.timeControlStatus == .playing,
           lastProgressLog.map({ abs(seconds - $0) >= 15 }) ?? true {
            session.log?.record("Progress " + VideoPlaybackLog.snapshot(player, item: item))
            lastProgressLog = seconds
        }
        sponsor.refresh(playerSeconds: seconds)

        if player.rate > 0 {
            // AVPlayer can be waiting with a non-zero requested rate. Preserve
            // that play intent so a failure during buffering resumes playing.
            session.intent = .playing
        }

        switch player.timeControlStatus {
        case .playing:
            session.intent = .playing
            if seconds > 0 {
                watchtime.report(videoId: session.videoID, position: seconds)
            }
        case .paused:
            // Suspension can pause AVPlayer without the user choosing Pause.
            if !isAppInBackground, manifestServerRecoveryToken != session.currentToken {
                session.intent = .paused
            }
        case .waitingToPlayAtSpecifiedRate:
            break
        @unknown default:
            break
        }

        playbackSession = session
    }

    private func observeItemEnd(_ item: AVPlayerItem, token: PlaybackLoadToken) {
        removeEndObserver()
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard self?.isCurrent(token) == true else { return }
                self?.handlePlaybackEnded()
            }
        }
    }

    private func removeEndObserver() {
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
    }

    private func observeItemHealth(
        _ item: AVPlayerItem,
        for video: Video,
        token: PlaybackLoadToken
    ) {
        removeHealthObservers()

        if playbackSession?.log != nil {
            loggedItem = item
            lastProgressLog = nil
            for name in [AVPlayerItem.playbackStalledNotification, AVPlayerItem.newErrorLogEntryNotification] {
                let observer = NotificationCenter.default.addObserver(forName: name, object: item, queue: nil) { [weak self, weak item] _ in
                    Task { @MainActor [weak self, weak item] in
                        guard let self, let item, let player = self.player, self.isCurrent(token),
                              player.currentItem === item, let log = self.playbackSession?.log else { return }
                        let event = name == AVPlayerItem.playbackStalledNotification ? "STALL" : "AV error event"
                        log.record(event + " " + VideoPlaybackLog.snapshot(player, item: item))
                        let metrics = VideoPlaybackLog.metrics(item)
                        if !metrics.isEmpty { log.record(metrics) }
                    }
                }
                logObservers.append(observer)
            }
        }

        statusObservation = item.observe(\.status, options: [.new, .initial]) { [weak self] item, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch item.status {
                case .readyToPlay:
                    self.handleItemReady(item, token: token)
                case .failed:
                    self.handleItemFailure(item, for: video, token: token)
                default:
                    break
                }
            }
        }

        failObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleItemFailure(item, for: video, token: token)
            }
        }

        timeJumpObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemTimeJumped,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.handleTimeJump(item, token: token)
            }
        }
    }

    private func removeHealthObservers() {
        for observer in logObservers { NotificationCenter.default.removeObserver(observer) }
        logObservers.removeAll()
        loggedItem = nil
        statusObservation?.invalidate()
        statusObservation = nil
        if let failObserver {
            NotificationCenter.default.removeObserver(failObserver)
            self.failObserver = nil
        }
        if let timeJumpObserver {
            NotificationCenter.default.removeObserver(timeJumpObserver)
            self.timeJumpObserver = nil
        }
    }

    private func handleItemReady(_ item: AVPlayerItem, token: PlaybackLoadToken) {
        guard player?.currentItem === item,
              var session = playbackSession,
              session.matches(token)
        else { return }

        session.log?.record("AVPlayer item ready")
        session.markItemReady()
        playbackSession = session
        stopInstallationWatchdogIfReady(session)

        if case .ready = session.phase {
            if session.intent == .playing {
                player?.play()
            } else {
                player?.pause()
            }
        }
    }

    private func handleTimeJump(_ item: AVPlayerItem, token: PlaybackLoadToken) async {
        // Failure handling also invalidates the load token. Waiting briefly
        // prevents AVPlayer's failed-segment rollback from masquerading as a
        // user seek while still recording genuine native-control seeks.
        try? await Task.sleep(for: .milliseconds(100))
        guard !isAppInBackground, manifestServerRecoveryToken != token,
              item.status == .readyToPlay,
              player?.currentItem === item,
              var session = playbackSession,
              case .ready = session.phase,
              session.matches(token)
        else { return }

        session.log?.record("Time jump to " + VideoPlaybackLog.seconds(item.currentTime().seconds))
        session.position.recordStablePosition(item.currentTime().seconds)
        playbackSession = session
    }

    private func handleItemFailure(
        _ item: AVPlayerItem,
        for video: Video,
        token: PlaybackLoadToken
    ) {
        guard player?.currentItem === item,
              let session = playbackSession,
              session.matches(token),
              session.videoID == video.id
        else { return }

        let source = session.source
        let failureDetails = VideoPlaybackLog.metrics(item)
        session.log?.record("Item failure " + failureDetails)
        print("Playback failed for \(video.id) using \(String(describing: source?.kind)): \(failureDetails)")

        // The proxy listener is expected to disappear while suspended. Keep
        // the current item and source intact until activation has a chance to
        // restore the same localhost port. A failed item will be replaced only
        // after that transparent restoration attempt finishes.
        if source?.dependsOnManifestServer == true,
           isAppInBackground || manifestServerRecoveryToken == session.currentToken {
            manifestBackedItemNeedsRecovery = true
            playbackSession = session
            return
        }

        playbackSession = session
        surfacePlaybackFailure(
            .player(item.error?.localizedDescription), for: video, sessionID: token.sessionID
        )
    }

    private func handlePlaybackEnded() {
        playbackSession?.log?.record("Playback ended")
        persistCurrentTime()
        #if !os(tvOS)
        guard !upNextVideos.isEmpty else { return }
        showUpNext = true
        #endif
    }

    // MARK: - Selection and recovery

    // The app shares presentation and a single playback owner. Music owns
    // its queue, lifetime and controls independently of the video session.
    func startRadio(_ seed: MusicItem) {
        showTipPrompt = false
        isExpanded = true
        guard radio?.matches(seed) != true else { return }
        radio?.stop()
        persistCurrentTime()
        loadingTask?.cancel()
        loadingWatchdogTask?.cancel()
        resumeWatchdogTask?.cancel()
        upNextTask?.cancel()
        watchtime.finalize(playerPosition: player?.currentTime().seconds)
        playbackSession = nil
        currentVideo = nil
        currentVideoIsStaged = false
        showUpNext = false
        isLoadingUpNext = false
        upNextVideos = []
        discardPlayer()
        radio = MusicRadio(seed: seed)
        radio?.play()
    }

    func stopRadioIfAccountChanged() {
        guard let radio, radio.sessionID != YTTVAuthManager.shared.sessionID else { return }
        radio.stop()
        self.radio = nil
        isExpanded = false
    }

    func setVideo(_ video: Video, autoPlay: Bool = true) {
        showTipPrompt = false
        isExpanded = autoPlay
        persistCurrentTime()
        guard video.id != currentVideo?.id || currentVideoIsStaged else { return }
        radio?.stop()
        radio = nil
        beginPlayback(of: video, autoPlay: autoPlay)
    }

    /// Shows the last watched video at launch without loading it. Resolving
    /// and prebuffering a paused video cost ~20 requests and several MB per
    /// launch; the first play or player presentation loads it instead.
    func stageVideo(_ video: Video) {
        guard currentVideo == nil, radio == nil else { return }
        currentVideo = video
        currentVideoIsStaged = true
    }

    /// Loads a staged video, for a player window opened without a Play action.
    func loadStagedVideo() {
        guard currentVideoIsStaged, let video = currentVideo else { return }
        beginPlayback(of: video, autoPlay: false)
    }

    private func beginPlayback(of video: Video, autoPlay: Bool) {
        currentVideoIsStaged = false
        loadWasInterruptedByBackground = false
        manifestBackedItemNeedsRecovery = false
        watchtimeNeedsRestartAfterBackground = false
        loadingTask?.cancel()
        player?.pause()
        watchtime.finalize(playerPosition: player?.currentTime().seconds)

        currentVideo = video
        playbackSession = PlaybackSession(videoID: video.id, autoPlay: autoPlay)
        sponsor.reset()
        fetchUpNext(for: video)
        watchtime.begin(for: video)

        startLoading(video, freshness: .standard)
    }

    func retryPlayback() {
        guard let video = currentVideo,
              var session = playbackSession
        else { return }

        session.log?.record("Manual retry")
        recordCurrentPositionIfHealthy(in: &session)
        loadWasInterruptedByBackground = false
        manifestBackedItemNeedsRecovery = false
        session.intent = .playing
        playbackSession = session

        player?.pause()
        watchtime.finalize(playerPosition: player?.currentTime().seconds)
        sponsor.reset()
        showUpNext = false
        watchtime.begin(for: video)

        startLoading(video, freshness: .revalidate)
    }

    func restorePlaybackAfterActivation() {
        if let radio { radio.engine.didBecomeActive(); return }
        #if !os(macOS)
        // Becoming active after a temporary interruption isn't a suspension.
        guard isAppInBackground else { return }
        #endif
        playbackSession?.log?.record("Foreground")
        isAppInBackground = false
        if watchtimeNeedsRestartAfterBackground,
           let video = currentVideo {
            watchtimeNeedsRestartAfterBackground = false
            watchtime.begin(for: video)
        }
        startPlaybackRecovery()
    }

    /// Checks the installed item after a suspension, either on activation or
    /// on a remote Play while still backgrounded.
    private func startPlaybackRecovery() {
        if let session = playbackSession,
           session.source?.dependsOnManifestServer == true {
            // Claim this session synchronously. AVFoundation can deliver a
            // failure before the asynchronous listener check starts.
            guard manifestServerRecoveryToken != session.currentToken else { return }
            manifestServerRecoveryToken = session.currentToken
        }
        let isBackgroundRecovery = isAppInBackground
        Task { @MainActor [weak self] in
            await self?.recoverPlaybackIfNeeded(inBackground: isBackgroundRecovery)
        }
    }

    private func recoverPlaybackIfNeeded(inBackground: Bool) async {
        guard let video = currentVideo,
              let session = playbackSession
        else { return }

        if session.phase.isLoading, loadWasInterruptedByBackground {
            clearManifestServerRecovery(for: session.currentToken)
            loadWasInterruptedByBackground = false
            startLoading(video, freshness: .revalidate)
            return
        }
        loadWasInterruptedByBackground = false

        guard let player,
              case .ready = session.phase,
              let source = session.source
        else {
            clearManifestServerRecovery(for: session.currentToken)
            return
        }

        let sourceIsExpiring = source.expiresAt.map {
            Date().addingTimeInterval(5 * 60) >= $0
        } ?? false
        let isPaused = player.timeControlStatus == .paused && player.rate == 0
        let manifestIsAvailable: Bool
        if source.dependsOnManifestServer {
            manifestServerRecoveryToken = session.currentToken
            manifestIsAvailable = await HLSManifestService.shared.restoreIfNeeded(at: source.url)
            clearManifestServerRecovery(for: session.currentToken)
        } else {
            manifestIsAvailable = true
        }

        // The app changed state during the check; that transition recovers.
        guard isAppInBackground == inBackground,
              currentVideo?.id == video.id,
              self.player === player,
              var currentSession = playbackSession,
              currentSession.matches(session.currentToken),
              case .ready = currentSession.phase
        else { return }

        let itemNeedsRecovery = manifestBackedItemNeedsRecovery
            || player.currentItem?.status == .failed
        manifestBackedItemNeedsRecovery = false

        session.log?.record("Recovery manifest=\(manifestIsAvailable) failed=\(itemNeedsRecovery) expiring=\(sourceIsExpiring)")
        // Same-port restoration keeps a healthy installed item alive. Only a
        // failed item or an unavailable original port needs the expensive
        // extraction and AVPlayerItem replacement path.
        if source.dependsOnManifestServer,
           manifestIsAvailable,
           !itemNeedsRecovery {
            if sourceIsExpiring && isPaused {
                recordCurrentPositionIfHealthy(in: &currentSession)
                playbackSession = currentSession
                player.pause()
                startLoading(video, freshness: .revalidate)
                return
            }
            if currentSession.intent == .playing {
                player.play()
                startResumeWatchdog(for: video, player: player, token: currentSession.currentToken)
            }
            return
        }

        guard !manifestIsAvailable || itemNeedsRecovery || (sourceIsExpiring && isPaused) else {
            return
        }

        recordCurrentPositionIfHealthy(in: &currentSession)
        playbackSession = currentSession
        player.pause()

        startLoading(video, freshness: .revalidate)
    }

    /// Only recover a resumed player that makes no progress. Ordinary buffering
    /// after playback has already resumed must not trigger a fresh extraction.
    private func startResumeWatchdog(for video: Video, player: AVPlayer, token: PlaybackLoadToken) {
        resumeWatchdogTask?.cancel()
        let position = player.currentTime().seconds
        let checks = player.timeControlStatus == .waitingToPlayAtSpecifiedRate ? 8 : 40
        resumeWatchdogTask = Task { @MainActor [weak self, weak player] in
            for _ in 0..<checks {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                guard let self, let player, self.player === player,
                      !Task.isCancelled, !self.isAppInBackground, self.isCurrent(token),
                      self.playbackSession?.intent == .playing,
                      player.timeControlStatus != .paused else { return }
                let currentTime = player.currentTime().seconds
                // A seek also invalidates this check's original playhead.
                guard position.isFinite, currentTime.isFinite,
                      abs(currentTime - position) <= 0.25 else { return }
                if let duration = player.currentItem?.duration.seconds,
                   duration.isFinite, currentTime >= duration - 0.5 { return }
            }
            guard let self else { return }
            self.playbackSession?.log?.record("Resume timeout")
            self.surfacePlaybackFailure(
                .player("The video did not resume playing."), for: video, sessionID: token.sessionID
            )
        }
    }

    private func clearManifestServerRecovery(for token: PlaybackLoadToken) {
        guard manifestServerRecoveryToken == token else { return }
        manifestServerRecoveryToken = nil
    }

    /// Suspended network and AVFoundation operations aren't safe to continue as
    /// if no time passed. Cancel only an in-flight load; a healthy ready item is
    /// left untouched and checked cheaply when the scene becomes active again.
    func prepareForBackground() {
        guard radio == nil else { return }
        playbackSession?.log?.record("Background")
        isAppInBackground = true
        resumeWatchdogTask?.cancel()
        resumeWatchdogTask = nil
        manifestServerRecoveryToken = nil
        persistCurrentTime()
        watchtimeNeedsRestartAfterBackground = currentVideo != nil && !currentVideoIsStaged
        guard playbackSession?.phase.isLoading == true else { return }
        loadWasInterruptedByBackground = true
        loadingTask?.cancel()
        loadingWatchdogTask?.cancel()
        loadingWatchdogTask = nil
    }

    private func startLoading(
        _ video: Video,
        freshness: StreamResolver.Freshness
    ) {
        resumeWatchdogTask?.cancel()
        resumeWatchdogTask = nil
        loadingTask?.cancel()
        loadingWatchdogTask?.cancel()
        loadingWatchdogTask = nil
        manifestServerRecoveryToken = nil
        manifestBackedItemNeedsRecovery = false
        guard var session = playbackSession,
              session.videoID == video.id
        else { return }

        let token = session.beginLoad()
        loggedItem = nil
        let log = session.log
        log?.record("Load \(freshness) intent=\(session.intent)")
        // Retain the player and its manifest lease until the replacement is
        // ready. Fullscreen AVKit presentations are attached to this player.
        playbackSession = session
        startResolutionWatchdog(for: video, token: token)

        loadingTask = Task { [weak self] in
            guard let self else { return }
            await VideoPlaybackLog.$current.withValue(log) {
                await self.loadVideoStream(for: video, token: token, freshness: freshness)
            }
            guard self.playbackSession?.matches(token) == true else { return }
            self.loadingTask = nil
        }
    }

    private func loadVideoStream(
        for video: Video,
        token: PlaybackLoadToken,
        freshness: StreamResolver.Freshness
    ) async {
        guard isCurrent(token), !Task.isCancelled else { return }
        let plannedResumeAt = resumePosition(for: video)

        #if !os(macOS)
        // Download Now Playing artwork while the stream resolves.
        let artworkURL = (currentVideo ?? video).thumbnailURL
        let artworkDownload = Task { await PlayerMetadataBuilder.loadArtwork(from: artworkURL) }
        defer { artworkDownload.cancel() }
        #endif

        let source: PlaybackSource
        do {
            source = try await StreamResolver.shared.resolvePlaybackSource(
                videoID: video.id,
                freshness: freshness
            )
        } catch let error as StreamResolutionError {
            guard !Task.isCancelled, isCurrent(token), !Self.isCancellation(error) else { return }
            surfacePlaybackFailure(.stream(error), for: video, sessionID: token.sessionID)
            return
        } catch {
            guard !Task.isCancelled, isCurrent(token) else { return }
            surfacePlaybackFailure(
                .stream(.extraction(.network(String(describing: error)))),
                for: video,
                sessionID: token.sessionID
            )
            return
        }

        guard !Task.isCancelled,
              var session = playbackSession,
              session.matches(token)
        else { return }

        let log = session.log
        log?.record("Source \(source.kind) ready")
        session.phase = .installing
        session.source = source
        playbackSession = session
        if let details = source.details, currentVideo?.id == video.id {
            currentVideo = currentVideo?.filling(from: details)
        }

        let playerItem = AVPlayerItem(url: source.url)
        playerItem.preferredForwardBufferDuration = 30
        if player?.status == .failed {
            discardPlayer()
        }
        observeItemEnd(playerItem, token: token)
        observeItemHealth(playerItem, for: video, token: token)

        guard !Task.isCancelled, isCurrent(token) else { return }
        if let existingPlayer = player {
            existingPlayer.pause()
            existingPlayer.replaceCurrentItem(with: playerItem)
        } else {
            let newPlayer = AVPlayer(playerItem: playerItem)
            newPlayer.pause()
            newPlayer.automaticallyWaitsToMinimizeStalling = true
            #if os(iOS)
            // The default policy pauses video when the app is backgrounded
            // unless Picture in Picture starts; keep the audio going instead.
            newPlayer.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
            #endif
            installPlayer(newPlayer)
        }
        startInstallationWatchdog(
            for: playerItem,
            video: video,
            token: token
        )

        #if !os(macOS)
        log?.record("Wait for metadata artwork")
        let artwork = await PlayerMetadataBuilder.artwork(from: artworkDownload, timeout: .seconds(2))
        guard !Task.isCancelled,
              isCurrent(token),
              player?.currentItem === playerItem
        else { return }
        log?.record("Artwork available=\(artwork != nil)")
        playerItem.externalMetadata = PlayerMetadataBuilder.externalMetadata(
            for: currentVideo ?? video,
            artwork: artwork
        )
        #endif

        if let resumeAt = plannedResumeAt {
            let time = CMTime(seconds: resumeAt, preferredTimescale: 600)
            guard !Task.isCancelled,
                  isCurrent(token),
                  player?.currentItem === playerItem
            else { return }
            log?.record("Resume seek to " + VideoPlaybackLog.seconds(resumeAt))
            await player?.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
            log?.record("Seek returned")
            guard !Task.isCancelled,
                  isCurrent(token),
                  player?.currentItem === playerItem
            else { return }
            playbackSession?.position.recordStablePosition(resumeAt)
        }

        guard let intent = playbackSession?.intent,
              isCurrent(token),
              player?.currentItem === playerItem
        else { return }
        log?.record("Apply intent \(intent)")
        if intent == .playing {
            player?.play()
        } else {
            player?.pause()
        }

        guard var installedSession = playbackSession,
              installedSession.matches(token)
        else { return }
        installedSession.markInstallationCompleted()
        playbackSession = installedSession
        stopInstallationWatchdogIfReady(installedSession)

        await applyNavigationMarkers(for: video, on: playerItem, token: token)
    }

    private func startResolutionWatchdog(for video: Video, token: PlaybackLoadToken) {
        loadingWatchdogTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(90)) } catch { return }
            guard let self, self.isCurrent(token),
                  case .resolving = self.playbackSession?.phase else { return }
            self.loadingTask?.cancel()
            self.playbackSession?.log?.record("Resolution timeout")
            self.surfacePlaybackFailure(.player("The video took too long to load. Please retry."),
                for: video, sessionID: token.sessionID)
        }
    }

    private func startInstallationWatchdog(
        for item: AVPlayerItem,
        video: Video,
        token: PlaybackLoadToken
    ) {
        loadingWatchdogTask?.cancel()
        loadingWatchdogTask = Task { @MainActor [weak self, weak item] in
            do {
                try await Task.sleep(for: .seconds(30))
            } catch {
                return
            }
            guard let self, let item else { return }
            self.handleInstallationTimeout(
                for: item,
                video: video,
                token: token
            )
        }
    }

    private func stopInstallationWatchdogIfReady(_ session: PlaybackSession) {
        guard case .ready = session.phase else { return }
        loadingWatchdogTask?.cancel()
        loadingWatchdogTask = nil
    }

    private func handleInstallationTimeout(
        for item: AVPlayerItem,
        video: Video,
        token: PlaybackLoadToken
    ) {
        guard player?.currentItem === item,
              let session = playbackSession,
              session.matches(token),
              case .installing = session.phase
        else { return }

        session.log?.record("Installation timeout")
        loadingTask?.cancel()
        surfacePlaybackFailure(
            .player("The video took too long to become ready."),
            for: video, sessionID: token.sessionID
        )
    }

    private func resumePosition(for video: Video) -> Double? {
        if let trackedPosition = playbackSession?.position.seconds,
           trackedPosition > 0.25 {
            // Session recovery should preserve even an early playhead. The
            // five-second threshold only applies to persisted history resume.
            return trackedPosition
        }
        let savedPosition = LibraryStore.shared.resumeSeconds(for: video) ?? 0
        return savedPosition > 5 ? savedPosition : nil
    }

    private func surfacePlaybackFailure(
        _ failure: PlaybackFailure,
        for video: Video,
        sessionID: UUID
    ) {
        guard currentVideo?.id == video.id,
              var session = playbackSession,
              session.id == sessionID
        else { return }

        loadingWatchdogTask?.cancel()
        loadingWatchdogTask = nil
        resumeWatchdogTask?.cancel()
        resumeWatchdogTask = nil
        manifestBackedItemNeedsRecovery = false
        if let player, let item = loggedItem, player.currentItem === item {
            session.log?.record("Before teardown " + VideoPlaybackLog.snapshot(player, item: item))
        }
        session.log?.record("Failure " + failure.diagnosticName)
        watchtime.finalize(playerPosition: session.position.seconds)
        discardPlayer()
        session.source = nil
        session.phase = .failed(failure)
        playbackSession = session
    }

    private func discardPlayer() {
        removeEndObserver()
        removeHealthObservers()
        player?.pause()
        player?.currentItem?.cancelPendingSeeks()
        player?.replaceCurrentItem(with: nil)
        installPlayer(nil)
    }

    private static func isCancellation(_ error: StreamResolutionError) -> Bool {
        if case .cancelled = error { return true }
        return false
    }

    private func isCurrent(_ token: PlaybackLoadToken) -> Bool {
        playbackSession?.matches(token) == true && currentVideo?.id == token.videoID
    }

    private func recordCurrentPositionIfHealthy(in session: inout PlaybackSession) {
        guard let item = player?.currentItem,
              item.status == .readyToPlay,
              let seconds = player?.currentTime().seconds
        else { return }
        session.position.recordStablePosition(seconds)
    }

    // MARK: - Playback controls

    /// Called when the full player UI is dismissed. Leaving it doesn't stop a
    /// video that is floating in Picture in Picture.
    func playerDidDisappear() {
        guard radio == nil else { return }
        #if !os(macOS)
        guard !playerHost.isPictureInPictureActive else { return }
        #endif
        #if os(tvOS)
        player?.pause()
        #elseif os(iOS)
        // A collapsed iOS player can keep playing in the mini player.
        guard player?.timeControlStatus == .paused else { return }
        #endif

        guard TipStore.canPrompt, !showUpNext,
              case .ready = playbackSession?.phase,
              let video = currentVideo, !video.isShort, !video.isLive,
              let player,
              let item = player.currentItem, item.status == .readyToPlay
        else { return }
        let duration = item.duration.seconds
        let position = player.currentTime().seconds
        guard duration.isFinite, duration > 60, position.isFinite, position >= 0.9 * duration else { return }

        let key = "tipCompletedVideoIDs"
        let defaults = UserDefaults.standard
        let completed = defaults.stringArray(forKey: key) ?? []
        guard !completed.contains(video.id) else { return }
        if completed.count < 2 {
            defaults.set(completed + [video.id], forKey: key)
        } else {
            defaults.removeObject(forKey: key)
            showTipPrompt = true
        }
    }

    func togglePlayPause() {
        if let radio { radio.engine.togglePlayPause(); return }
        if currentVideoIsStaged, let video = currentVideo {
            beginPlayback(of: video, autoPlay: true)
            return
        }
        guard let player,
              var session = playbackSession
        else { return }

        if player.timeControlStatus == .playing {
            session.intent = .paused
            player.pause()
        } else {
            session.intent = .playing
            player.play()
        }
        playbackSession = session
    }

    var isPlaying: Bool {
        player?.timeControlStatus == .playing
    }

    func skipCurrentSponsorSegment() {
        guard let player,
              let endSeconds = sponsor.consumeActiveSegmentEnd()
        else { return }
        player.seek(to: CMTime(seconds: endSeconds, preferredTimescale: 600))
    }

    // MARK: - Up next and metadata

    private func fetchUpNext(for video: Video) {
        upNextTask?.cancel()
        upNextVideos = []
        showUpNext = false
        isLoadingUpNext = true
        upNextTask = Task { [weak self] in
            guard let self else { return }
            let related = try? await InnerTubeAPI.shared.fetchRelatedVideos(videoId: video.id)
            guard !Task.isCancelled, self.currentVideo?.id == video.id else { return }
            self.upNextVideos = related ?? []
            self.isLoadingUpNext = false
        }
    }

    private func applyNavigationMarkers(
        for video: Video,
        on playerItem: AVPlayerItem,
        token: PlaybackLoadToken
    ) async {
        let segments = await SponsorBlockService.fetchSponsorSegments(for: video.id)

        guard !Task.isCancelled,
              isCurrent(token),
              player?.currentItem === playerItem
        else { return }

        sponsor.update(segments: segments)
        if let seconds = player?.currentTime().seconds, seconds.isFinite {
            sponsor.refresh(playerSeconds: seconds)
        }

        #if os(tvOS)
        let duration = video.duration ?? 0
        let groups = PlayerMetadataBuilder.navigationMarkerGroups(
            chapters: DescriptionChapterParser.parse(video.description ?? ""),
            sponsors: segments,
            totalDuration: duration > 0 ? duration : nil
        )
        guard !groups.isEmpty else { return }
        playerItem.navigationMarkerGroups = groups
        #endif
    }

    // MARK: - Persistence

    func persistCurrentTime() {
        guard !isSetting,
              let player,
              let item = player.currentItem,
              item.status == .readyToPlay
        else { return }

        let seconds = player.currentTime().seconds
        guard seconds.isFinite, seconds > 0 else { return }
        playbackSession?.position.recordStablePosition(seconds)
        watchtime.finalize(playerPosition: seconds)
    }
}
