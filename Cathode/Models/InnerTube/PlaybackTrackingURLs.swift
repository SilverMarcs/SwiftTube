import Foundation

/// Only attach OAuth to known YouTube stats endpoints from a signed-in
/// player response for the requested video.
public nonisolated struct PlaybackTrackingURLs: Sendable {
    let sessionID: UUID
    public let playbackURL: URL
    public let watchtimeURL: URL

    init?(player: [String: Any], videoId: String, sessionID: UUID) {
        guard let details = player["videoDetails"] as? [String: Any],
              details["videoId"] as? String == videoId,
              let context = player["responseContext"] as? [String: Any],
              let services = context["serviceTrackingParams"] as? [[String: Any]],
              services.contains(where: { service in
                  let params = service["params"] as? [[String: Any]]
                  return params?.contains {
                      $0["key"] as? String == "logged_in" && $0["value"] as? String == "1"
                  } == true
              }),
              let tracking = player["playbackTracking"] as? [String: Any] else { return nil }

        func endpoint(_ key: String, path: String) -> URL? {
            guard let entry = tracking[key] as? [String: Any],
                  let raw = entry["baseUrl"] as? String,
                  let parts = URLComponents(string: raw), parts.scheme == "https",
                  parts.host == "s.youtube.com" || parts.host == "www.youtube.com",
                  parts.port == nil, parts.user == nil, parts.password == nil,
                  parts.percentEncodedPath == path else { return nil }
            return parts.url
        }
        guard let playback = endpoint("videostatsPlaybackUrl", path: "/api/stats/playback"),
              let watchtime = endpoint("videostatsWatchtimeUrl", path: "/api/stats/watchtime") else { return nil }
        self.sessionID = sessionID
        playbackURL = playback
        watchtimeURL = watchtime
    }
}
