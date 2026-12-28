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
    /// Saved so a relaunch doesn't spend its first play re-learning the rejection.
    private static let rejectedAtKey = "authenticatedMediaRejectedAt"
    private static let rejectionSkipInterval: TimeInterval = 6 * 60 * 60

    private var authenticatedMediaRejectedAt: Date? {
        get {
            let stamp = UserDefaults.standard.double(forKey: Self.rejectedAtKey)
            return stamp > 0 ? Date(timeIntervalSince1970: stamp) : nil
        }
        set { UserDefaults.standard.set(newValue?.timeIntervalSince1970, forKey: Self.rejectedAtKey) }
    }

    private struct FilteredNativeHLSMaster {
        let manifest: String
        let variantURL: URL
        let languageCode: String
        let height: Int
    }

    init(
        extractor: YouTubeStreamExtractor = .shared,
        manifests: HLSManifestService = .shared
    ) {
        self.extractor = extractor
        self.manifests = manifests
    }

    /// Resolves the ordered attempts for consumers that handle their own player.
    func resolvePlaybackSource(
        videoID: String,
        startingWith strategy: PlaybackStrategy = .authenticatedEmbedded
    ) async throws -> PlaybackSource {
        var attempt: PlaybackStrategy? = skippingRejected(strategy)
        var lastError: StreamResolutionError?
        while let strategy = attempt {
            do {
                return try await resolveAttempt(
                    videoID: videoID, strategy: strategy, freshness: .standard,
                    advancingWithoutCredentials: false
                )
            } catch let error as StreamResolutionError {
                if case .cancelled = error { throw error }
                lastError = error
            }
            attempt = strategy.next
        }
        throw lastError ?? .noPlayableSource
    }

    /// The full player advances its session after either a resolution error or
    /// a later AVPlayer failure, so it resolves exactly one strategy at a time.
    func resolvePlaybackAttempt(
        videoID: String,
        strategy: PlaybackStrategy,
        freshness: Freshness = .standard
    ) async throws -> PlaybackSource {
        try await resolveAttempt(
            videoID: videoID, strategy: strategy, freshness: freshness,
            advancingWithoutCredentials: true
        )
    }

    /// Without sign-in cookies the authenticated attempt cannot run. The single
    /// attempt path then runs the next strategy at the caller's freshness, so it
    /// keeps the cached watch page instead of failing into a revalidating retry.
    /// The ordered loop advances on its own and passes `false`.
    private func resolveAttempt(
        videoID: String,
        strategy: PlaybackStrategy,
        freshness: Freshness,
        advancingWithoutCredentials: Bool
    ) async throws -> PlaybackSource {
        var strategy = skippingRejected(strategy)
        do {
            try Task.checkCancellation()
            var context = await YouTubeStreamExtractor.playbackContext(for: strategy)
            if context == nil, advancingWithoutCredentials, let next = strategy.next {
                strategy = next
                context = await YouTubeStreamExtractor.playbackContext(for: next)
            }
            guard let context else {
                throw StreamResolutionError.noPlayableSource
            }
            if freshness == .revalidate { await extractor.discardCachedBootstrap() }
            let freshSession = freshness == .revalidate ? YouTubeMediaTransport.makeExtractionSession() : nil
            defer { freshSession?.invalidateAndCancel() }
            let activeExtractor = freshSession.map { YouTubeStreamExtractor(session: $0) } ?? extractor
            do {
                let extraction = try await activeExtractor.extract(videoID: videoID, context: context)
                let source = try await prepareSource(
                    from: extraction, allowingLowQualityFallback: strategy == .visionOS
                )
                return source.using(strategy, details: extraction.details)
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

    /// A rejected authenticated media probe fails every video the same way.
    private func skippingRejected(_ strategy: PlaybackStrategy) -> PlaybackStrategy {
        guard strategy == .authenticatedEmbedded,
              let rejectedAt = authenticatedMediaRejectedAt,
              Date().timeIntervalSince(rejectedAt) < Self.rejectionSkipInterval,
              let next = strategy.next
        else { return strategy }
        return next
    }

    private func prepareSource(
        from extraction: YouTubeStreamExtraction,
        allowingLowQualityFallback: Bool
    ) async throws -> PlaybackSource {
        let adaptivePairs = PlaybackSourceSelector.adaptivePairs(from: extraction.streams)
        var preparationFailure: StreamResolutionError?
        do {
            return try await prepareFirstAdaptive(in: adaptivePairs)
        } catch let error as StreamResolutionError {
            if case .cancelled = error { throw error }
            preparationFailure = error
        }
        // Prefer HD on the authenticated attempt; the final anonymous attempt
        // may use lower quality when no adaptive stream can be prepared.
        if extraction.nativeHLS != nil {
            do {
                let minimumNativeHLSHeight: Int? = allowingLowQualityFallback ? nil : 720
                return try await nativeHLSSource(
                    from: extraction,
                    minimumHeight: minimumNativeHLSHeight
                )
            } catch is CancellationError {
                throw StreamResolutionError.cancelled
            } catch {
                Self.logger.error("Native HLS preflight failed: \(String(describing: error), privacy: .public)")
                preparationFailure = .adaptivePreparation(String(describing: error))
            }
        }
        // Keep a lower-quality progressive stream as the final attempt's
        // fallback when adaptive preparation fails.
        if let progressive = PlaybackSourceSelector.progressive(from: extraction.streams),
           allowingLowQualityFallback || (progressive.height ?? 0) >= 720 {
            return .progressive(
                url: progressive.url,
                expiresAt: Self.expiry(of: progressive.url)
            )
        }
        throw preparationFailure ?? .noPlayableSource
    }

    private func prepareFirstAdaptive(
        in pairs: [PlaybackSourceSelector.AdaptivePair]
    ) async throws -> PlaybackSource {
        var lastError: StreamResolutionError?
        for pair in pairs {
            do {
                return try await prepareAdaptive(pair)
            } catch let error as StreamResolutionError {
                if case .cancelled = error { throw error }
                Self.logger.error("Adaptive preparation failed for \(String(describing: pair.video.clientKind), privacy: .public): \(String(describing: error), privacy: .public)")
                lastError = error
            } catch is CancellationError {
                throw StreamResolutionError.cancelled
            } catch {
                Self.logger.error("Adaptive preparation failed for \(String(describing: pair.video.clientKind), privacy: .public): \(String(describing: error), privacy: .public)")
                lastError = .adaptivePreparation(String(describing: error))
            }
        }
        throw lastError ?? .noPlayableSource
    }

    private func prepareAdaptive(
        _ pair: PlaybackSourceSelector.AdaptivePair
    ) async throws -> PlaybackSource {
        Self.logger.info("Preparing adaptive client=\(String(describing: pair.video.clientKind), privacy: .public) height=\(pair.video.height ?? 0, privacy: .public)")
        // One pool for this playback: the index, preflight and segment requests
        // reuse warm googlevideo connections. The proxy owns it once registered.
        let session = YouTubeMediaTransport.makePlaybackSession()
        do {
            return try await prepareAdaptive(pair, session: session)
        } catch {
            session.invalidateAndCancel()
            throw error
        }
    }

    private func prepareAdaptive(
        _ pair: PlaybackSourceSelector.AdaptivePair,
        session: URLSession
    ) async throws -> PlaybackSource {
        async let videoInfo = FMP4Parser.parse(
            url: pair.video.url,
            requestHeaders: pair.video.requestHeaders,
            metadataBytes: pair.video.metadataByteCount,
            session: session
        )
        async let audioInfo = FMP4Parser.parse(
            url: pair.audio.url,
            requestHeaders: pair.audio.requestHeaders,
            metadataBytes: pair.audio.metadataByteCount,
            session: session
        )
        let (parsedVideo, parsedAudio) = try await (videoInfo, audioInfo)
        async let videoAccess: Void = FMP4Parser.preflightMediaAccess(
            url: pair.video.url,
            requestHeaders: pair.video.requestHeaders,
            info: parsedVideo,
            session: session
        )
        async let audioAccess: Void = FMP4Parser.preflightMediaAccess(
            url: pair.audio.url,
            requestHeaders: pair.audio.requestHeaders,
            info: parsedAudio,
            session: session
        )
        _ = try await (videoAccess, audioAccess)
        let lease = try await manifests.register(
            videoURL: pair.video.url,
            videoInfo: parsedVideo,
            videoCodec: pair.video.videoCodec ?? "avc1.4d4028",
            videoBandwidth: max(pair.video.bitrate, 2_000_000),
            videoRequestHeaders: pair.video.requestHeaders,
            audioURL: pair.audio.url,
            audioInfo: parsedAudio,
            audioCodec: pair.audio.audioCodec ?? "mp4a.40.2",
            audioRequestHeaders: pair.audio.requestHeaders,
            session: session
        )
        return .adaptive(lease: lease, expiresAt: Self.expiry(of: pair.video.url, pair.audio.url))
    }

    private func nativeHLSSource(
        from extraction: YouTubeStreamExtraction,
        minimumHeight: Int? = nil
    ) async throws -> PlaybackSource {
        guard let nativeHLS = extraction.nativeHLS else {
            throw StreamResolutionError.noPlayableSource
        }
        var request = URLRequest(url: nativeHLS.url)
        request.httpShouldHandleCookies = false
        request.timeoutInterval = 10
        for (header, value) in nativeHLS.requestHeaders {
            request.setValue(value, forHTTPHeaderField: header)
        }
        let (data, response) = try await YouTubeMediaTransport.session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse,
              (200..<300).contains(httpResponse.statusCode),
              let manifest = String(data: data, encoding: .utf8),
              manifest.hasPrefix("#EXTM3U")
        else {
            throw StreamResolutionError.adaptivePreparation("Native HLS manifest was rejected.")
        }
        let preferredLanguageCode = PlaybackSourceSelector
            .preferredAudioTrack(from: extraction.streams)?
            .primaryLanguageCode
        if let filteredMaster = Self.filteredNativeHLSMaster(
            manifest,
            baseURL: nativeHLS.url,
            preferredLanguageCode: preferredLanguageCode
        ) {
            if let minimumHeight, filteredMaster.height < minimumHeight {
                throw StreamResolutionError.adaptivePreparation(
                    "The language-filtered HLS rendition is below \(minimumHeight)p."
                )
            }
            try await preflightNativeHLSVariant(filteredMaster.variantURL, of: nativeHLS)
            let lease = try await manifests.registerNativeMaster(
                filteredMaster.manifest,
                requestHeaders: nativeHLS.requestHeaders
            )
            Self.logger.info("Selected native HLS client=\(String(describing: nativeHLS.clientKind), privacy: .public) language=\(filteredMaster.languageCode, privacy: .public)")
            return .nativeHLS(lease: lease, expiresAt: Self.expiry(of: nativeHLS.url))
        }

        if let minimumHeight {
            guard let variant = UnlabelledHLSVariant.select(
                in: manifest, baseURL: nativeHLS.url, minimumHeight: minimumHeight
            ) else {
                throw StreamResolutionError.adaptivePreparation(
                    "The HLS master could not be constrained to an HD language rendition."
                )
            }
            try await preflightNativeHLSVariant(variant.url, of: nativeHLS)
            let lease = try await manifests.registerNativeMaster(
                variant.manifest, requestHeaders: nativeHLS.requestHeaders
            )
            return .nativeHLS(lease: lease, expiresAt: Self.expiry(of: nativeHLS.url))
        }

        guard let preferredVariantURL = Self.preferredNativeHLSVariantURL(
            in: manifest,
            baseURL: nativeHLS.url
        ) else {
            throw StreamResolutionError.adaptivePreparation(
                "The HLS master contains no preflightable rendition."
            )
        }
        try await preflightNativeHLSVariant(preferredVariantURL, of: nativeHLS)

        // Never hand AVPlayer a remote master directly. AVFoundation does not
        // reliably preserve the client headers when it follows that master's
        // cross-origin variant and segment URLs. Some videos accept the master
        // request and then reject every child request with 403, which surfaces
        // as a misleading permission error. Relaying the already-fetched master
        // keeps the same headers on the complete HLS resource graph.
        let lease = try await manifests.registerNativeMaster(
            manifest,
            requestHeaders: nativeHLS.requestHeaders
        )
        Self.logger.info("Selected proxied native HLS client=\(String(describing: nativeHLS.clientKind), privacy: .public)")
        return .nativeHLS(lease: lease, expiresAt: Self.expiry(of: nativeHLS.url))
    }

    private func preflightNativeHLSVariant(
        _ url: URL,
        of nativeHLS: YouTubeStreamExtraction.NativeHLS
    ) async throws {
        let requestHeaders = nativeHLS.requestHeaders
        var request = URLRequest(url: url)
        request.httpShouldHandleCookies = false
        request.timeoutInterval = 10
        for (header, value) in requestHeaders {
            request.setValue(value, forHTTPHeaderField: header)
        }
        let (data, response) = try await YouTubeMediaTransport.session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse,
              (200..<300).contains(httpResponse.statusCode),
              let playlist = String(data: data, encoding: .utf8),
              playlist.hasPrefix("#EXTM3U")
        else {
            throw StreamResolutionError.adaptivePreparation(
                "The selected HLS rendition was rejected."
            )
        }
        // Since 2026-12 googlevideo serves authenticated web-embedded HLS
        // playlists but 403s every segment. AVPlayer then sits in .unknown for
        // ~35 s before failing, so probe a segment here to fall back at once.
        guard let segmentURL = Self.firstMediaURL(in: playlist, baseURL: url) else { return }
        var segmentRequest = URLRequest(url: segmentURL)
        segmentRequest.httpShouldHandleCookies = false
        segmentRequest.timeoutInterval = 10
        segmentRequest.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        segmentRequest.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        for (header, value) in requestHeaders {
            segmentRequest.setValue(value, forHTTPHeaderField: header)
        }
        let (_, segmentResponse) = try await YouTubeMediaTransport.session.data(for: segmentRequest)
        guard let segmentHTTPResponse = segmentResponse as? HTTPURLResponse,
              (200..<300).contains(segmentHTTPResponse.statusCode)
        else {
            let statusCode = (segmentResponse as? HTTPURLResponse)?.statusCode ?? -1
            if statusCode == 403, nativeHLS.clientKind == .authenticatedEmbedded {
                print("Authenticated HLS media rejected; skipping authenticated playback for 6 hours")
                authenticatedMediaRejectedAt = Date()
            }
            throw StreamResolutionError.adaptivePreparation(
                "The selected HLS rendition's media was rejected (HTTP \(statusCode))."
            )
        }
    }

    private static func firstMediaURL(in playlist: String, baseURL: URL) -> URL? {
        for rawLine in playlist.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#EXT-X-MAP:"), let uri = attribute(named: "URI", in: line) {
                return URL(string: uri, relativeTo: baseURL)?.absoluteURL
            }
            if !line.isEmpty, !line.hasPrefix("#") {
                return URL(string: line, relativeTo: baseURL)?.absoluteURL
            }
        }
        return nil
    }

    private static func preferredNativeHLSVariantURL(
        in manifest: String,
        baseURL: URL
    ) -> URL? {
        struct Candidate {
            let url: URL
            let height: Int
            let bandwidth: Int
        }

        let lines = manifest.split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
        var candidates: [Candidate] = []
        var index = 0
        while index < lines.count {
            let streamInfo = lines[index]
            guard streamInfo.hasPrefix("#EXT-X-STREAM-INF:") else {
                index += 1
                continue
            }

            var urlIndex = index + 1
            while urlIndex < lines.count,
                  lines[urlIndex].isEmpty || lines[urlIndex].hasPrefix("#") {
                urlIndex += 1
            }
            guard urlIndex < lines.count,
                  let url = URL(
                      string: lines[urlIndex],
                      relativeTo: baseURL
                  )?.absoluteURL
            else {
                index += 1
                continue
            }
            let height = attribute(named: "RESOLUTION", in: streamInfo)
                .flatMap { resolution in
                    resolution.split(separator: "x", maxSplits: 1).last.flatMap {
                        Int($0)
                    }
                } ?? 0
            let bandwidth = attribute(named: "BANDWIDTH", in: streamInfo)
                .flatMap(Int.init) ?? 0
            candidates.append(Candidate(
                url: url,
                height: height,
                bandwidth: bandwidth
            ))
            index = urlIndex + 1
        }

        return candidates.max {
            ($0.height, $0.bandwidth) < ($1.height, $1.bandwidth)
        }?.url
    }

    private static func filteredNativeHLSMaster(
        _ manifest: String,
        baseURL: URL,
        preferredLanguageCode: String?
    ) -> FilteredNativeHLSMaster? {
        struct Variant {
            let streamInfo: String
            let url: URL
            let languageCode: String
            let bandwidth: Int
            let height: Int
            let consumedIndices: Set<Int>
        }

        let lines = manifest.split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
        var variants: [Variant] = []
        var index = 0
        while index < lines.count {
            let line = lines[index]
            guard line.hasPrefix("#EXT-X-STREAM-INF:"),
                  let audioContentID = attribute(
                    named: "YT-EXT-AUDIO-CONTENT-ID",
                    in: line
                  )
            else {
                index += 1
                continue
            }

            var urlIndex = index + 1
            while urlIndex < lines.count,
                  lines[urlIndex].isEmpty || lines[urlIndex].hasPrefix("#") {
                urlIndex += 1
            }
            guard urlIndex < lines.count,
                  let url = URL(string: lines[urlIndex], relativeTo: baseURL)?.absoluteURL
            else {
                index += 1
                continue
            }
            guard let contentLanguage = audioContentID
                .split(separator: ".", maxSplits: 1)
                .first,
                let primaryLanguage = contentLanguage
                    .split(separator: "-", maxSplits: 1)
                    .first
            else {
                index += 1
                continue
            }
            let languageCode = primaryLanguage.lowercased()
            let bandwidth = attribute(named: "BANDWIDTH", in: line)
                .flatMap(Int.init) ?? 0
            let height = attribute(named: "RESOLUTION", in: line)
                .flatMap { resolution in
                    resolution.split(separator: "x", maxSplits: 1).last.flatMap {
                        Int($0)
                    }
                } ?? 0
            variants.append(Variant(
                streamInfo: line,
                url: url,
                languageCode: languageCode,
                bandwidth: bandwidth,
                height: height,
                consumedIndices: [index, urlIndex]
            ))
            index = urlIndex + 1
        }

        let availableLanguages = Set(variants.map(\.languageCode))
        let normalizedPreference = preferredLanguageCode?.lowercased()
        let selectedLanguage: String?
        if let normalizedPreference,
           availableLanguages.contains(normalizedPreference) {
            selectedLanguage = normalizedPreference
        } else if availableLanguages.contains("en") {
            selectedLanguage = "en"
        } else {
            selectedLanguage = nil
        }
        guard let selectedLanguage else { return nil }
        let languageVariants = variants.filter {
            $0.languageCode == selectedLanguage
        }
        guard let selectedVariant = languageVariants.max(by: {
            ($0.height, $0.bandwidth) < ($1.height, $1.bandwidth)
        }) else { return nil }

        let consumedIndices = variants.reduce(into: Set<Int>()) {
            $0.formUnion($1.consumedIndices)
        }
        let globalLines = lines.enumerated().compactMap { lineIndex, line -> String? in
            guard !consumedIndices.contains(lineIndex),
                  line.hasPrefix("#"),
                  !line.hasPrefix("#EXT-X-MEDIA:"),
                  !line.hasPrefix("#EXT-X-STREAM-INF:"),
                  !line.hasPrefix("#EXT-X-I-FRAME-STREAM-INF:")
            else { return nil }
            return line
        }
        let variantLines = [selectedVariant.streamInfo, selectedVariant.url.absoluteString]
        return FilteredNativeHLSMaster(
            manifest: (globalLines + variantLines).joined(separator: "\n") + "\n",
            variantURL: selectedVariant.url,
            languageCode: selectedLanguage,
            height: selectedVariant.height
        )
    }

    private static func attribute(named name: String, in line: String) -> String? {
        let quotedMarker = "\(name)=\""
        if let markerRange = line.range(of: quotedMarker) {
            let valueStart = markerRange.upperBound
            guard let valueEnd = line[valueStart...].firstIndex(of: "\"") else {
                return nil
            }
            return String(line[valueStart..<valueEnd])
        }

        let marker = "\(name)="
        guard let markerRange = line.range(of: marker) else { return nil }
        let suffix = line[markerRange.upperBound...]
        return String(suffix.prefix { $0 != "," })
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
