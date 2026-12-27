//
//  VideoLoader.swift
//  Cathode
//
//  Loads the Home recommendation shelves and the Shorts feed from InnerTube.
//

import SwiftUI

@MainActor
@Observable
final class VideoLoader {

    private(set) var shortVideos: [Video] = []
    private(set) var recommendations: [Video] = []
    private(set) var recommendationRows: [VideoGroup] = []
    private var recommendationPageToken: String?
    private var recommendationGeneration = UUID()
    private var isLoadingMoreRecommendations = false
    private var shelvesLoadingMore: Set<VideoGroup.ID> = []

    /// Re-entry guard so the overlapping cold-launch / tab-appear triggers
    /// coalesce into a single fetch instead of reloading the whole feed twice.
    private var isLoadingRecommendations = false

    /// Continuation token for the next page of the Shorts feed (reel_watch_sequence).
    private var shortsPageToken: String?
    /// The in-flight initial Shorts fetch, so the cold-launch prefetch and the
    /// Shorts-tab-appear trigger coalesce onto one request: the tab awaits the
    /// launch prefetch instead of racing it (which flashed an empty state).
    private var shortsLoadTask: Task<Void, Never>?
    private var isLoadingMoreShorts = false

    /// Loads the TV Shorts feed; `loadMoreShorts()` pages the rest of the sequence.
    func loadShorts() async {
        if let existing = shortsLoadTask {
            await existing.value
            return
        }
        let task = Task {
            do {
                let group = try await InnerTubeAPI.shared.fetchShorts()
                self.shortVideos = group.videos.removingDuplicates()
                self.shortsPageToken = group.nextPageToken
            } catch {
                print("Error loading shorts: \(error)")
            }
        }
        shortsLoadTask = task
        await task.value
        shortsLoadTask = nil
    }

    var hasMoreShorts: Bool { shortsPageToken != nil }

    func loadMoreShorts() async {
        do {
            try await fetchMoreShorts()
        } catch {
            print("Error loading more shorts: \(error)")
        }
    }

    /// Appends the next page and bubbles up transient failures to the feed.
    func fetchMoreShorts() async throws {
        if let existing = shortsLoadTask { await existing.value }
        guard let token = shortsPageToken, !isLoadingMoreShorts else { return }
        isLoadingMoreShorts = true
        defer { isLoadingMoreShorts = false }

        let group = try await InnerTubeAPI.shared.fetchShortsMore(continuationToken: token)
        shortsPageToken = group.nextPageToken == token ? nil : group.nextPageToken
        var existing = Set(shortVideos.map(\.id))
        shortVideos.append(contentsOf: group.videos.filter { existing.insert($0.id).inserted })
    }

    func loadRecommendationsIfNeeded() async {
        guard recommendationRows.isEmpty else { return }
        await loadRecommendations()
    }

    /// TV Home supplies titled shelves, with separate page and shelf continuations.
    func loadRecommendations() async {
        guard YTTVAuthManager.shared.isSignedIn, !isLoadingRecommendations else { return }
        isLoadingRecommendations = true
        recommendationGeneration = UUID()
        let generation = recommendationGeneration
        isLoadingMoreRecommendations = false
        defer {
            if generation == recommendationGeneration { isLoadingRecommendations = false }
        }
        async let webVideos = try? InnerTubeAPI.shared.fetchWebHomeVideos()
        do {
            let page = try await InnerTubeAPI.shared.fetchHomePage()
            try Task.checkCancellation()
            guard generation == recommendationGeneration else { return }
            recommendationRows = cleanedShelves(page.shelves)
            recommendationPageToken = page.nextPageToken
            updateFlatRecommendations()
            // Rows are live; don't block paging while WEB Home is still loading.
            isLoadingRecommendations = false
            LibraryStore.shared.learnChannels(from: await webVideos ?? [])
        } catch {
            print("Error loading recommendations: \(error)")
        }
    }

    func loadMoreRecommendations() async {
        guard !isLoadingRecommendations, !isLoadingMoreRecommendations,
              let token = recommendationPageToken, !token.isEmpty else { return }
        let generation = recommendationGeneration
        isLoadingMoreRecommendations = true
        defer {
            if generation == recommendationGeneration { isLoadingMoreRecommendations = false }
        }
        do {
            let page = try await InnerTubeAPI.shared.fetchHomePage(continuationToken: token)
            try Task.checkCancellation()
            // A refresh replaces the feed; discard pages from the previous feed.
            guard generation == recommendationGeneration else { return }
            recommendationRows.append(contentsOf: cleanedShelves(page.shelves))
            recommendationPageToken = page.nextPageToken == token ? nil : page.nextPageToken
            updateFlatRecommendations()
        } catch {
            print("Error loading more recommendations: \(error)")
        }
    }

    func loadMoreInShelf(_ shelfID: VideoGroup.ID) async {
        guard !isLoadingRecommendations, !shelvesLoadingMore.contains(shelfID),
              let shelf = recommendationRows.first(where: { $0.id == shelfID }),
              let token = shelf.nextPageToken, !token.isEmpty else { return }
        shelvesLoadingMore.insert(shelfID)
        defer { shelvesLoadingMore.remove(shelfID) }
        do {
            let group = try await InnerTubeAPI.shared.fetchHomeShelfContinuation(continuationToken: token)
            try Task.checkCancellation()
            guard let index = recommendationRows.firstIndex(where: { $0.id == shelfID }) else { return }
            let regular = regularVideos(group.videos)
            recommendationRows[index].videos = (recommendationRows[index].videos + regular).removingDuplicates()
            recommendationRows[index].nextPageToken = group.nextPageToken == token ? nil : group.nextPageToken
            updateFlatRecommendations()
        } catch {
            print("Error loading shelf: \(error)")
        }
    }

    private func cleanedShelves(_ shelves: [VideoGroup]) -> [VideoGroup] {
        shelves.compactMap { shelf in
            let regular = regularVideos(shelf.videos)
            guard !regular.isEmpty else { return nil }
            var result = shelf
            result.videos = regular.removingDuplicates()
            return result
        }
    }

    private func updateFlatRecommendations() {
        recommendations = recommendationRows.flatMap(\.videos).removingDuplicates()
        TopShelfCache.save(videos: recommendations)
    }

    func clearRecommendations() {
        recommendationGeneration = UUID()
        recommendationRows = []
        recommendations = []
        recommendationPageToken = nil
        isLoadingRecommendations = false
        isLoadingMoreRecommendations = false
    }

    func getMostRecentHistoryVideo() -> Video? {
        // Prefer the most recent regular video; fall back to the most recent
        // item (a Short) only when the loaded history page carries no regular
        // videos. `regularVideos` preserves order, so `.first` is newest.
        let history = LibraryStore.shared.history
        return regularVideos(history).first ?? history.first
    }

    /// Drops Shorts, including untagged videos of 60 seconds or less.
    private func regularVideos(_ all: [Video]) -> [Video] {
        all.filter { !$0.isShort && !($0.duration.map { $0 > 0 && $0 <= 60 } ?? false) }
    }
}
