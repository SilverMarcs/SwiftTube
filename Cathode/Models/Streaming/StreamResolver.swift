import Foundation
import OSLog

/// Coordinates extraction, pure source selection, adaptive preparation, and
/// manifest registration. Each dependency owns one concern and reports typed
/// failures instead of collapsing every outcome into `nil`.
actor StreamResolver {
    enum Freshness: Sendable {
        case standard
        case revalidate
    }

    static let shared = StreamResolver()
    private static let logger = Logger(subsystem: "com.SilverMarcs.SwiftTube", category: "StreamResolution")

    private let extractor: YouTubeStreamExtractor
    private let manifests: HLSManifestService

    init(
        extractor: YouTubeStreamExtractor = .shared,
        manifests: HLSManifestService = .shared
    ) {
        self.extractor = extractor
        self.manifests = manifests
    }

    /// `.revalidate` discards the cached watch page and uses a fresh
    /// connection pool, for a retry after a failed load.
    func resolvePlaybackSource(
        videoID: String,
        freshness: Freshness = .standard
    ) async throws -> PlaybackSource {
        do {
            try Task.checkCancellation()
            if freshness == .revalidate { await extractor.discardCachedBootstrap() }
            let freshSession = freshness == .revalidate ? YouTubeMediaTransport.makeExtractionSession() : nil
            defer { freshSession?.invalidateAndCancel() }
            let activeExtractor = freshSession.map { YouTubeStreamExtractor(session: $0) } ?? extractor
            do {
                let extraction = try await activeExtractor.extract(videoID: videoID)
                return try await prepareSource(from: extraction).with(details: extraction.details)
            } catch {
                if !Task.isCancelled { await extractor.discardCachedBootstrap() }
                throw error
            }
        } catch is CancellationError {
            throw StreamResolutionError.cancelled
        } catch let error as StreamResolutionError {
            throw error
        } catch let error as StreamExtractionError {
            if case .cancelled = error { throw StreamResolutionError.cancelled }
            throw StreamResolutionError.extraction(error)
        } catch {
            throw StreamResolutionError.extraction(.network(String(describing: error)))
        }
    }

    /// Prefers the adaptive selection and falls back to a progressive stream.
    private func prepareSource(from extraction: YouTubeStreamExtraction) async throws -> PlaybackSource {
        var preparationFailure: StreamResolutionError?
        if let selection = PlaybackSourceSelector.adaptiveSelection(from: extraction) {
            do {
                return try await prepareAdaptive(selection)
            } catch let error as StreamResolutionError {
                if case .cancelled = error { throw error }
                Self.logger.error("Adaptive preparation failed: \(String(describing: error), privacy: .public)")
                preparationFailure = error
            } catch is CancellationError {
                throw StreamResolutionError.cancelled
            } catch {
                Self.logger.error("Adaptive preparation failed: \(String(describing: error), privacy: .public)")
                preparationFailure = .adaptivePreparation(String(describing: error))
            }
        }
        if let progressive = PlaybackSourceSelector.progressive(from: extraction.streams) {
            VideoPlaybackLog.current?.record("Progressive itag=\(progressive.itag) height=\(progressive.height ?? 0)")
            return .progressive(
                url: progressive.url,
                expiresAt: Self.expiry(of: progressive.url)
            )
        }
        throw preparationFailure ?? .noPlayableSource
    }

    private func prepareAdaptive(
        _ selection: PlaybackSourceSelector.AdaptiveSelection
    ) async throws -> PlaybackSource {
        Self.logger.info("Preparing adaptive height=\(selection.video.height ?? 0, privacy: .public)")
        // One pool for this playback: the index, preflight and segment requests
        // reuse warm googlevideo connections. The proxy owns it once registered.
        VideoPlaybackLog.current?.record("Adaptive height=\(selection.video.height ?? 0) video=\(selection.video.bitrate)bps audio=\(selection.audio.bitrate)bps")
        let session = YouTubeMediaTransport.makePlaybackSession()
        do {
            async let videoInfo = selection.video.prepareForPlayback(using: session)
            async let audioInfo = selection.audio.prepareForPlayback(using: session)
            let playlists = try await HLSPlaylists(selection: selection, videoInfo: videoInfo, audioInfo: audioInfo)
            VideoPlaybackLog.current?.record("Ranges ready, registering HLS")
            let lease = try await manifests.register(playlists, session: session)
            return .adaptive(lease: lease, expiresAt: Self.expiry(of: selection.video.url, selection.audio.url))
        } catch {
            VideoPlaybackLog.current?.record("Adaptive preparation failed " + VideoPlaybackLog.code(error))
            session.invalidateAndCancel()
            throw error
        }
    }

    private static func expiry(of urls: URL...) -> Date {
        let queryTimestamps = urls
            .compactMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems }
            .compactMap { items in items.first(where: { $0.name == "expire" })?.value }
            .compactMap(TimeInterval.init)
        let pathTimestamps = urls.compactMap { url -> TimeInterval? in
            let parts = url.pathComponents
            guard let expireIndex = parts.firstIndex(of: "expire"),
                  parts.indices.contains(parts.index(after: expireIndex))
            else { return nil }
            return TimeInterval(parts[parts.index(after: expireIndex)])
        }
        guard let earliest = (queryTimestamps + pathTimestamps).min() else {
            return Date().addingTimeInterval(4 * 3600)
        }
        return Date(timeIntervalSince1970: earliest)
    }
}
