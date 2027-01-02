import SwiftUI

struct VideoGridView: View {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(YTTVAuthManager.self) private var ytAuth

    let videos: [Video]
    var showChannelLinkInContextMenu: Bool = true
    var showsBookmarkIcon: Bool = true
    var isGuestAllowed: Bool = false
    var musicItems: [MusicItem] = []
    var musicRoute: MusicShelfRoute?
    var hasMoreMusic = false
    var loadMoreShorts: (() async -> Void)?
    /// When `true` (default), any Shorts in `videos` are pulled into a horizontal
    /// rail on top and the vertical grid shows only non-Shorts. Turn off where the
    /// order is meaningful (e.g. the Up Next queue).
    var extractsShorts: Bool = true
    /// Called when the user reaches the last card. Wire this to a paginator
    /// (e.g. `VideoLoader.loadMoreInShelf`) for infinite scroll.
    var onReachEnd: (() -> Void)? = nil
    /// Called by pull-to-refresh and the toolbar refresh button. When `nil`,
    /// neither affordance is shown.
    var onRefresh: (() async -> Void)? = nil
    /// Decides what an empty grid shows: a spinner, the empty message or an error.
    var loadState: ContentLoadState = .loading
    var emptyTitle: String = "No Videos"
    var emptySystemImage: String = "play.rectangle"
    var emptyDescription: String? = nil

    /// Keep the standard tvOS grid outside the mixed Search and History feeds.
    private var shortsExtractionEnabled: Bool {
        #if os(tvOS)
        extractsShorts && musicRoute != nil
        #else
        extractsShorts
        #endif
    }

    private var shorts: [Video] {
        shortsExtractionEnabled ? videos.filter(\.isShort) : []
    }

    /// The videos shown in the vertical grid/list — everything not pulled into the
    /// Shorts rail.
    private var mainVideos: [Video] {
        shortsExtractionEnabled ? videos.filter { !$0.isShort } : videos
    }

    private var usesGridLayout: Bool {
        #if os(tvOS)
        true
        #else
        horizontalSizeClass == .regular
        #endif
    }

    private var gridColumns: [GridItem] {
        #if os(tvOS)
        [GridItem(.adaptive(minimum: 420, maximum: 560), spacing: gridSpacing, alignment: .top)]
        #else
        [GridItem(.adaptive(minimum: 240, maximum: 420), spacing: gridSpacing, alignment: .top)]
        #endif
    }

    private var gridSpacing: CGFloat {
        #if os(tvOS)
        30
        #else
        10
        #endif
    }

    @ViewBuilder
    private func shelves(_ shorts: [Video]) -> some View {
        if !shorts.isEmpty {
            if musicRoute != nil && shorts.count > 6 {
                ShelfPreview(items: shorts, destination: ShortsGridRoute(), label: "See more Shorts",
                             size: CGSize(width: 120, height: 120 * 16 / 9), radius: 12) {
                    ShortRailCard(video: $0)
                }
                .padding(.bottom, 20)
            } else {
                ShortsRail(shorts: shorts, onReachEnd: onReachEnd)
            }
        }
        if let musicRoute, !musicItems.isEmpty {
            ShelfPreview(items: musicItems, destination: musicRoute, label: "See more music",
                         size: CGSize(width: 154, height: 154), radius: 7, hasMore: hasMoreMusic) {
                MusicCard(item: $0)
            }
            .padding(.bottom, 20)
        }
    }

