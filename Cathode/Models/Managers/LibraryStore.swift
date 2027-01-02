//
//  LibraryStore.swift
//  Cathode
//
//  Single source of truth for subscribed channels, Watch Later, and history.
//  Everything is YouTube-backed via TV OAuth:
//   - Subscribed channels + Watch Later — InnerTube TV client
//   - History                            — InnerTube TV client (FEhistory browse)
//   - Watch progress                     — `Video.watchProgress` in feed/history
//                                          responses; updated server-side by the
//                                          TV watchtime reports from VideoManager.
//
//  No local persistence. Legacy iCloud KV keys (`resumePositions_yt`,
//  `historyVideos_yt`) are left untouched so a downgrade can still read them.
//

import Foundation
import SwiftUI

@MainActor
@Observable
final class LibraryStore {
    static let shared = LibraryStore()

    private(set) var subscribedChannels: [Channel] = []
    private(set) var watchLater: [Video] = []
    private(set) var allHistory: [Video] = []
    private var musicSessionID: UUID?
    private var playedMusic: [String: MusicItem] = [:]

    // TV history can omit the music type. Supplement it only with tracks that
    // actually played in this sign-in session, never the rest of the radio queue.
    func musicDidPlay(_ track: MusicItem) {
        let auth = YTTVAuthManager.shared
        guard auth.isSignedIn else { return }
        if musicSessionID != auth.sessionID {
            musicSessionID = auth.sessionID
            playedMusic.removeAll()
        }
        if playedMusic[track.id] == nil { playedMusic[track.id] = track }
    }

    private func historyTrack(_ video: Video) -> MusicItem? {
        guard !video.isShort else { return nil }
        if musicSessionID == YTTVAuthManager.shared.sessionID, let track = playedMusic[video.id] {
            return track
        }
        switch video.musicVideoType {
        case "MUSIC_VIDEO_TYPE_ATV", "MUSIC_VIDEO_TYPE_OMV", "MUSIC_VIDEO_TYPE_UGC":
            return MusicItem(id: video.id, title: video.title, artist: video.channelTitle, artwork: nil)
        default:
            return nil
        }
    }

    var history: [Video] { allHistory.filter { historyTrack($0) == nil } }

    var musicHistory: [MusicItem] {
        var seen = Set<String>()
        return allHistory.compactMap { video in
            guard seen.insert(video.id).inserted else { return nil }
            return historyTrack(video)
        }
    }

    private(set) var watchLaterState: ContentLoadState = .loading
    private(set) var historyState: ContentLoadState = .loading

    /// Channel metadata indexed by channelId. Hydrated from `subscribedChannels`
    /// on every refresh, and extended on demand when views resolve a channel
    /// the user isn't subscribed to (e.g. tapping into a creator from search).
    private(set) var channelsById: [String: Channel] = [:]
    /// Same channels by display name, for TV items that carry only the name.
    private var channelsByTitle: [String: Channel] = [:]
    /// In-flight `loadChannel` requests by reference.
    private var channelLoads: [String: Task<Void, Never>] = [:]

    private var watchLaterNextPageToken: String?
    private(set) var historyNextPageToken: String?
    private var isLoadingMoreWatchLater = false
    private var isLoadingMoreHistory = false

    private var refreshTask: Task<Void, Never>?
    private var watchLaterRefreshTask: Task<Void, Never>?
    private var historyRefreshTask: Task<Void, Never>?
    private var scheduledHistoryRefresh: Task<Void, Never>?

    private init() {}

    // MARK: - Refresh

    /// Pulls subscribed channels, Watch Later, and history from YouTube.
    /// Coalesces concurrent calls. No-op when not signed in (TV OAuth).
    func refresh() async {
        guard YTTVAuthManager.shared.isSignedIn else {
            return
        }
        if let existing = refreshTask, !existing.isCancelled {
            await existing.value
            return
        }
        let task = Task { await self.performRefresh() }
        refreshTask = task
        await task.value
        refreshTask = nil
    }

    /// The three lists are independent requests writing separate state, so
    /// they run concurrently: launch waits for the slowest, not the sum.
    private func performRefresh() async {
        async let channels: Void = refreshSubscribedChannels()
        async let watchLater: Void = refreshWatchLater()
        async let history: Void = refreshHistory()
        _ = await (channels, watchLater, history)
    }

    private func refreshSubscribedChannels() async {
        do {
            let channels = try await InnerTubeAPI.shared.fetchSubscribedChannels()
            self.subscribedChannels = channels
            for ch in channels { remember(ch) }
        } catch {
        }
    }

