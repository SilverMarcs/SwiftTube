import Foundation

struct PlaybackLoadToken: Equatable {
    let sessionID: UUID
    let loadID: UUID
    let videoID: String
}

struct PlaybackSession {
    enum Intent {
        case playing
        case paused
    }

    enum LoadReason {
        case initial
        case strategyFallback
        case manualRetry
        case expirationRefresh
        case manifestRecovery
        case foregroundRecovery
    }

    enum Phase {
        case resolving(LoadReason)
        case installing(LoadReason)
        case ready
        case failed(PlaybackFailure)

        var isLoading: Bool {
            switch self {
            case .resolving, .installing: true
            case .ready, .failed: false
            }
        }
    }

    let id = UUID()
    let videoID: String
    private(set) var strategy: PlaybackStrategy = .authenticatedEmbedded
    private(set) var loadID = UUID()
    var phase: Phase
    var intent: Intent
    var source: PlaybackSource?
    var position = PlaybackPositionState()
    private var itemReachedReady = false
    private var installationCompleted = false

    init(videoID: String, autoPlay: Bool) {
        self.videoID = videoID
        phase = .resolving(.initial)
        intent = autoPlay ? .playing : .paused
    }

    mutating func beginLoad(reason: LoadReason) -> PlaybackLoadToken {
        loadID = UUID()
        phase = .resolving(reason)
        itemReachedReady = false
        installationCompleted = false
        return currentToken
    }

    mutating func markItemReady() {
        itemReachedReady = true
        publishReadyIfPossible()
    }

    mutating func markInstallationCompleted() {
        installationCompleted = true
        publishReadyIfPossible()
    }

    var currentToken: PlaybackLoadToken {
        PlaybackLoadToken(sessionID: id, loadID: loadID, videoID: videoID)
    }

    func matches(_ token: PlaybackLoadToken) -> Bool {
        currentToken == token
    }

    /// Extraction, installation, and playback failures share this same budget.
    mutating func advanceToNextStrategy() -> Bool {
        guard let next = strategy.next else { return false }
        strategy = next
        return true
    }

    /// The resolver may skip a strategy it knows will fail.
    mutating func adopt(_ strategy: PlaybackStrategy) {
        self.strategy = strategy
    }

    mutating func resetStrategy() {
        strategy = .authenticatedEmbedded
    }

    private mutating func publishReadyIfPossible() {
        guard itemReachedReady, installationCompleted else { return }
        phase = .ready
    }
}
