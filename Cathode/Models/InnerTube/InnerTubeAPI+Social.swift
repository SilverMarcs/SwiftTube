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

    // MARK: - Next (related videos)

    /// Fetches related/suggested videos for a video.
    /// When authenticated, uses TVHTML5 on youtubei.googleapis.com so the Bearer
    /// token is accepted; without auth, falls back to the WEB client.
    public func fetchRelatedVideos(videoId: String) async throws -> [Video] {
        guard authToken != nil else {
            return try await webNextSummary(videoId: videoId).related
        }
        var body = makeBody(client: tvClientContext)
        body["videoId"] = videoId
        let data = try await postTV(endpoint: "next", body: body)
        if !Task.isCancelled, let token = parseTVCommentsToken(from: data) {
            pruneWebNextCache()
            tvCommentsTokens[videoId] = TVCommentsEntry(created: Date(), token: token)
        }
        return parseRelatedVideos(from: data)
    }

    // MARK: - Shared WEB /next

    /// What Cathode reads from a video's WEB `/next` response. The raw JSON
    /// (~500 KB) isn't kept.
    struct WebNextSummary: Sendable {
        let related: [Video]
        let commentsToken: String?
    }

    struct WebNextCacheEntry {
        let created: Date
        let next: Task<WebNextSummary, Error>
        var firstCommentsPage: CommentsPage?
    }

    struct TVCommentsEntry {
        let created: Date
        let token: String
        var firstCommentsPage: CommentsPage?
    }

    /// How long a video's WEB `/next` summary and first comments page are reused.
    static let webNextCacheLifetime: TimeInterval = 10 * 60
    private static let webNextCacheLimit = 20

    private func pruneWebNextCache() {
        let now = Date()
        webNextCache = webNextCache.filter { now.timeIntervalSince($0.value.created) < Self.webNextCacheLifetime }
        if webNextCache.count > Self.webNextCacheLimit,
           let oldest = webNextCache.min(by: { $0.value.created < $1.value.created })?.key {
            webNextCache[oldest] = nil
        }
        tvCommentsTokens = tvCommentsTokens.filter { now.timeIntervalSince($0.value.created) < Self.webNextCacheLifetime }
        if tvCommentsTokens.count > Self.webNextCacheLimit,
           let oldest = tvCommentsTokens.min(by: { $0.value.created < $1.value.created })?.key {
            tvCommentsTokens[oldest] = nil
        }
    }

    /// One WEB `/next` per video, shared by related videos and comments. The
    /// request runs in its own task so one caller's cancellation doesn't fail
    /// the others; a failed request is dropped so the next caller retries.
    private func webNextSummary(videoId: String) async throws -> WebNextSummary {
        pruneWebNextCache()
        let task: Task<WebNextSummary, Error>
        if let entry = webNextCache[videoId] {
            task = entry.next
        } else {
            task = Task {
                var body = self.makeBody(client: self.webClientContext)
                body["videoId"] = videoId
                let data = try await self.post(endpoint: "next", body: body)
                return WebNextSummary(
                    related: self.parseRelatedVideos(from: data),
                    commentsToken: self.parseCommentsContinuationToken(from: data)
                )
            }
            webNextCache[videoId] = WebNextCacheEntry(created: Date(), next: task)
        }
        do {
            return try await task.value
        } catch {
            if webNextCache[videoId]?.next == task { webNextCache[videoId] = nil }
            throw error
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
    /// The `/next` lookup is shared with related videos, and a non-empty first
    /// page is reused for `webNextCacheLifetime`. Signed in, the token from the
    /// related videos' TV `/next` is tried first, skipping WEB `/next`.
    public func fetchComments(videoId: String) async throws -> CommentsPage {
        pruneWebNextCache()
        if let page = webNextCache[videoId]?.firstCommentsPage { return page }
        if let entry = tvCommentsTokens[videoId] {
            if let page = entry.firstCommentsPage { return page }
            // A TV token that fails or yields nothing falls back to WEB `/next`.
            if let page = try? await fetchMoreComments(continuationToken: entry.token), !page.comments.isEmpty {
                tvCommentsTokens[videoId]?.firstCommentsPage = page
                return page
            }
            try Task.checkCancellation()
            if tvCommentsTokens[videoId]?.token == entry.token { tvCommentsTokens[videoId] = nil }
        }
        guard let token = try await webNextSummary(videoId: videoId).commentsToken else {
            return CommentsPage(comments: [], nextPageToken: nil)
        }
        let page = try await fetchMoreComments(continuationToken: token)
        if !page.comments.isEmpty { webNextCache[videoId]?.firstCommentsPage = page }
        return page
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

    /// The selected ("Top") comments sort's token from a TV `/next` response:
    /// `engagementPanels[comment panel].header.engagementPanelTitleHeaderRenderer
    /// .menu.sortFilterSubMenuRenderer.subMenuItems[selected]
    /// .continuation.reloadContinuationData.continuation`. Same token as WEB's.
    private func parseTVCommentsToken(from json: [String: Any]) -> String? {
        guard let panels = json["engagementPanels"] as? [[String: Any]] else { return nil }
        for panel in panels {
            guard let pslr = panel["engagementPanelSectionListRenderer"] as? [String: Any],
                  (pslr["panelIdentifier"] as? String)?.lowercased().contains("comment") == true,
                  let header = pslr["header"] as? [String: Any],
                  let title = header["engagementPanelTitleHeaderRenderer"] as? [String: Any],
                  let menu = title["menu"] as? [String: Any],
                  let sort = menu["sortFilterSubMenuRenderer"] as? [String: Any],
                  let items = sort["subMenuItems"] as? [[String: Any]],
                  let item = items.first(where: { $0["selected"] as? Bool == true }) ?? items.first,
                  let continuation = item["continuation"] as? [String: Any],
                  let reload = continuation["reloadContinuationData"] as? [String: Any],
                  let token = reload["continuation"] as? String, !token.isEmpty
            else { continue }
            return token
        }
        return nil
    }
}
