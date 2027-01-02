import Foundation
import Observation

@MainActor
@Observable
final class MusicFeed {
    private(set) var sessionID: UUID?
    private(set) var shelves: [MusicShelf] = []
    private(set) var nextPage: String?
    private(set) var failed = false
    private var loadTask: Task<Void, Never>?

    func load(sessionID: UUID, refresh: Bool = false) async {
        if self.sessionID != sessionID {
            loadTask?.cancel()
            loadTask = nil
            self.sessionID = sessionID
            shelves = []
            nextPage = nil
        }
        guard refresh || shelves.isEmpty else { return }
        if let loadTask {
            await loadTask.value
            return
        }

        // Let a first load finish even if the tab disappears mid-request.
        failed = false
        let task = Task {
            defer { if self.sessionID == sessionID { loadTask = nil } }
            do {
                let page = try await YouTubeMusicAPI.shared.home()
                try Task.checkCancellation()
                shelves = page.shelves
                nextPage = page.continuation
            } catch {
                if !Task.isCancelled { failed = shelves.isEmpty }
            }
        }
        loadTask = task
        await task.value
    }

    func loadMore(_ token: String) async throws {
        guard nextPage == token else { return }
        let firstShelf = shelves.first?.id
        let page = try await YouTubeMusicAPI.shared.home(continuation: token)
        try Task.checkCancellation()
        guard nextPage == token, shelves.first?.id == firstShelf else { return }
        shelves.append(contentsOf: page.shelves)
        nextPage = page.continuation == token ? nil : page.continuation
    }

    func loadMore(in shelf: MusicShelf, token: String) async throws {
        let more = try await InnerTubeAPI.shared.moreMusicItems(title: shelf.title, continuation: token)
        try Task.checkCancellation()
        guard let index = shelves.firstIndex(where: { $0.id == shelf.id }),
              shelves[index].continuation == token else { return }
        var ids = Set(shelves[index].items.map(\.id))
        shelves[index].items += more.items.filter { ids.insert($0.id).inserted }
        shelves[index].continuation = more.continuation == token ? nil : more.continuation
    }
}
