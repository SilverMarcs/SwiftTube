import Foundation
import OSLog

extension InnerTubeAPI {

    private static let watchtimeLogger = Logger(
        subsystem: "com.SilverMarcs.SwiftTube",
        category: "WatchtimeAPI"
    )

    // MARK: - CPN

    /// Generates a Client Playback Nonce — 16 chars, random base64url alphabet.
    public static func generateCPN() -> String {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        return String((0..<16).map { _ in alphabet[Int.random(in: 0..<alphabet.count)] })
    }

    // MARK: - Account-bound tracking URLs

    func fetchAuthenticatedTrackingURLs(
        videoId: String, cpn: String, sessionID: UUID
    ) async -> PlaybackTrackingURLs? {
        do {
            let bootstrap = try await YouTubeStreamExtractor.shared.watchBootstrap(videoID: videoId)
            guard let token = await trackingToken(for: sessionID) else { return nil }
            let tv = InnerTubeClients.TV.self
            let client = [
                "clientName": tv.name, "clientVersion": tv.version, "clientScreen": "WATCH",
                "userAgent": tv.playerUserAgent, "visitorData": bootstrap.visitorData,
                "hl": "en", "gl": "US",
            ]
            let body: [String: Any] = [
                "context": ["client": client],
                "videoId": videoId, "cpn": cpn,
                "contentCheckOk": true, "racyCheckOk": true,
                "playbackContext": ["contentPlaybackContext": [
                    "signatureTimestamp": bootstrap.signatureTimestamp,
                    "html5Preference": "HTML5_PREF_WANTS",
                ]],
            ]
            var request = URLRequest(url: baseURL.appendingPathComponent("player"))
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue(tv.playerUserAgent, forHTTPHeaderField: "User-Agent")
            request.setValue(tv.nameID, forHTTPHeaderField: "X-YouTube-Client-Name")
            request.setValue(tv.version, forHTTPHeaderField: "X-YouTube-Client-Version")
            request.setValue(bootstrap.visitorData, forHTTPHeaderField: "X-Goog-Visitor-Id")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            let player = try await sendJSON(request)
            return PlaybackTrackingURLs(player: player, videoId: videoId, sessionID: sessionID)
        } catch {
            Self.watchtimeLogger.error("TV tracking configuration unavailable")
            return nil
        }
    }

    @MainActor
    private func trackingToken(for sessionID: UUID) async -> String? {
        let auth = YTTVAuthManager.shared
        guard auth.isSignedIn, auth.sessionID == sessionID,
              let token = try? await auth.validAccessToken(),
              auth.sessionID == sessionID else { return nil }
        return token
    }

    // MARK: - Pings

    public func reportPlaybackStarted(
        videoId: String,
        cpn: String,
        trackingURLs: PlaybackTrackingURLs,
        runtime: TimeInterval
    ) async -> Bool {
        await pingTrackingURL(
            trackingURLs.playbackURL,
            sessionID: trackingURLs.sessionID,
            extraParams: [
                "ver": "2",
                "cpn": cpn,
                "docid": videoId,
                "cmt": "0",
                "fs": "0",
                "rt": trackingTime(runtime),
                "lact": "0",
                "volume": "100",
                "splay": "1",
            ]
        )
    }

    public func reportWatchtime(
        videoId: String,
        cpn: String,
        trackingURLs: PlaybackTrackingURLs,
        segmentStart: TimeInterval,
        segmentEnd: TimeInterval,
        runtime: TimeInterval
    ) async -> Bool {
        await pingTrackingURL(
            trackingURLs.watchtimeURL,
            sessionID: trackingURLs.sessionID,
            extraParams: [
                "ver": "2",
                "cpn": cpn,
                "docid": videoId,
                "cmt": trackingTime(segmentEnd),
                // TV player requests carry the same nonce. Commit each
                // segment so the latest position survives an abrupt exit.
                "final": "1",
                "st": trackingTime(segmentStart),
                "et": trackingTime(segmentEnd),
                "fs": "0",
                "rt": trackingTime(runtime),
                "lact": "0",
                "state": "playing",
                "volume": "100",
                "muted": "0",
            ]
        )
    }

    private func trackingTime(_ value: TimeInterval) -> String {
        value.formatted(
            .number
                .locale(Locale(identifier: "en_US_POSIX"))
                .grouping(.never)
                .precision(.fractionLength(3))
        )
    }

    // MARK: - Ping transport

    private func pingTrackingURL(
        _ baseURL: URL,
        sessionID: UUID,
        extraParams: [String: String]
    ) async -> Bool {
        var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
        var items = comps?.queryItems ?? []
        // YouTube may include default timing values in the base URL. The
        // current playback values must replace them rather than being skipped.
        let replacedNames = Set(extraParams.keys)
        items.removeAll { replacedNames.contains($0.name) }
        for (key, value) in extraParams {
            items.append(URLQueryItem(name: key, value: value))
        }
        comps?.queryItems = items
        guard let url = comps?.url else { return false }

        guard let token = await trackingToken(for: sessionID) else { return false }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(InnerTubeClients.TV.playerUserAgent, forHTTPHeaderField: "User-Agent")
        do {
            let (_, response) = try await session.data(for: request)
            return (200..<300).contains((response as? HTTPURLResponse)?.statusCode ?? 0)
        } catch {
            return false
        }
    }
}
