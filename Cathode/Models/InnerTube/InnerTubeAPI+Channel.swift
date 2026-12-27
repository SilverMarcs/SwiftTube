import Foundation

// MARK: - Channel endpoints

extension InnerTubeAPI {

    public func fetchChannel(channelId: String) async throws -> (channel: Channel, videos: VideoGroup) {
        // @handle strings are not valid browseIds — resolve to the real UC… channel ID first.
        let resolvedId = try await channelId.hasPrefix("@") ? resolveChannelHandle(channelId) : channelId
        var body = makeBody(client: webClientContext)
        body["browseId"] = resolvedId
        // Videos tab: ~130 KB / 1.5 MB JSON vs ~0.6 MB / 7.5 MB for the Home
        // tab, with the same header and a continuation that pages cleanly.
        body["params"] = "EgZ2aWRlb3PyBgQKAjoA"
        let data = try await post(endpoint: "browse", body: body)
        let (channel, videos) = try parseChannel(from: data, channelId: resolvedId)
        if !videos.videos.isEmpty { return (channel, videos) }
        // Channels without a Videos tab (e.g. Shorts- or live-only): fall back to Home.
        body["params"] = nil
        let fallback = try await post(endpoint: "browse", body: body)
        return try parseChannel(from: fallback, channelId: resolvedId)
    }

    /// Lightweight channel header fetch (avatar + subscriber count + description),
    /// without loading the video grid. Requests the channel's search tab with no
    /// query (params `EgZzZWFyY2jyBgQKAloA`): it carries the same header as the
    /// full channel page at ~12 KB on the wire instead of ~0.5 MB. (The About
    /// tab params `EgVhYm91dA==` are ignored and return the full Home page.)
    /// Falls back to the plain channel page if the header comes back empty.
    public func fetchChannelInfo(channelId: String) async throws -> Channel {
        let resolvedId = try await channelId.hasPrefix("@") ? resolveChannelHandle(channelId) : channelId
        var body = makeBody(client: webClientContext)
        body["browseId"] = resolvedId
        body["params"] = "EgZzZWFyY2jyBgQKAloA"  // Search tab, no query: header only
        let data = try await post(endpoint: "browse", body: body)
        let (channel, _) = try parseChannel(from: data, channelId: resolvedId)
        if !channel.title.isEmpty || channel.thumbnailURL != nil {
            return channel
        }
        body["params"] = nil
        let fallback = try await post(endpoint: "browse", body: body)
        return try parseChannel(from: fallback, channelId: resolvedId).0
    }

    public func fetchChannelVideos(channelId: String, continuationToken: String? = nil) async throws -> VideoGroup {
        var body = makeBody(client: webClientContext, continuationToken: continuationToken)
        if continuationToken == nil {
            body["browseId"] = channelId
            body["params"] = "EgZ2aWRlb3PyBgQKAjoA"  // "Videos" tab parameter
        }
        let data = try await post(endpoint: "browse", body: body)
        return try parseVideoGroup(from: data, title: nil)
    }

    public func searchChannels(query: String) async throws -> [Channel] {
        var body = makeBody(client: webClientContext)
        body["query"] = query
        body["params"] = "EgIQAg=="  // search filter: type = channel
        let data = try await post(endpoint: "search", body: body)
        return parseChannelRenderers(from: data)
    }

    // MARK: - Private channel helpers

    /// Resolves a YouTube `@handle` to the canonical `UC…` channel ID using the
    /// InnerTube `navigation/resolve_url` endpoint.
    private func resolveChannelHandle(_ handle: String) async throws -> String {
        let handleURL = "https://www.youtube.com/\(handle)"
        var body = makeBody(client: webClientContext)
        body["url"] = handleURL
        let data = try await post(endpoint: "navigation/resolve_url", body: body)
        // Response shape: { "endpoint": { "browseEndpoint": { "browseId": "UCxxx" } } }
        let endpoint = data["endpoint"] as? [String: Any]
        if let browseId = (endpoint?["browseEndpoint"] as? [String: Any])?["browseId"] as? String {
            return browseId
        }
        throw ITAPIError.decodingError("Could not resolve handle \(handle) to a channel ID")
    }

