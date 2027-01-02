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

    enum Phase {
        case resolving
        case installing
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
    #if DEBUG
    let log: VideoPlaybackLog? = VideoPlaybackLog()
    #else
    let log: VideoPlaybackLog? = nil
    #endif
    let videoID: String
    private(set) var loadID = UUID()
    var phase: Phase
    var intent: Intent
    var source: PlaybackSource?
    var position = PlaybackPositionState()
    private var itemReachedReady = false
    private var installationCompleted = false

    init(videoID: String, autoPlay: Bool) {
        self.videoID = videoID
        phase = .resolving
        intent = autoPlay ? .playing : .paused
    }

    mutating func beginLoad() -> PlaybackLoadToken {
        loadID = UUID()
        phase = .resolving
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

    private mutating func publishReadyIfPossible() {
        guard itemReachedReady, installationCompleted else { return }
        phase = .ready
    }
}
