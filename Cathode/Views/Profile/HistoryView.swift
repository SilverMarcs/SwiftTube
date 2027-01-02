import SwiftUI

struct HistoryView: View {
    struct Route: Hashable {}
    @Environment(LibraryStore.self) private var library

    var body: some View {
        Section {
            ForEach(Array(library.history.prefix(3))) { video in
                CompactVideoCard(video: video)
            }

            NavigationLink(value: Route()) {
                Text("View full history")
                    .foregroundStyle(.accent)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(.rect)
            }
            .navigationLinkIndicatorVisibility(.hidden)
        } header: {
            Text("History")
        }
        .task {
            await library.refreshHistory()
            if library.history.count < 3 && library.canLoadMoreHistory {
                await library.loadMoreHistory()
            }
        }
    }
}

struct HistoryFullView: View {
    @Environment(LibraryStore.self) private var library

    var body: some View {
        let videos = library.history
        let tracks = library.musicHistory
        VideoGridView(
            videos: videos,
            musicItems: tracks,
            musicRoute: .history,
            hasMoreMusic: library.canLoadMoreHistory,
            loadMoreShorts: library.canLoadMoreHistory ? { await library.loadMoreHistory() } : nil,
            onReachEnd: {
                Task { await library.loadMoreHistory() }
            },
            onRefresh: {
                await library.refreshHistory()
            },
            loadState: library.historyState,
            emptyTitle: "No History",
            emptySystemImage: "clock.arrow.circlepath",
            emptyDescription: "Videos you watch appear here."
        )
        .navigationDestination(for: MusicShelfRoute.self) { route in
            MusicShelfGrid(route: route)
        }
        .platformTopBar("History") {
            RefreshButton { await library.refreshHistory() }
        }
        .contentMargins(.top, 5)
        .task { await library.refreshHistory() }
        // A shorts-heavy first page can leave the vertical list empty. Keep paging
        // until non-Shorts surface (or the stream ends) so the grid fills too.
        .task(id: library.historyNextPageToken) {
            if !videos.contains(where: { !$0.isShort }) && library.canLoadMoreHistory {
                await library.loadMoreHistory()
            }
        }
    }
}
