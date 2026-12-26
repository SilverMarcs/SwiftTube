import Foundation

// MARK: - Social interaction endpoints (Watch Later, subscriptions, next, comments)

extension InnerTubeAPI {

    // MARK: - Watch Later

    /// Adds a video to the authenticated user's Watch Later playlist (id "WL").
    /// Uses the TVHTML5 client's `browse_edit_playlist` endpoint with ACTION_ADD_VIDEO,
    /// mirroring the Android SmartTube `PlaylistPresenter` → `ACTION_ADD_VIDEO` flow.
    /// Requires authentication.
    public func addToWatchLater(videoId: String) async throws {
        var body = makeBody(client: tvClientContext)
        body["playlistId"] = "WL"
        body["actions"] = [["addedVideoId": videoId, "action": "ACTION_ADD_VIDEO"]]
        _ = try await postTV(endpoint: "browse/edit_playlist", body: body)
    }

    /// Removes a video from the authenticated user's Watch Later playlist (id "WL").
    /// Mirrors `addToWatchLater`, but removal is by video ID via
    /// ACTION_REMOVE_VIDEO_BY_VIDEO_ID: plain ACTION_REMOVE_VIDEO expects a
    /// per-entry `setVideoId` (the playlist-item ID), not the video ID, and
    /// returns INVALID_ARGUMENT (400) when handed a video ID instead.
    /// Requires authentication.
    public func removeFromWatchLater(videoId: String) async throws {
        var body = makeBody(client: tvClientContext)
        body["playlistId"] = "WL"
        body["actions"] = [["removedVideoId": videoId, "action": "ACTION_REMOVE_VIDEO_BY_VIDEO_ID"]]
        _ = try await postTV(endpoint: "browse/edit_playlist", body: body)
    }

    // MARK: - Subscriptions

    /// Subscribes the authenticated user to a channel. Verified working against
    /// the TV InnerTube endpoint with our Bearer token — round-tripped through
    /// FEchannels.
    public func subscribe(channelId: String) async throws {
        var body = makeBody(client: tvClientContext)
        body["channelIds"] = [channelId]
        _ = try await postTV(endpoint: "subscription/subscribe", body: body)
    }

    /// Unsubscribes the authenticated user from a channel.
    public func unsubscribe(channelId: String) async throws {
        var body = makeBody(client: tvClientContext)
        body["channelIds"] = [channelId]
        _ = try await postTV(endpoint: "subscription/unsubscribe", body: body)
    }

    // MARK: - Next (related videos / SuggestionsController equivalent)

    /// Fetches related/suggested videos for a video.
    /// When authenticated, uses TVHTML5 on youtubei.googleapis.com so the Bearer
    /// token is accepted; without auth, falls back to the WEB client.
    public func fetchNextInfo(videoId: String) async throws -> NextInfo {
        let isAuth = authToken != nil
        var tvBody = makeBody(client: isAuth ? tvClientContext : webClientContext)
        tvBody["videoId"] = videoId

        if isAuth {
            // TV client (/next) returns related videos but omits
            // engagementPanels (where chapters live). Make a second sequential
            // WEB /next call to extract chapters — no auth needed.
            // (async let cannot be used here: [String:Any] is not Sendable in Swift 6.)
            var webBody = makeBody(client: webClientContext)
            webBody["videoId"] = videoId
            let tvData  = try await postTV(endpoint: "next", body: tvBody)
            let webData = try await post(endpoint: "next", body: webBody)
            let videos   = parseRelatedVideos(from: tvData)
            let chapters = parseChapters(from: webData)
            return NextInfo(relatedVideos: videos, chapters: chapters)
        } else {
            let data     = try await post(endpoint: "next", body: tvBody)
            let videos   = parseRelatedVideos(from: data)
            let chapters = parseChapters(from: data)
            return NextInfo(relatedVideos: videos, chapters: chapters)
        }
    }

    // MARK: - Comments

    public struct CommentsPage: Sendable {
        public let comments: [Comment]
        public let nextPageToken: String?
    }

    /// Fetches the first page of top-level comments for a video.
    /// Uses the WEB client: calls `/next` with the videoId to extract the
    /// comments continuation token from `engagementPanels`, then fetches comments.
    /// Returns an empty page when comments are disabled or the token is absent.
    public func fetchComments(videoId: String) async throws -> CommentsPage {
        var body = makeBody(client: webClientContext)
        body["videoId"] = videoId
        let nextData = try await post(endpoint: "next", body: body)
        guard let token = parseCommentsContinuationToken(from: nextData) else {
            return CommentsPage(comments: [], nextPageToken: nil)
        }
        return try await fetchMoreComments(continuationToken: token)
    }

    /// Fetches the next page of comments using a continuation token from a prior `CommentsPage`.
    public func fetchMoreComments(continuationToken: String) async throws -> CommentsPage {
        let body = makeBody(client: webClientContext, continuationToken: continuationToken)
        let data = try await post(endpoint: "next", body: body)
        let page = CommentPageParser.parse(data)
        return CommentsPage(comments: page.comments, nextPageToken: page.nextPageToken)
    }

    // MARK: - Private social parsers

