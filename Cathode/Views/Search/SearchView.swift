import SwiftUI

extension EnvironmentValues {
    @Entry var searchFromMusic = false
}

struct SearchView: View {
    @Environment(\.searchFromMusic) private var searchFromMusic
    @Environment(LibraryStore.self) private var library

    @State private var songs: [MusicItem] = []
    @State private var requestID = UUID()
    @State private var failed = false

    @State private var searchScope: SearchScope = .video
    @State private var searchText: String = ""

    @State private var displayedVideos: [Video] = []
    @State private var displayedChannels: [Channel] = []
    @State private var displayedBookmarks: [Video] = []
    @State private var displayedHistory: [Video] = []
    @State private var nextPageToken: String?
    /// The last remote query that finished successfully, so
    /// reappearing (back from a channel, tab switch) keeps its results.
    @State private var lastCompletedQuery: SearchQuery?

    @State private var isLoading = false
    @State private var isLoadingMore = false
    @FocusState private var isSearchFocused: Bool

    // Combined ID — changing either text or scope cancels and restarts the task.
    // Uses the trimmed text so a trailing space doesn't re-run the same search.
    private var searchQuery: SearchQuery {
        SearchQuery(text: query, scope: searchScope)
    }

    private var query: String { searchText.trimmingCharacters(in: .whitespaces) }

    private var currentResultsEmpty: Bool {
        switch searchScope {
        case .video:      return displayedVideos.isEmpty && songs.isEmpty
        case .channel:  return displayedChannels.isEmpty
        case .bookmark: return displayedBookmarks.isEmpty
        case .history:  return displayedHistory.isEmpty
        }
    }

    private func clearResults() {
        songs = []
        displayedVideos = []
        displayedChannels = []
        displayedBookmarks = []
        displayedHistory = []
        nextPageToken = nil
    }

    // MARK: - Body

    var body: some View {
        Group {
            switch searchScope {
            case .video:      videoContent
            case .channel:  channelContent
            case .bookmark: bookmarkContent
            case .history:  historyContent
            }
        }
        .navigationDestination(for: MusicShelfRoute.self) { route in
            MusicShelfGrid(route: route, songs: songs)
        }
        .onChange(of: searchFromMusic, initial: true) {
            if searchFromMusic { searchScope = .video }
        }
        .navigationTitle("Search")
        .platformNavigationToolbar()
        .searchable(text: $searchText, placement: placement, prompt: searchScope == .video ? "Videos and songs" : "Search…")
        #if !os(tvOS)
        .searchFocused($isSearchFocused)
        #endif
        .searchPresentationToolbarBehavior(.avoidHidingContent)
        #if os(macOS)
        .task { isSearchFocused = true }
        #endif
        .searchScopes($searchScope) {
            ForEach(SearchScope.allCases) { scope in
                Text(scope.rawValue).tag(scope)
            }
        }
        .task(id: searchQuery) {
            let isRemoteScope = searchScope == .video || searchScope == .channel
            if isRemoteScope, searchQuery == lastCompletedQuery, !currentResultsEmpty { return }
            requestID = UUID()
            failed = false
            isLoading = isRemoteScope && !query.isEmpty
            isLoadingMore = false
            lastCompletedQuery = nil
            clearResults()
            guard !query.isEmpty else { return }
            // Debounce only network scopes; Bookmarks/History filter locally.
            if isRemoteScope {
                try? await Task.sleep(for: .milliseconds(350))
                guard !Task.isCancelled else { return }
            }
            await performSearch()
        }
    }

    // MARK: - Scope Content Views

    private var videoContent: some View {
        scopeContent(empty: currentResultsEmpty) {
            VideoGridView(
                videos: displayedVideos,
                isGuestAllowed: true,
                musicItems: songs,
                musicRoute: .songs,
                loadMoreShorts: nextPageToken == nil ? nil : { await loadMore() },
                onReachEnd: { Task { await loadMore() } },
                onRefresh: { await performSearch() }
            )
            .contentMargins(.top, 14, for: .scrollContent)
        }
    }

    private var channelContent: some View {
        scopeContent(empty: displayedChannels.isEmpty) {
            List {
                ForEach(displayedChannels) { channel in
                    ChannelRowView(channel: channel)
                }
            }
        }
    }

    private var bookmarkContent: some View {
        scopeContent(empty: displayedBookmarks.isEmpty) {
            VideoGridView(videos: displayedBookmarks)
        }
    }

    private var historyContent: some View {
        scopeContent(empty: displayedHistory.isEmpty) {
            VideoGridView(videos: displayedHistory)
        }
    }

