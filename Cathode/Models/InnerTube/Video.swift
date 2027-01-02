import Foundation

// MARK: - Video

/// Mirrors the Android `Video` data model.
public struct Video: Identifiable, Hashable, Codable, Sendable {
    public let id: String                   // videoId
    public var title: String
    public var channelTitle: String
    public var channelId: String?
    /// Creator image supplied by the feed; does not require a channel lookup.
    public var channelAvatarURL: URL?
    public var description: String?
    public var duration: TimeInterval?      // seconds
    public var viewCount: Int?
    public var publishedAt: Date?
    public var isLive: Bool
    public var isShort: Bool
    /// True only when the API explicitly provided a portrait thumbnail.
    /// False for Shorts detected via other signals
    /// (ustreamerConfig, reelWatchEndpoint, etc.) whose portrait thumbnail slot
    /// on YouTube's CDN returns a blank black image rather than a real thumb.
    public var hasPortraitThumbnail: Bool
    public var shortsThumbnailURL: URL?
    public var watchProgress: Double?       // 0.0 – 1.0
    public var playlistId: String?
    public var badges: [String]
    public var musicVideoType: String?
    // MARK: DeArrow overrides (applied from VideoPreloadCache after cache consume)
    public var deArrowTitle: String?

    private enum CodingKeys: String, CodingKey {
        case id, title, channelTitle, channelId, channelAvatarURL, description, duration
        case viewCount, publishedAt, isLive, isShort, hasPortraitThumbnail, shortsThumbnailURL
        case watchProgress, playlistId, badges, musicVideoType
        case deArrowTitle
    }

    nonisolated public init(
        id: String,
        title: String,
        channelTitle: String,
        channelId: String? = nil,
        channelAvatarURL: URL? = nil,
        description: String? = nil,
        duration: TimeInterval? = nil,
        viewCount: Int? = nil,
        publishedAt: Date? = nil,
        isLive: Bool = false,
        isShort: Bool = false,
        hasPortraitThumbnail: Bool = false,
        watchProgress: Double? = nil,
        playlistId: String? = nil,
        badges: [String] = [],
        musicVideoType: String? = nil
    ) {
        self.id = id
        self.title = title
        self.channelTitle = channelTitle
        self.channelId = channelId
        self.channelAvatarURL = channelAvatarURL
        self.description = description
        self.duration = duration
        self.viewCount = viewCount
        self.publishedAt = publishedAt
        self.isLive = isLive
        self.isShort = isShort
        self.hasPortraitThumbnail = hasPortraitThumbnail
        self.watchProgress = watchProgress
        self.playlistId = playlistId
        self.badges = badges
        self.musicVideoType = musicVideoType
    }
}

// MARK: - Convenience helpers

public extension Video {
    /// Search Shorts may have a custom portrait frame. Regular videos use
    /// the clean 16:9 URL to avoid letterboxed 4:3 thumbnails.
    var thumbnailURL: URL? {
        if isShort, let shortsThumbnailURL { return shortsThumbnailURL }
        let resolution: YouTubeThumbnailResolution =
            (isShort && hasPortraitThumbnail) ? .shortsPortrait : .hd720
        return YouTubeVideoThumbnail(videoID: id, resolution: resolution).url
    }

    /// Canonical watch URL for sharing.
    var watchURL: URL? {
        URL(string: "https://www.youtube.com/watch?v=\(id)")
    }

    /// Medium-quality 16:9 thumbnail (320×180). Always available — last resort fallback.
    var mqThumbnailURL: URL? {
        URL(string: "https://i.ytimg.com/vi/\(id)/mqdefault.jpg")
    }

    /// Uploader-supplied custom thumbnail (≥1280×720, 16:9). May 404 if the uploader
    /// never set a custom thumbnail (older / auto-generated videos).
    var maxresThumbnailURL: URL? {
        URL(string: "https://i.ytimg.com/vi/\(id)/maxresdefault.jpg")
    }
}
