import Foundation

nonisolated struct YouTubeStream: Sendable {
    enum ClientKind: Hashable, Sendable {
        case visionOS
        case authenticatedEmbedded
    }

    let url: URL
    let clientKind: ClientKind
    let itag: Int
    let codecs: [String]
    let bitrate: Int
    let height: Int?
    let includesAudio: Bool
    let includesVideo: Bool
    let requestHeaders: [String: String]
    let audioTrack: YouTubeAudioTrackMetadata?
    let isDRC: Bool
    /// Bytes from the start of the file through the end of its sidx box, when
    /// the player response reports indexRange.
    let metadataByteCount: Int?

    var videoCodec: String? {
        codecs.first { $0.hasPrefix("avc1.") || $0.hasPrefix("av01.") }
    }

    var audioCodec: String? {
        codecs.first { $0.hasPrefix("mp4a.") }
    }

    var isNativelyPlayable: Bool {
        let videoIsPlayable = !includesVideo || videoCodec != nil
        let audioIsPlayable = !includesAudio || audioCodec != nil
        return videoIsPlayable && audioIsPlayable
    }
}
