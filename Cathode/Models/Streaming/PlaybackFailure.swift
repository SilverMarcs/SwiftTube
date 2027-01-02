import Foundation

enum PlaybackFailure: Error, LocalizedError, Sendable {
    case stream(StreamResolutionError)
    case player(String?)

    var errorDescription: String? {
        switch self {
        case .stream(let error):
            error.errorDescription
        case .player(let reason):
            reason ?? "The video stopped playing unexpectedly."
        }
    }
}

extension PlaybackFailure {
    // The associated strings can include request URLs or service-provided text.
    var diagnosticName: String {
        switch self {
        case .player: "player"
        case .stream(.adaptivePreparation): "adaptive preparation"
        case .stream(.manifestServer): "manifest server"
        case .stream(.noPlayableSource): "no playable source"
        case .stream(.audioUnavailable): "audio unavailable"
        case .stream(.cancelled), .stream(.extraction(.cancelled)): "cancelled"
        case .stream(.extraction(.invalidResponse)): "invalid player response"
        case .stream(.extraction(.network)): "network"
        case .stream(.extraction(.noStreams)): "no streams"
        case .stream(.extraction(.unavailable)): "unavailable"
        }
    }
}
