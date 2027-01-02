import SwiftUI
import SwiftMediaViewer

struct MusicArtwork: View {
    @Environment(\.displayScale) private var displayScale
    let item: MusicItem
    let size: CGFloat
    var isPlayerCover = false
    var cornerRadius: CGFloat?

    var body: some View {
        let source = isPlayerCover ? item.artwork : item.cardArtwork(pixelWidth: size * displayScale)
        let preview = source ?? item.video.thumbnailURL
        let cover = isPlayerCover ? item.playerArtwork : nil
        CachedAsyncImage(url: preview, targetSize: isPlayerCover && cover == preview ? 1600 : 800)
            .aspectRatio(contentMode: .fill)
            .frame(width: size, height: size)
            .overlay {
                if let cover, cover != preview {
                    CachedAsyncImage(url: cover, targetSize: 1600) { Color.clear }
                        .aspectRatio(contentMode: .fill)
                        .id(cover)
                }
            }
            .background(.quaternary)
            .clipShape(.rect(cornerRadius: cornerRadius ?? min(16, size * 0.13)))
    }
}

struct MusicRow: View {
    let item: MusicItem

    var body: some View {
        HStack(spacing: 12) {
            MusicArtwork(item: item, size: 54)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.title).font(.headline)
                Text(item.artist).font(.subheadline).foregroundStyle(.secondary)
            }
            .lineLimit(1)
            Spacer()
        }
        .contentShape(Rectangle())
    }
}

struct MusicQueuePlaceholder: View {
    var body: some View {
        ForEach(0..<5, id: \.self) { _ in
            HStack(spacing: 12) {
                RoundedRectangle(cornerRadius: 6).frame(width: 48, height: 48)
                VStack(alignment: .leading, spacing: 7) {
                    Capsule().frame(maxWidth: 156, maxHeight: 12)
                    Capsule().frame(maxWidth: 104, maxHeight: 10)
                }
                Spacer()
            }
            .foregroundStyle(.quaternary)
            .accessibilityHidden(true)
        }
    }
}

struct MusicView: View {
    @Environment(VideoLoader.self) private var loader
    @Environment(YTTVAuthManager.self) private var auth
    private var feed: MusicFeed { loader.music }
    private var currentSession: Bool { feed.sessionID == auth.sessionID }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 25) {
                if currentSession {
                    ForEach(feed.shelves) { shelf in
                        MusicShelfRow(shelf: shelf)
                    }
                    if let token = feed.nextPage {
                        MusicContinuation(token: token) { try await feed.loadMore(token) }
                            .frame(maxWidth: .infinity)
                    }
                }
            }
            .scenePadding(.bottom)
        }
        .overlay {
            if !currentSession || (feed.shelves.isEmpty && !feed.failed) {
                UniversalProgressView()
            } else if feed.failed {
                ContentUnavailableView {
                    Label("Couldn’t Load Music", systemImage: "music.note")
                } actions: {
                    Button("Retry") { Task { await refresh() } }
                }
            }
        }
        .navigationDestination(for: MusicShelfRoute.self) { route in
            MusicShelfGrid(route: route)
        }
        .platformTopBar("Music") {
            RefreshButton { await refresh() }
        }
        .iosSettingsToolbarItem()
        .task(id: auth.sessionID) { await feed.load(sessionID: auth.sessionID) }
        #if !os(tvOS)
        .refreshable { await refresh() }
        #endif
    }

    private func refresh() async {
        await feed.load(sessionID: auth.sessionID, refresh: true)
    }
}

enum MusicShelfRoute: Hashable {
    case feed(MusicShelf.ID)
    case songs
    case history
}

private struct MusicShelfRow: View {
    let shelf: MusicShelf

    private var destination: MusicShelfRoute? {
        guard shelf.items.count > 2 || shelf.continuation != nil else { return nil }
        return .feed(shelf.id)
    }