    private func parseChannel(from json: [String: Any], channelId: String) throws -> (Channel, VideoGroup) {
        let headerDict = json["header"] as? [String: Any]
        let header = headerDict?["c4TabbedHeaderRenderer"] as? [String: Any]
            ?? headerDict?["pageHeaderRenderer"] as? [String: Any]
        let title = header.flatMap { $0["title"] as? String }
            ?? (header?["pageTitle"] as? String)
            ?? {
                // pageHeaderRenderer uses content.pageHeaderViewModel.title.content
                if let content = (header?["content"] as? [String: Any])?["pageHeaderViewModel"] as? [String: Any] {
                    return (content["title"] as? [String: Any]).flatMap { extractText($0) }
                        ?? content["title"] as? String
                }
                return nil
            }()
            ?? ""
        let description = header
            .flatMap { $0["description"] as? [String: Any] }
            .flatMap { extractText($0) }
        // avatar: c4TabbedHeaderRenderer uses avatar.thumbnails, pageHeaderRenderer uses banner or content avatar
        let thumbURL: URL? = {
            // c4TabbedHeaderRenderer path
            if let urlStr = ((header?["avatar"] as? [String: Any])?["thumbnails"] as? [[String: Any]])?
                .last.flatMap({ $0["url"] as? String }) {
                return normalizeThumbURL(urlStr)
            }
            // pageHeaderViewModel path: content.pageHeaderViewModel.image.decoratedAvatarViewModel.avatar.avatarViewModel.image.sources
            if let hvm = (header?["content"] as? [String: Any])?["pageHeaderViewModel"] as? [String: Any],
               let sources = ((((hvm["image"] as? [String: Any])?["decoratedAvatarViewModel"] as? [String: Any])?["avatar"] as? [String: Any])?["avatarViewModel"] as? [String: Any])?["image"] as? [String: Any],
               let urlStr = (sources["sources"] as? [[String: Any]])?.last?["url"] as? String {
                return normalizeThumbURL(urlStr)
            }
            // metadata fallback: json.metadata.channelMetadataRenderer.avatar.thumbnails
            if let urlStr = (((json["metadata"] as? [String: Any])?["channelMetadataRenderer"] as? [String: Any])?["avatar"] as? [String: Any]).flatMap({ ($0["thumbnails"] as? [[String: Any]])?.last?["url"] as? String }) {
                return normalizeThumbURL(urlStr)
            }
            return nil
        }()
        let subscribers = header.flatMap { $0["subscriberCountText"] as? [String: Any] }.flatMap { extractText($0) }

        let channel = Channel(
            id: channelId,
            title: title,
            description: description,
            thumbnailURL: thumbURL,
            subscriberCount: subscribers
        )
        let videoGroup = try parseVideoGroup(from: json, title: title)
        return (channel, videoGroup)
    }

    // MARK: – Channel renderer parser (TV/WEB client subscriptions "Channels" tab)
    //
    // Handles channelRenderer, gridChannelRenderer, compactChannelRenderer, and
    // TVHTML5 tileRenderer with TILE_CONTENT_TYPE_CHANNEL.
    private func parseChannelRenderers(from json: [String: Any]) -> [Channel] {
        var channels: [Channel] = []
        var seen = Set<String>()

        func extractChannel(from renderer: [String: Any]) -> Channel? {
            // channelId: direct "channelId" key, or from navigationEndpoint.browseEndpoint.browseId
            let channelId: String? = renderer["channelId"] as? String
                ?? (renderer["navigationEndpoint"] as? [String: Any])
                    .flatMap { ($0["browseEndpoint"] as? [String: Any])?["browseId"] as? String }
            guard let channelId, !channelId.isEmpty else { return nil }

            let title = (renderer["title"] as? [String: Any]).flatMap { extractText($0) }
                ?? renderer["title"] as? String
                ?? ""

            // Avatars: channelRenderer uses "thumbnail"; gridChannelRenderer may use
            // "thumbnail" or "channelThumbnailSupportedRenderers.channelThumbnailRenderer.thumbnail"
            let primaryThumb = (renderer["thumbnail"] as? [String: Any])?["thumbnails"] as? [[String: Any]]
            let ctsr = (renderer["channelThumbnailSupportedRenderers"] as? [String: Any])?["channelThumbnailRenderer"] as? [String: Any]
            let secondaryThumb = (ctsr?["thumbnail"] as? [String: Any])?["thumbnails"] as? [[String: Any]]
            let thumbSources: [[String: Any]]? = primaryThumb ?? secondaryThumb
            let thumbURL = thumbSources?.last.flatMap { $0["url"] as? String }.flatMap { normalizeThumbURL($0) }

            let subscriberCount = (renderer["subscriberCountText"] as? [String: Any])
                .flatMap { extractText($0) }
                ?? (renderer["videoCountText"] as? [String: Any]).flatMap { extractText($0) }

            return Channel(
                id: channelId,
                title: title,
                thumbnailURL: thumbURL,
                subscriberCount: subscriberCount
            )
        }

        func extractChannelFromTile(_ tile: [String: Any]) -> Channel? {
            guard (tile["contentType"] as? String) == "TILE_CONTENT_TYPE_CHANNEL" else { return nil }
            let onSelectCommand = tile["onSelectCommand"] as? [String: Any]
            let channelId: String? = (onSelectCommand?["browseEndpoint"] as? [String: Any])?["browseId"] as? String
                ?? (onSelectCommand?["innertubeCommand"] as? [String: Any])
                    .flatMap { ($0["browseEndpoint"] as? [String: Any])?["browseId"] as? String }
            guard let channelId, !channelId.isEmpty else { return nil }
            let tileMetadata = (tile["metadata"] as? [String: Any])?["tileMetadataRenderer"] as? [String: Any]
            let title = (tileMetadata?["title"] as? [String: Any]).flatMap { extractText($0) } ?? ""
            let tileHeader = (tile["header"] as? [String: Any])?["tileHeaderRenderer"] as? [String: Any]
            let thumbURL = ((tileHeader?["thumbnail"] as? [String: Any])?["thumbnails"] as? [[String: Any]])?
                .last.flatMap { $0["url"] as? String }.flatMap { normalizeThumbURL($0) }
            return Channel(id: channelId, title: title, thumbnailURL: thumbURL)
        }

        func walk(_ obj: Any, depth: Int = 0) {
            guard depth < 50 else {
                return
            }
            if let dict = obj as? [String: Any] {
                // TVHTML5 channel tile
                if let tile = dict["tileRenderer"] as? [String: Any],
                   let channel = extractChannelFromTile(tile) {
                    if seen.insert(channel.id).inserted { channels.append(channel) }
                    return
                }
                // WEB channelRenderer / gridChannelRenderer / compactChannelRenderer
                let rendererKeys = ["channelRenderer", "gridChannelRenderer", "compactChannelRenderer"]
                if let key = rendererKeys.first(where: { dict[$0] is [String: Any] }),
                   let renderer = dict[key] as? [String: Any],
                   let channel = extractChannel(from: renderer) {
                    if seen.insert(channel.id).inserted { channels.append(channel) }
                    return
                }
                for value in dict.values { walk(value, depth: depth + 1) }
            } else if let arr = obj as? [Any] {
                for item in arr { walk(item, depth: depth + 1) }
            }
        }

        walk(json)
        return channels
    }