    /// Refresh only Watch Later, for the Bookmarks screen.
    func refreshWatchLater() async {
        guard YTTVAuthManager.shared.isSignedIn else { return }
        if let existing = watchLaterRefreshTask {
            await existing.value
            return
        }
        if case .failed = watchLaterState { watchLaterState = .loading }
        let task = Task {
            do {
                let group = try await InnerTubeAPI.shared.fetchPlaylistVideos(playlistId: "WL", continuationToken: nil)
                self.watchLater = group.videos
                self.watchLaterNextPageToken = group.nextPageToken
                self.watchLaterState = .loaded
            } catch {
                self.watchLaterState = .failed(error.localizedDescription)
            }
        }
        watchLaterRefreshTask = task
        await task.value
        watchLaterRefreshTask = nil
    }

    /// Refresh only history when opening it or after the final progress report.
    func refreshHistory() async {
        guard YTTVAuthManager.shared.isSignedIn else { return }
        if let existing = historyRefreshTask {
            await existing.value
            return
        }
        if case .failed = historyState { historyState = .loading }
        let task = Task {
            do {
                let group = try await InnerTubeAPI.shared.fetchHistory(continuationToken: nil)
                self.allHistory = group.videos
                self.historyNextPageToken = group.nextPageToken
                self.historyState = .loaded
            } catch {
                // Retain the last loaded history when the network is unavailable.
                self.historyState = .failed(error.localizedDescription)
            }
        }
        historyRefreshTask = task
        await task.value
        historyRefreshTask = nil
    }

    func scheduleHistoryRefresh() {
        scheduledHistoryRefresh?.cancel()
        scheduledHistoryRefresh = Task {
            do { try await Task.sleep(for: .seconds(2)) }
            catch { return }
            await refreshHistory()
        }
    }

    // MARK: - Channel cache

    func channel(forId id: String) -> Channel? {
        if let direct = channelsById[id] { return direct }
        if id.hasPrefix("@") {
            return subscribedChannels.first { $0.handle == id }
        }
        return nil
    }

    /// Resolves a feed item's channel by its reference, falling back to the
    /// exact channel name for TV items that carry no reference.
    func channel(for video: Video) -> Channel? {
        if let id = video.channelId, !id.isEmpty, let channel = channel(forId: id) { return channel }
        guard !video.channelTitle.isEmpty else { return nil }
        return channelsByTitle[video.channelTitle]
    }

    func remember(_ channel: Channel) {
        channelsById[channel.id] = channel
        channelsByTitle[channel.title] = channel
    }

    /// Share creator metadata between TV tiles when only some include it.
    func learnChannels(from videos: [Video]) {
        for video in videos {
            guard let id = video.channelId, !id.isEmpty, channelsById[id] == nil,
                  let avatar = video.channelAvatarURL else { continue }
            remember(Channel(id: id, title: video.channelTitle, thumbnailURL: avatar))
        }
    }

    /// Fetches a channel a feed referenced but didn't describe. Feeds often
    /// reference the channel by @handle, so the result is also stored under
    /// that reference for later lookups.
    /// Concurrent calls for the same reference share one request.
    func loadChannel(forId id: String) async {
        guard channel(forId: id) == nil else { return }
        if let pending = channelLoads[id] {
            await pending.value
            return
        }
        let task = Task {
            do {
                let channel = try await InnerTubeAPI.shared.fetchChannelInfo(channelId: id)
                remember(channel)
                channelsById[id] = channel
            } catch {
                print("LibraryStore channel fetch failed for \(id): \(error)")
            }
            channelLoads[id] = nil
        }
        channelLoads[id] = task
        await task.value
    }

    // MARK: - Pagination

    func loadMoreWatchLater() async {
        guard let token = watchLaterNextPageToken, !isLoadingMoreWatchLater else { return }
        isLoadingMoreWatchLater = true
        defer { isLoadingMoreWatchLater = false }
        do {
            let group = try await InnerTubeAPI.shared.fetchPlaylistVideos(playlistId: "WL", continuationToken: token)
            let existing = Set(watchLater.map(\.id))
            watchLater.append(contentsOf: group.videos.filter { !existing.contains($0.id) })
            watchLaterNextPageToken = group.nextPageToken
        } catch {
            print("loadMoreWatchLater: \(error)")
        }
    }

    /// Whether the history stream has another page to fetch.
    var canLoadMoreHistory: Bool { historyNextPageToken != nil }