    @ViewBuilder
    private func scopeContent<Content: View>(
        empty: Bool,
        @ViewBuilder content: () -> Content
    ) -> some View {
        if isLoading {
            UniversalProgressView()
        } else if failed && empty {
            ContentUnavailableView {
                Label("Couldn’t Load Results", systemImage: "wifi.exclamationmark")
            } actions: {
                Button("Retry") { Task { await performSearch() } }
            }
        } else if empty {
            if query.isEmpty {
                ContentUnavailableView(
                    searchScope == .video ? "Search" : "Search \(searchScope.rawValue)",
                    systemImage: "magnifyingglass",
                    description: Text(searchScope == .video ? "Find videos and songs." : "Type to search \(searchScope.rawValue.lowercased()).")
                )
            } else {
                ContentUnavailableView.search(text: query)
            }
        } else {
            content()
        }
    }

    // MARK: - Data Fetching

    private func performSearch() async {
        guard !query.isEmpty else { return }
        let requested = searchQuery
        let id = UUID()
        requestID = id
        failed = false
        isLoadingMore = false
        isLoading = currentResultsEmpty
        defer { if requestID == id { isLoading = false } }
        switch requested.scope {
        case .video:
            async let videoRequest = loadVideos(requested, id: id)
            async let musicRequest = loadSongs(requested, id: id)
            let (videosLoaded, songsLoaded) = await (videoRequest, musicRequest)
            guard !Task.isCancelled, id == requestID, requested == searchQuery else { return }
            failed = !videosLoaded || !songsLoaded
            if !failed { lastCompletedQuery = requested }
        case .channel:
            let channels = try? await InnerTubeAPI.shared.searchChannels(query: requested.text)
            guard !Task.isCancelled, id == requestID, requested == searchQuery else { return }
            displayedChannels = channels ?? []
            failed = channels == nil
            if !failed { lastCompletedQuery = requested }
        case .bookmark:
            displayedBookmarks = library.watchLater.filter { matchesQuery($0) }
        case .history:
            displayedHistory = library.history.filter { matchesQuery($0) }
        }
    }

    // Publish each section independently so a slow service cannot hold up the other.
    private func loadVideos(_ request: SearchQuery, id: UUID) async -> Bool {
        guard let group = try? await InnerTubeAPI.shared.search(query: request.text),
              !Task.isCancelled, id == requestID, request == searchQuery else { return false }
        displayedVideos = mergedResults([], with: group.videos)
        nextPageToken = group.nextPageToken
        if !displayedVideos.isEmpty { isLoading = false }
        return true
    }

    private func loadSongs(_ request: SearchQuery, id: UUID) async -> Bool {
        guard let matches = try? await YouTubeMusicAPI.shared.search(request.text),
              !Task.isCancelled, id == requestID, request == searchQuery else { return false }
        var seen = Set<String>()
        songs = matches.filter { seen.insert($0.id).inserted }
        if !songs.isEmpty { isLoading = false }
        return true
    }

    private func loadMore() async {
        guard let token = nextPageToken, !isLoadingMore, !query.isEmpty else { return }
        let id = requestID
        isLoadingMore = true
        defer { if id == requestID { isLoadingMore = false } }
        do {
            let group = try await InnerTubeAPI.shared.search(
                query: query,
                continuationToken: token
            )
            guard id == requestID, token == nextPageToken else { return }
            displayedVideos = mergedResults(displayedVideos, with: group.videos)
            nextPageToken = group.nextPageToken == token ? nil : group.nextPageToken
        } catch {
            print("SearchView loadMore: \(error.localizedDescription)")
        }
    }

    // YouTube can repeat a Short in the regular results or on another page.
    private func mergedResults(_ existing: [Video], with page: [Video]) -> [Video] {
        var results = existing
        var indices = Dictionary(uniqueKeysWithValues: existing.indices.map { (existing[$0].id, $0) })
        for video in page where !isChannelEntry(video) {
            if let index = indices[video.id] {
                if video.isShort {
                    results[index].isShort = true
                    if video.hasPortraitThumbnail { results[index].hasPortraitThumbnail = true }
                    if let url = video.shortsThumbnailURL { results[index].shortsThumbnailURL = url }
                }
            } else {
                indices[video.id] = results.count
                results.append(video)
            }
        }
        return results
    }

    private func matchesQuery(_ video: Video) -> Bool {
        video.title.localizedStandardContains(query)
            || video.channelTitle.localizedStandardContains(query)
    }

    private func isChannelEntry(_ v: Video) -> Bool {
        v.id.hasPrefix("UC") && v.id.count > 11 && v.duration == nil
    }

    private var placement: SearchFieldPlacement {
        #if os(tvOS)
        .automatic
        #else
        .toolbarPrincipal
        #endif
    }
}

// MARK: - Supporting Types

private struct SearchQuery: Equatable, Hashable {
    let text: String
    let scope: SearchScope
}

enum SearchScope: String, Hashable, CaseIterable, Identifiable {
    case video    = "Videos"
    case channel  = "Channels"
    case bookmark = "Bookmarks"
    case history  = "History"
    var id: String { rawValue }
}