    // MARK: – Subscribed channels parser (TVHTML5 fallback)
    //
    // Extracts every subscribed channel from a TVHTML5 FEchannels response.
    // Each subscription appears as a `tileRenderer` with `contentType` ==
    // `TILE_CONTENT_TYPE_CHANNEL` and rich metadata (avatar thumbnail, @handle,
    // subscriber count). This is the most complete subscriptions source —
    // `/guide` and FEsubscriptions video-tile parsing miss accounts where the
    // server returns an empty or partial guide.
    func parseChannelsTab(from json: [String: Any]) -> [Channel] {
        var channels: [Channel] = []
        var seen = Set<String>()

        func channelFromTile(_ tile: [String: Any]) -> Channel? {
            guard (tile["contentType"] as? String) == "TILE_CONTENT_TYPE_CHANNEL" else { return nil }
            let channelId: String? = tile["contentId"] as? String
                ?? ((tile["onSelectCommand"] as? [String: Any])?["browseEndpoint"] as? [String: Any])?["browseId"] as? String
            guard let channelId, channelId.hasPrefix("UC") else { return nil }

            let tileMetadata = (tile["metadata"] as? [String: Any])?["tileMetadataRenderer"] as? [String: Any]
            let title = extractText((tileMetadata?["title"] as? [String: Any]) ?? [:]) ?? ""
            // lines[0] → @handle (or whatever the first line is)
            // lines[1] → subscriber count
            let lines = tileMetadata?["lines"] as? [[String: Any]] ?? []
            func lineText(_ index: Int) -> String? {
                guard index < lines.count,
                      let lineRenderer = lines[index]["lineRenderer"] as? [String: Any],
                      let items = lineRenderer["items"] as? [[String: Any]],
                      let firstItem = items.first,
                      let lineItemRenderer = firstItem["lineItemRenderer"] as? [String: Any],
                      let text = lineItemRenderer["text"] as? [String: Any]
                else { return nil }
                return extractText(text)
            }
            let handle = lineText(0).flatMap { s -> String? in
                guard let at = s.firstIndex(of: "@") else { return nil }
                return String(s[at...].components(separatedBy: .whitespacesAndNewlines).first ?? "")
            }
            let subscriberCount = lineText(1)
            // Avatar thumbnail — pick the largest, fall back to none.
            let thumbnails = ((tile["header"] as? [String: Any])?["tileHeaderRenderer"] as? [String: Any])
                .flatMap { ($0["thumbnail"] as? [String: Any])?["thumbnails"] as? [[String: Any]] }
            let thumbURL = thumbnails?.last.flatMap { $0["url"] as? String }.flatMap { normalizeThumbURL($0) }

            return Channel(
                id: channelId,
                title: title,
                handle: handle,
                description: nil,
                thumbnailURL: thumbURL,
                subscriberCount: subscriberCount
            )
        }

        func walk(_ obj: Any, depth: Int = 0) {
            guard depth < 50 else { return }
            if let dict = obj as? [String: Any] {
                if let tile = dict["tileRenderer"] as? [String: Any],
                   let channel = channelFromTile(tile) {
                    if seen.insert(channel.id).inserted { channels.append(channel) }
                    return
                }
                for value in dict.values { walk(value, depth: depth + 1) }
            } else if let arr = obj as? [Any] {
                for item in arr { walk(item, depth: depth + 1) }
            }
        }

        walk(json)
        channels.sort { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        return channels
    }

}