    func loadMoreHistory(forMusic: Bool = false) async {
        guard let token = historyNextPageToken, !isLoadingMoreHistory else { return }
        isLoadingMoreHistory = true
        defer { isLoadingMoreHistory = false }
        do {
            var existing = Set(allHistory.map(\.id))
            var seenTokens = Set<String>()
            var next: String? = token
            let initialCount = history.count
            while let page = next, seenTokens.insert(page).inserted {
                let group = try await InnerTubeAPI.shared.fetchHistory(continuationToken: page)
                guard historyNextPageToken == page else { return }
                allHistory.append(contentsOf: group.videos.filter { existing.insert($0.id).inserted })
                next = group.nextPageToken.flatMap { seenTokens.contains($0) ? nil : $0 }
                historyNextPageToken = next
                if forMusic || history.count > initialCount { break }
            }
        } catch {
            print("loadMoreHistory: \(error)")
        }
    }

    // MARK: - Subscriptions

    /// Resilient subscription check — `channelId` may be either the canonical
    /// `UC…` form or a `@handle`, depending on where the caller got it (video
    /// tiles sometimes only carry the handle).
    func isSubscribed(channelId: String) -> Bool {
        if subscribedChannels.contains(where: { $0.id == channelId }) { return true }
        if channelId.hasPrefix("@") {
            return subscribedChannels.contains { $0.handle == channelId }
        }
        return false
    }

    /// Toggles subscription state for a channel. Optimistic local update; rolls
    /// back if the server call fails. YouTube's FEchannels list lags about
    /// 5-10s after subscribe/unsubscribe, so we manage local state directly
    /// rather than re-fetching immediately.
    func toggleSubscription(_ channel: Channel) {
        let id = channel.id
        if let index = subscribedChannels.firstIndex(where: { $0.id == id }) {
            let removed = subscribedChannels.remove(at: index)
            Task {
                guard YTTVAuthManager.shared.isSignedIn else { return }
                do {
                    try await InnerTubeAPI.shared.unsubscribe(channelId: id)
                } catch {
                    self.insertSubscriptionLocal(removed)
                }
            }
        } else {
            insertSubscriptionLocal(channel)
            Task {
                guard YTTVAuthManager.shared.isSignedIn else { return }
                do {
                    try await InnerTubeAPI.shared.subscribe(channelId: id)
                } catch {
                    self.subscribedChannels.removeAll { $0.id == id }
                }
            }
        }
    }

    private func insertSubscriptionLocal(_ channel: Channel) {
        guard !subscribedChannels.contains(where: { $0.id == channel.id }) else { return }
        // Keep alphabetical ordering to match `parseChannelsTab`'s sort.
        let insertIndex = subscribedChannels.firstIndex { existing in
            existing.title.localizedCaseInsensitiveCompare(channel.title) == .orderedDescending
        } ?? subscribedChannels.endIndex
        subscribedChannels.insert(channel, at: insertIndex)
        channelsById[channel.id] = channel
    }

    // MARK: - Bookmarks (Watch Later)

    func isBookmarked(_ videoId: String) -> Bool {
        watchLater.contains { $0.id == videoId }
    }

    /// Toggles Watch Later membership. Optimistic local update; rolls back if
    /// the server call fails.
    func toggleBookmark(_ video: Video) {
        let id = video.id
        if let index = watchLater.firstIndex(where: { $0.id == id }) {
            let removed = watchLater.remove(at: index)
            Task {
                guard YTTVAuthManager.shared.isSignedIn else { return }
                do {
                    try await InnerTubeAPI.shared.removeFromWatchLater(videoId: id)
                } catch {
                    self.insertBookmarkLocal(removed)
                }
            }
        } else {
            insertBookmarkLocal(video)
            Task {
                guard YTTVAuthManager.shared.isSignedIn else { return }
                do {
                    try await InnerTubeAPI.shared.addToWatchLater(videoId: id)
                } catch {
                    self.watchLater.removeAll { $0.id == id }
                }
            }
        }
    }

    private func insertBookmarkLocal(_ video: Video) {
        guard !watchLater.contains(where: { $0.id == video.id }) else { return }
        watchLater.insert(video, at: 0)
    }

    func removeBookmark(_ videoId: String) {
        guard let idx = watchLater.firstIndex(where: { $0.id == videoId }) else { return }
        let removed = watchLater.remove(at: idx)
        Task {
            guard YTTVAuthManager.shared.isSignedIn else { return }
            do {
                try await InnerTubeAPI.shared.removeFromWatchLater(videoId: videoId)
            } catch {
                self.insertBookmarkLocal(removed)
            }
        }
    }

    // MARK: - Resume positions
    //
    // Resume comes from YouTube's `watchProgress` field in feed/history rows,
    // populated server-side by the watchtime pings VideoManager fires. No
    // local cache.

    func resumeSeconds(for video: Video) -> Double? {
        guard let ratio = video.watchProgress, ratio > 0,
              let duration = video.duration, duration > 0 else { return nil }
        return ratio * duration
    }
}
