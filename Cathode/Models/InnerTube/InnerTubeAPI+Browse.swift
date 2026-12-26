import Foundation

// MARK: - Browse endpoints

extension InnerTubeAPI {

    // MARK: - Visitor data helper

    /// Extracts `responseContext.visitorData` from a browse response and stores it.
    /// The stored token is included in subsequent home-feed requests so YouTube can
    /// tailor recommendations to this specific device/session.
    func updateVisitorData(from response: [String: Any]) {
        guard let ctx = response["responseContext"] as? [String: Any],
              let vd = ctx["visitorData"] as? String, !vd.isEmpty else { return }
        visitorData = vd
    }

    // MARK: - Subscriptions

    /// Fetches subscriptions feed (requires auth).
    /// Uses TVHTML5 client on youtubei.googleapis.com — the only endpoint that accepts
    /// the OAuth token issued by the TV device-code flow.
    public func fetchSubscriptions(continuationToken: String? = nil) async throws -> VideoGroup {
        var body = makeBody(client: tvClientContext, continuationToken: continuationToken)
        if continuationToken == nil {
            body["browseId"] = "FEsubscriptions"
        }
        let data = try await postTV(endpoint: "browse", body: body)
        var group = try parseVideoGroup(from: data, title: "Subscriptions")
        // Sort newest-first so the feed is in chronological order regardless of the
        // order YouTube's API returns tiles. Matches LocalSubscriptionFeedService behaviour.
        group.videos.sort { ($0.publishedAt ?? .distantPast) > ($1.publishedAt ?? .distantPast) }
        return group
    }

    /// Fetches the list of channels the authenticated user subscribes to (requires auth).
    ///
    /// Calls TV `/browse?FEchannels` — the "Subscriptions → Channels" tab. Returns
    /// every subscribed channel as a `TILE_CONTENT_TYPE_CHANNEL` tile with avatar,
    /// @handle, and subscriber count.
    public func fetchSubscribedChannels() async throws -> [Channel] {
        var body = makeBody(client: tvClientContext)
        body["browseId"] = "FEchannels"
        let data = try await postTV(endpoint: "browse", body: body)
        return parseChannelsTab(from: data)
    }

    // MARK: - History

    /// Fetches the user's watch history (requires TV OAuth). Browse-style
    /// `FEhistory` works with the TV client even though the same client's
    /// /player endpoint is IP-blocked — the restriction is player-only.
    public func fetchHistory(continuationToken: String? = nil) async throws -> VideoGroup {
        var body = makeBody(client: tvClientContext, continuationToken: continuationToken)
        if continuationToken == nil {
            body["browseId"] = "FEhistory"
        }
        let data = try await postTV(endpoint: "browse", body: body)
        return try parseVideoGroup(from: data, title: "History")
    }

    // MARK: - Search

    public func search(query: String, continuationToken: String? = nil) async throws -> VideoGroup {
        var body = makeBody(client: webClientContext, continuationToken: continuationToken)
        if continuationToken == nil {
            body["query"] = query
        }
        let data = try await post(endpoint: "search", body: body)
        return try parseVideoGroup(from: data, title: "Search: \(query)")
    }

    // Shorts feed lives in InnerTubeAPI+Shorts.swift (personalised home shelf +
    // reel_watch_sequence). FEshorts is dead (HTTP 400 on every client).
}
