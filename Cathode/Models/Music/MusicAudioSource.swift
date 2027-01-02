import AVFoundation
import Foundation

/// A direct audio asset normally needs no local server. Retain a lease only
/// when a failed rendition needs the range-based audio playlist.
nonisolated struct MusicAudioSource: Sendable {
    let url: URL
    let itag: Int
    let duration: Double?
    var userAgent: String?
    var lease: HLSManifestLease?

    var isExpiring: Bool {
        guard let timestamp = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "expire" })?.value.flatMap(Double.init) else { return false }
        return timestamp < Date().timeIntervalSince1970 + 60
    }

    static func resolve(_ id: String, afterFailure failed: Int?) async throws -> Self {
        let extractor = YouTubeStreamExtractor.shared
        if failed != nil { await extractor.discardCachedBootstrap() }
        let extraction = try await extractor.extract(videoID: id, audioOnly: true)
        let candidates = PlaybackSourceSelector.musicAudio(from: extraction.streams, avoiding: failed)
        try Task.checkCancellation()
        guard let first = candidates.first else { throw StreamResolutionError.audioUnavailable }

        // A fragmented audio file can report twice its actual duration to AVPlayer.
        // Use the rendition's timeline for both the scrubber and queue boundary.
        if failed == nil, let seconds = first.durationSeconds ?? extraction.details?.lengthSeconds.flatMap(Double.init),
           seconds.isFinite, seconds > 0 {
            return Self(url: first.url, itag: first.itag, duration: seconds,
                        userAgent: first.requestHeaders["User-Agent"])
        }
        for audio in candidates {
            let session = YouTubeMediaTransport.makePlaybackSession()
            do {
                let index = try await FMP4Parser.parse(
                    url: audio.url, requestHeaders: audio.requestHeaders,
                    metadataBytes: audio.metadataByteCount, session: session
                )
                try Task.checkCancellation()
                let playlists = HLSPlaylists(audio: audio, info: index)
                let lease = try await HLSManifestService.shared.register(playlists, session: session)
                return Self(url: lease.url, itag: audio.itag, duration: index.totalDuration, lease: lease)
            } catch {
                session.invalidateAndCancel()
                try Task.checkCancellation()
            }
        }
        throw StreamResolutionError.audioUnavailable
    }

    @MainActor func makeItem() -> AVPlayerItem {
        let options = userAgent.map { [AVURLAssetHTTPUserAgentKey: $0] }
        let item = AVPlayerItem(asset: AVURLAsset(url: url, options: options))
        item.preferredForwardBufferDuration = 12
        if let duration {
            item.forwardPlaybackEndTime = CMTime(seconds: duration, preferredTimescale: 1000)
        }
        return item
    }
}