    /// Parses related / suggested videos from a `/next` response.
    ///
    /// Related videos live under `secondaryResults` on WEB two-column watch
    /// pages, or in the TV client's related shelf. The item renderer varies by
    /// client/API version: the TV client returns `compactVideoRenderer`, while
    /// the modern WEB client returns `lockupViewModel` (v2). Rather than match a
    /// single renderer, we scope to the `secondaryResults` subtree (so we don't
    /// scoop up the primary video or the autoplay/watch-queue entries) and hand
    /// it to the shared `parseVideoGroup`, which already dispatches every
    /// renderer variant. Falls back to the whole response if the subtree isn't
    /// found (older TV layouts).
    private func parseRelatedVideos(from json: [String: Any]) -> [Video] {
        var subtree: [String: Any]? = nil
        func findSecondary(_ obj: Any, depth: Int = 0) {
            guard subtree == nil, depth < 60 else { return }
            if let dict = obj as? [String: Any] {
                if let s = dict["secondaryResults"] as? [String: Any] { subtree = s; return }
                for value in dict.values { findSecondary(value, depth: depth + 1) }
            } else if let arr = obj as? [Any] {
                for item in arr { findSecondary(item, depth: depth + 1) }
            }
        }
        findSecondary(json)

        let source = subtree ?? json
        let group = try? parseVideoGroup(from: source, title: nil)
        var seen = Set<String>()
        let related = (group?.videos ?? []).filter { seen.insert($0.id).inserted }
        return Array(related.prefix(25))
    }

    /// Parses video chapters from a `/next` response.
    /// Chapters live in `engagementPanels[].engagementPanelSectionListRenderer
    ///   .content.macroMarkersListRenderer.contents[].macroMarkersListItemRenderer`.
    /// Each item carries a `title` text object and either
    ///   - `onTap.watchEndpoint.startTimeSeconds` (Int) — preferred, or
    ///   - `timeDescription` text object — fallback (parsed via `parseDuration`).
    private func parseChapters(from json: [String: Any]) -> [Chapter] {
        var chapters: [Chapter] = []
        func walk(_ obj: Any, depth: Int = 0) {
            guard depth < 50 else { return }
            if let dict = obj as? [String: Any] {
                if let renderer = dict["macroMarkersListItemRenderer"] as? [String: Any] {
                    let title = (renderer["title"] as? [String: Any]).flatMap { extractText($0) } ?? ""
                    // startTimeSeconds arrives as Int, Double, or NSNumber depending on
                    // how JSONSerialization bridges the JSON number — handle all three.
                    let startTime: TimeInterval? = {
                        if let watchEndpoint = (renderer["onTap"] as? [String: Any])
                            .flatMap({ $0["watchEndpoint"] as? [String: Any] }) {
                            let raw = watchEndpoint["startTimeSeconds"]
                            if let n = raw as? Int    { return TimeInterval(n) }
                            if let n = raw as? Double { return n }
                            if let n = raw as? NSNumber { return n.doubleValue }
                            if let s = raw as? String { return TimeInterval(s) }
                        }
                        // Fallback: parse the visible time description (e.g. "1:23")
                        return (renderer["timeDescription"] as? [String: Any])
                            .flatMap { extractText($0) }
                            .flatMap { parseDuration($0) }
                    }()
                    if let t = startTime {
                        chapters.append(Chapter(title: title, startTime: t))
                    }
                    return
                }
                for value in dict.values { walk(value, depth: depth + 1) }
            } else if let arr = obj as? [Any] {
                for item in arr { walk(item, depth: depth + 1) }
            }
        }
        walk(json)
        return chapters.sorted { $0.startTime < $1.startTime }
    }

    /// Finds the comments continuation token inside the `engagementPanels` of a
    /// `/next` response — looks for the panel whose `panelIdentifier` or header title
    /// contains "comment".
    private func parseCommentsContinuationToken(from json: [String: Any]) -> String? {
        guard let panels = json["engagementPanels"] as? [[String: Any]] else { return nil }
        for panel in panels {
            guard let pslr = panel["engagementPanelSectionListRenderer"] as? [String: Any] else { continue }
            let panelId = pslr["panelIdentifier"] as? String ?? ""
            let headerTitle: String = {
                let header = pslr["header"] as? [String: Any]
                let thr = header?["engagementPanelTitleHeaderRenderer"] as? [String: Any]
                return (thr?["title"] as? [String: Any]).flatMap { extractText($0) } ?? ""
            }()
            guard panelId.lowercased().contains("comment") || headerTitle.lowercased().contains("comment") else {
                continue
            }
            var found: String? = nil
            func findToken(_ obj: Any, depth: Int = 0) {
                guard found == nil else { return }
                guard depth < 50 else { return }
                if let dict = obj as? [String: Any] {
                    if let contItem = dict["continuationItemRenderer"] as? [String: Any],
                       let endpoint = contItem["continuationEndpoint"] as? [String: Any],
                       let cmd = endpoint["continuationCommand"] as? [String: Any],
                       let t = cmd["token"] as? String {
                        found = t
                        return
                    }
                    for v in dict.values { findToken(v, depth: depth + 1) }
                } else if let arr = obj as? [Any] {
                    for item in arr { findToken(item, depth: depth + 1) }
                }
            }
            findToken(pslr["content"] as Any)
            if let t = found { return t }
        }
        return nil
    }

    // MARK: - Private: parseVideoRenderer passthrough
    // Social parsers (parseRelatedVideos) call parseVideoRenderer which lives in
    // InnerTubeAPI+VideoRenderers.swift. Because both files declare extensions on the
    // same actor, Swift resolves the call correctly at compile time.
}
