import Foundation

nonisolated enum StreamResolutionError: Error, LocalizedError, Sendable {
    case cancelled
    case extraction(StreamExtractionError)
    case audioUnavailable
    case noPlayableSource
    case adaptivePreparation(String)
    case manifestServer(String)

    var errorDescription: String? {
        switch self {
        case .cancelled:
            "Playback loading was cancelled."
        case .extraction(let error):
            error.errorDescription
        case .audioUnavailable:
            "Couldn’t load audio for this track. Try again or skip to the next track."
        case .noPlayableSource:
            "YouTube didn't return a playable stream for this video."
        case .adaptivePreparation:
            "The high-quality stream could not be prepared."
        case .manifestServer:
            "The local playback service could not be started."
        }
    }
}
