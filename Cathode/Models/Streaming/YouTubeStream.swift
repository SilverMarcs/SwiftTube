import Foundation

nonisolated struct YouTubeStream: Sendable {
    let url: URL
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
    let durationSeconds: Double?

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

    /// Check the index and access beyond the first MiB for each selected
    /// stream. Alternate audio only reaches here when its playlist is requested.
    func prepareForPlayback(using session: URLSession) async throws -> FMP4Info {
        let track = (includesVideo ? "video" : "audio") + " itag=\(itag)"
        return try await VideoPlaybackLog.$track.withValue(track) {
            try await prepareRanges(using: session)
        }
    }

    private func prepareRanges(using session: URLSession) async throws -> FMP4Info {
        let info = try await FMP4Parser.parse(
            url: url,
            requestHeaders: requestHeaders,
            metadataBytes: metadataByteCount,
            session: session
        )
        try await FMP4Parser.preflightMediaAccess(
            url: url,
            requestHeaders: requestHeaders,
            info: info,
            session: session
        )
        return info
    }
}