    var body: some View {
        SectionContainer {
            HorizontalShelf(spacing: 12) {
                ForEach(shelf.items) { item in
                    MusicCard(item: item).frame(width: 154)
                }
                if let token = shelf.continuation {
                    MusicShelfContinuation(shelf: shelf, token: token)
                        .frame(width: 130, height: 154)
                }
                #if os(tvOS)
                if let destination {
                    NavigationLink(value: destination) {
                        SeeAllCard().frame(width: 154, height: 154)
                    }
                    .buttonStyle(.card)
                }
                #endif
            }
        } header: {
            ShelfTitle(title: shelf.title, destination: destination)
        }
    }
}

struct MusicShelfGrid: View {
    @Environment(VideoLoader.self) private var loader
    @Environment(YTTVAuthManager.self) private var auth
    @Environment(LibraryStore.self) private var library
    @Environment(\.dismiss) private var dismiss
    let route: MusicShelfRoute
    var songs: [MusicItem] = []

    private var shelf: MusicShelf? {
        switch route {
        case .feed(let id):
            guard loader.music.sessionID == auth.sessionID else { return nil }
            return loader.music.shelves.first { $0.id == id }
        case .songs:
            return MusicShelf(title: "Songs", items: songs)
        case .history:
            return MusicShelf(title: "Music", items: library.musicHistory)
        }
    }

    var body: some View {
        let shelf = self.shelf
        ScrollView {
            if let shelf {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: 12, alignment: .top)], spacing: 14) {
                    ForEach(shelf.items) { item in
                        MusicCard(item: item)
                    }
                    if route == .history, library.canLoadMoreHistory {
                        FilteredPageButton(lastID: shelf.items.last?.id) {
                            await library.loadMoreHistory(forMusic: true)
                        }
                        .padding(.vertical)
                    } else if let token = shelf.continuation {
                        MusicShelfContinuation(shelf: shelf, token: token)
                            .padding(.vertical)
                    }
                }
            }
        }
        .contentMargins(.horizontal, 20, for: .scrollContent)
        .contentMargins(.vertical, 8, for: .scrollContent)
        .platformTopBar(shelf?.title ?? "Music", titleDisplayMode: .inline)
        .onChange(of: shelf == nil) { if shelf == nil { dismiss() } }
    }
}

private struct MusicButton<Content: View>: View {
    @Environment(VideoManager.self) private var manager
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif
    let item: MusicItem
    @ViewBuilder var content: () -> Content

    var body: some View {
        Button {
            manager.startRadio(item)
            #if os(macOS)
            openWindow(id: "media-player")
            #endif
        } label: {
            content()
        }
        .adaptiveCardButtonStyle()
    }
}

struct MusicCard: View {
    let item: MusicItem

    var body: some View {
        MusicButton(item: item) {
            VStack(alignment: .leading, spacing: 7) {
                Color.clear.aspectRatio(1, contentMode: .fit)
                    .overlay {
                        GeometryReader { proxy in
                            MusicArtwork(item: item, size: proxy.size.width, cornerRadius: 7)
                                .overlay {
                                    RoundedRectangle(cornerRadius: 7)
                                        .strokeBorder(.primary.opacity(0.14), lineWidth: 0.5)
                                }
                        }
                    }
                VStack(alignment: .leading, spacing: 0) {
                    Text(item.title).fontWeight(.medium)
                    if !item.artist.isEmpty {
                        Text(item.artist).foregroundStyle(.secondary)
                    }
                }
                .font(.footnote)
            }
            .lineLimit(1)
        }
    }
}

private struct MusicShelfContinuation: View {
    @Environment(VideoLoader.self) private var loader
    let shelf: MusicShelf
    let token: String

    var body: some View {
        MusicContinuation(token: token) {
            try await loader.music.loadMore(in: shelf, token: token)
        }
    }
}

/// Fetch a page only when the end of its scroll view comes into view.
private struct MusicContinuation: View {
    let token: String
    let load: () async throws -> Void
    @State private var failed = false
    @State private var retry = 0

    var body: some View {
        Group {
            if failed {
                Button("Retry") { retry += 1 }
            } else {
                ProgressView()
            }
        }
        .task(id: retry) {
            failed = false
            do { try await load() }
            catch { if !Task.isCancelled { failed = true } }
        }
        .id(token)
    }
}