    var body: some View {
        // Filter once per body: each cell's `.task` compares against the last id,
        // and re-filtering there made a full scroll quadratic.
        let shorts = self.shorts
        let mainVideos = self.mainVideos
        let lastMainId = mainVideos.last?.id
        Group {
            if usesGridLayout {
                ScrollView {
                    LazyVStack(spacing: gridSpacing) {
                        shelves(shorts)
                        LazyVGrid(columns: gridColumns, spacing: gridSpacing) {
                            ForEach(mainVideos) { video in
                                VideoCard(video: video, showChannelLink: showChannelLinkInContextMenu, showsBookmarkIcon: showsBookmarkIcon)
                                    .task {
                                        if video.id == lastMainId { onReachEnd?() }
                                    }
                            }
                        }
                        .scenePadding(.horizontal)
                    }
                    .scenePadding(.bottom)
                }
                #if os(macOS)
                .contentMargins(.top, 10)
                #endif
                .modifier(RefreshableModifier(onRefresh: onRefresh))
            } else {
                List {
                    shelves(shorts)
                        .listRowInsets(EdgeInsets())
                        #if !os(tvOS)
                        .listRowSeparator(.hidden)
                        #endif
                        .navigationLinkIndicatorVisibility(.hidden)
                    ForEach(mainVideos) { video in
                        VideoCard(video: video, showChannelLink: showChannelLinkInContextMenu, showsBookmarkIcon: showsBookmarkIcon)
                            #if !os(tvOS)
                            .listRowSeparator(.hidden)
                            #endif
                            .listRowInsets(.vertical, 5)
                            .listRowInsets(.horizontal, 10)
                            .task {
                                if video.id == lastMainId { onReachEnd?() }
                            }
                    }
                }
                .listStyle(.plain)
                .modifier(RefreshableModifier(onRefresh: onRefresh))
            }
        }
        .navigationDestination(for: ShortsGridRoute.self) { _ in
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: 12)], spacing: 16) {
                    ForEach(shorts) { video in
                        ShortRailCard(video: video, width: nil)
                    }
                    if let loadMoreShorts {
                        FilteredPageButton(lastID: shorts.last?.id, loadPage: loadMoreShorts)
                    }
                }
                .scenePadding()
            }
            .platformTopBar("Shorts", titleDisplayMode: .inline)
        }
        .overlay {
            if videos.isEmpty && musicItems.isEmpty {
                if !isGuestAllowed && !ytAuth.isSignedIn {
                    ContentUnavailableView(
                        "Sign in to YouTube",
                        systemImage: "person.crop.circle.badge.exclamationmark",
                        description: Text("Sign in from Library → Settings to load your feed.")
                    )
                    #if os(tvOS)
                    .focusable(true)
                    #endif
                } else {
                    emptyOrLoadingView
                        #if os(tvOS)
                        .focusable(true)
                        #endif
                }
            }
        }
        #if os(tvOS)
        .focusSection()
        #endif
    }

    @ViewBuilder
    private var emptyOrLoadingView: some View {
        switch loadState {
        case .loading:
            UniversalProgressView()
        case .loaded:
            ContentUnavailableView(
                emptyTitle,
                systemImage: emptySystemImage,
                description: emptyDescription.map { Text($0) }
            )
        case .failed(let message):
            ContentUnavailableView {
                Label("Couldn't Load Videos", systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                if let onRefresh {
                    Button("Try Again") { Task { await onRefresh() } }
                }
            }
        }
    }
}

/// A mixed page can contain no matches. Offer another page explicitly
/// in that case instead of automatically walking the entire result set.
struct FilteredPageButton: View {
    let lastID: String?
    let loadPage: () async -> Void
    @State private var loading = false

    var body: some View {
        Button("Load More") { Task { await load() } }
            .opacity(loading ? 0 : 1)
            .disabled(loading)
            .overlay { if loading { ProgressView() } }
            .task(id: lastID) { await load() }
    }

    private func load() async {
        guard !loading else { return }
        loading = true
        await loadPage()
        loading = false
    }
}

private struct ShortsGridRoute: Hashable {}

private struct RefreshableModifier: ViewModifier {
    let onRefresh: (() async -> Void)?

    func body(content: Content) -> some View {
        #if os(tvOS)
        content
        #else
        if let onRefresh {
            content.refreshable { await onRefresh() }
        } else {
            content
        }
        #endif
    }
}
