import Foundation
import OSLog

/// Fetches anonymous visionOS-client media URLs using an app-owned transport.
/// Those URLs carry no n/signature challenge, so no player JavaScript runs.
/// Extraction never edits or reads `HTTPCookieStorage.shared`.
actor YouTubeStreamExtractor {
    static let shared = YouTubeStreamExtractor()

    struct WatchBootstrap: Sendable {
        let visitorData: String
        let signatureTimestamp: Int
    }

    private struct PlayerRequest: Encodable {
        let context: Context
        let videoId: String
        let isAudioOnly: Bool?
        let contentCheckOk = true
        let racyCheckOk = true
        let playbackContext: PlaybackContext

        struct Context: Encodable {
            let client: ClientContext
        }

        struct ClientContext: Encodable {
            let hl = "en"
            let gl = "US"
            let clientName: String
            let clientVersion: String
            let deviceMake: String?
            let deviceModel: String?
            let osName: String?
            let osVersion: String?
            let userAgent: String
            let visitorData: String?
        }

        struct PlaybackContext: Encodable {
            let contentPlaybackContext: ContentPlaybackContext

            struct ContentPlaybackContext: Encodable {
                let html5Preference = "HTML5_PREF_WANTS"
                let signatureTimestamp: Int
            }
        }
    }

    private struct PlayerResponse: Decodable, Sendable {
        let playabilityStatus: PlayabilityStatus?
        let streamingData: StreamingData?
        let videoDetails: PlayerVideoDetails?
        let captions: YouTubeCaptions?

        struct PlayabilityStatus: Decodable, Sendable {
            let status: String?
            let reason: String?
        }

        struct StreamingData: Decodable, Sendable {
            let formats: [Format]?
            let adaptiveFormats: [Format]?
            let hlsManifestUrl: String?

            struct Format: Decodable, Sendable {
                let itag: Int
                let url: String?
                let mimeType: String
                let bitrate: Int?
                let width: Int?
                let height: Int?
                let audioTrack: AudioTrack?
                let isDrc: Bool?
                let drmFamilies: [String]?
                let indexRange: ByteRange?
                let approxDurationMs: String?

                // Only the inclusive end offset is needed: ftyp, moov and sidx
                // always start at byte 0.
                struct ByteRange: Decodable, Sendable {
                    let end: String?
                }

                struct AudioTrack: Decodable, Sendable {
                    let displayName: String
                    let id: String
                    let isAutoDubbed: Bool?
                }
            }
        }
    }

    private struct StreamIdentity: Hashable {
        let itag: Int
        let audioTrackID: String?
        let isDRC: Bool
    }

    private static let playbackItags: Set<Int> = [
        18, 22,
        134, 135, 136, 137,
        139, 140,
        298, 299,
    ]

    private static let bootstrapUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/15.5 Safari/605.1.15,gzip(gfe)"
    private static let logger = Logger(subsystem: "com.SilverMarcs.SwiftTube", category: "StreamExtraction")

    private let session: URLSession
    private var bootstrapTask: Task<WatchBootstrap, Error>?
    private var cachedBootstrap: (bootstrap: WatchBootstrap, fetchedAt: Date)?

    init(session: URLSession = YouTubeMediaTransport.session) {
        self.session = session
    }

    func extract(videoID: String, audioOnly: Bool = false) async throws -> YouTubeStreamExtraction {
        do {
            try Task.checkCancellation()
            VideoPlaybackLog.current?.record("Request watch bootstrap")
            let bootstrap = try await watchBootstrap(videoID: videoID)
            VideoPlaybackLog.current?.record("Bootstrap ready")
            let response = try await Self.fetch(videoID: videoID, audioOnly: audioOnly, bootstrap: bootstrap, session: session)
            try Task.checkCancellation()
            guard response.videoDetails?.videoId == nil || response.videoDetails?.videoId == videoID else {
                throw StreamExtractionError.invalidResponse
            }
            let streamingData = response.streamingData
            Self.logger.info("Player status=\(response.playabilityStatus?.status ?? "none", privacy: .public) formats=\((streamingData?.formats ?? []).count, privacy: .public) adaptive=\((streamingData?.adaptiveFormats ?? []).count, privacy: .public)")
            let formats = (streamingData?.formats ?? []) + (streamingData?.adaptiveFormats ?? [])
            VideoPlaybackLog.current?.record("Player formats=\(formats.count) playable=\(response.playabilityStatus?.status == "OK")")

            // YouTube reuses audio itags for every language, including
            // auto-dubs and DRC variants. Keying by itag alone silently kept
            // whichever language appeared first in the response.
            var streamsByIdentity: [StreamIdentity: YouTubeStream] = [:]
            for format in formats where Self.playbackItags.contains(format.itag) {
                guard let rawURL = format.url, let url = URL(string: rawURL),
                      let stream = Self.makeStream(from: format, url: url)
                else { continue }
                let identity = StreamIdentity(
                    itag: stream.itag,
                    audioTrackID: stream.audioTrack?.id,
                    isDRC: stream.isDRC
                )
                streamsByIdentity[identity] = streamsByIdentity[identity] ?? stream
            }
            if !streamsByIdentity.isEmpty {
                return YouTubeStreamExtraction(
                    streams: Array(streamsByIdentity.values),
                    captions: response.captions?.tracks ?? [],
                    details: response.videoDetails
                )
            }
            if let reason = response.playabilityStatus?.reason {
                throw StreamExtractionError.unavailable(reason)
            }
            throw StreamExtractionError.noStreams
        } catch is CancellationError {
            throw StreamExtractionError.cancelled
        } catch let error as URLError where error.code == .cancelled {
            throw StreamExtractionError.cancelled
        } catch let error as StreamExtractionError {
            throw error
        } catch {
            throw StreamExtractionError.network(String(describing: error))
        }
    }

    private static func fetch(
        videoID: String,
        audioOnly: Bool,
        bootstrap: WatchBootstrap,
        session: URLSession
    ) async throws -> PlayerResponse {
        let url = URL(string: "https://www.youtube.com/youtubei/v1/player?prettyPrint=false")!
        let context = PlayerRequest.ClientContext(
            clientName: InnerTubeClients.VisionOS.name,
            clientVersion: InnerTubeClients.VisionOS.version,
            deviceMake: InnerTubeClients.VisionOS.deviceMake,
            deviceModel: InnerTubeClients.VisionOS.deviceModel,
            osName: InnerTubeClients.VisionOS.osName,
            osVersion: InnerTubeClients.VisionOS.osVersion,
            userAgent: InnerTubeClients.VisionOS.userAgent,
            visitorData: bootstrap.visitorData
        )
        let payload = PlayerRequest(
            context: .init(client: context),
            videoId: videoID,
            isAudioOnly: audioOnly ? true : nil,
            playbackContext: .init(contentPlaybackContext: .init(
                signatureTimestamp: bootstrap.signatureTimestamp
            ))
        )
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(InnerTubeClients.VisionOS.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(InnerTubeClients.VisionOS.nameID, forHTTPHeaderField: "X-YouTube-Client-Name")
        request.setValue(InnerTubeClients.VisionOS.version, forHTTPHeaderField: "X-YouTube-Client-Version")
        request.setValue("https://www.youtube.com", forHTTPHeaderField: "Origin")
        request.setValue("https://www.youtube.com", forHTTPHeaderField: "X-Origin")
        request.setValue(bootstrap.visitorData, forHTTPHeaderField: "X-Goog-Visitor-Id")
        request.httpBody = try JSONEncoder().encode(payload)

        let (data, response) = try await VideoPlaybackLog.data("player", session: session, request: request)
        guard let httpResponse = response as? HTTPURLResponse,
              (200..<300).contains(httpResponse.statusCode)
        else {
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1
            let body = String(data: data.prefix(300), encoding: .utf8) ?? ""
            logger.error("Player HTTP \(statusCode, privacy: .public): \(body, privacy: .public)")
            throw StreamExtractionError.invalidResponse
        }
        return try JSONDecoder().decode(PlayerResponse.self, from: data)
    }

    /// The watch page is most of a resolve's latency, and its visitor data
    /// and STS are session-wide rather than per-video.
    func watchBootstrap(videoID: String) async throws -> WatchBootstrap {
        if let cachedBootstrap, Date().timeIntervalSince(cachedBootstrap.fetchedAt) < 30 * 60 {
            return cachedBootstrap.bootstrap
        }
        // Media extraction and TV history start together on a cold play.
        if let bootstrapTask { return try await bootstrapTask.value }
        let task = Task { try await Self.fetchWatchBootstrap(videoID: videoID, session: session) }
        bootstrapTask = task
        defer { if bootstrapTask == task { bootstrapTask = nil } }
        let bootstrap = try await task.value
        if bootstrapTask == task { cachedBootstrap = (bootstrap, Date()) }
        return bootstrap
    }

    func discardCachedBootstrap() {
        bootstrapTask = nil
        cachedBootstrap = nil
    }

    private static func fetchWatchBootstrap(
        videoID: String,
        session: URLSession
    ) async throws -> WatchBootstrap {
        var components = URLComponents(string: "https://www.youtube.com/watch")!
        components.queryItems = [
            URLQueryItem(name: "v", value: videoID),
            URLQueryItem(name: "hl", value: "en"),
        ]
        guard let url = components.url else {
            throw StreamExtractionError.invalidResponse
        }

        var request = URLRequest(url: url)
        request.httpShouldHandleCookies = false
        request.setValue(bootstrapUserAgent, forHTTPHeaderField: "User-Agent")
        let (data, response) = try await VideoPlaybackLog.data("watch", session: session, request: request)
        guard let httpResponse = response as? HTTPURLResponse,
              (200..<300).contains(httpResponse.statusCode),
              let html = String(data: data, encoding: .utf8),
              let rawVisitorData = firstCapture(
                in: html,
                pattern: #"\"VISITOR_DATA\":\"([^\"]+)\""#
              ),
              let timestampText = firstCapture(
                in: html,
                pattern: #"\"STS\":([0-9]+)"#
              ),
              let signatureTimestamp = Int(timestampText)
        else {
            throw StreamExtractionError.invalidResponse
        }

        let escapedVisitorData = rawVisitorData
            .replacing("\\u003d", with: "=")
            .replacing("\\u0026", with: "&")
        return WatchBootstrap(
            visitorData: escapedVisitorData.removingPercentEncoding ?? escapedVisitorData,
            signatureTimestamp: signatureTimestamp
        )
    }

    private static func firstCapture(in text: String, pattern: String) -> String? {
        guard let expression = try? NSRegularExpression(pattern: pattern),
              let match = expression.firstMatch(
                in: text,
                range: NSRange(text.startIndex..., in: text)
              ),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: text)
        else { return nil }
        return String(text[range])
    }

    private static func makeStream(
        from format: PlayerResponse.StreamingData.Format,
        url: URL
    ) -> YouTubeStream? {
        guard format.drmFamilies?.isEmpty != false else { return nil }

        let parts = format.mimeType.split(separator: ";", maxSplits: 1).map(String.init)
        guard let mediaType = parts.first else { return nil }
        let codecs: [String]
        if parts.count > 1,
           let quoteStart = parts[1].firstIndex(of: "\""),
           let quoteEnd = parts[1].lastIndex(of: "\""),
           quoteStart < quoteEnd {
            codecs = parts[1][parts[1].index(after: quoteStart)..<quoteEnd]
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
        } else {
            codecs = []
        }

        let isAudio = mediaType.hasPrefix("audio/")
        let includesAudio = isAudio || codecs.contains { $0.hasPrefix("mp4a.") }
        let includesVideo = !isAudio
        return YouTubeStream(
            url: url,
            itag: format.itag,
            codecs: codecs,
            bitrate: format.bitrate ?? 0,
            height: format.height,
            includesAudio: includesAudio,
            includesVideo: includesVideo,
            requestHeaders: ["User-Agent": InnerTubeClients.VisionOS.userAgent],
            audioTrack: format.audioTrack.map {
                YouTubeAudioTrackMetadata(
                    id: $0.id,
                    displayName: $0.displayName,
                    isAutoDubbed: $0.isAutoDubbed ?? false
                )
            },
            isDRC: format.isDrc ?? false,
            // Index ends past the 1 MiB prefix (or absurd values) use the prefix path.
            metadataByteCount: format.indexRange?.end.flatMap { Int($0) }
                .flatMap { (0..<1_048_576).contains($0) ? $0 + 1 : nil },
            durationSeconds: format.approxDurationMs.flatMap(Double.init).map { $0 / 1000 }
        )
    }

}
