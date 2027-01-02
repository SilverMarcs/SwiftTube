import Foundation
import Observation

@MainActor @Observable
final class MusicRadio {
    let title: String
    private(set) var current: MusicItem
    private(set) var upcoming: [MusicItem]
    private(set) var history: [MusicItem] = []
    private(set) var isLoading = false
    private(set) var failed = false

    private let playlistID: String?
    private var seed: MusicItem
    private var continuation: String?
    private var needsInitialPage = true
    private var pendingAdvance = false
    let sessionID = YTTVAuthManager.shared.sessionID
    @ObservationIgnored private var request: Task<Void, Never>?
    let engine: MusicPlaybackEngine

    init(seed: MusicItem, engine: MusicPlaybackEngine? = nil) {
        self.engine = engine ?? MusicPlaybackEngine()
        self.seed = seed
        title = seed.isPlaylist ? seed.title : seed.title + " Radio"
        playlistID = seed.isPlaylist ? seed.id : nil
        current = seed
        upcoming = []
    }

    func matches(_ item: MusicItem) -> Bool {
        item.isPlaylist ? playlistID == item.id : current.id == item.id
    }

    func stop() {
        request?.cancel()
        engine.stop()
    }

    func advance(to index: Int = 0, automatic: Bool = false) {
        guard upcoming.indices.contains(index) else {
            pendingAdvance = true
            refill()
            return
        }
        history.append(current)
        history.append(contentsOf: upcoming.prefix(index))
        history = Array(history.suffix(100))
        current = upcoming[index]
        upcoming.removeFirst(index + 1)
        play(automatic: automatic)
    }

    func previous() {
        guard let previous = history.popLast() else { return }
        upcoming.insert(current, at: 0)
        current = previous
        play()
    }

    func play(automatic: Bool = false) {
        pendingAdvance = false
        // A mix supplies artwork immediately, but its ID is not a playable video.
        engine.play(self, automatic: automatic)
        refill()
    }

    private func append(_ page: MusicPage) {
        var seen = Set((history + [current] + upcoming).map(\.id))
        upcoming += page.tracks.filter { seen.insert($0.id).inserted }
        continuation = page.continuation
    }

    func refill() {
        guard upcoming.count <= 5, !isLoading else { return }
        isLoading = true
        failed = false
        request = Task { [weak self] in
            guard let self else { return }
            defer { isLoading = false }
            do {
                // A page may contain only songs already played. Follow fresh
                // tokens while waiting to advance, but bound duplicate pages.
                var visited = Set<String>()
                for _ in 0..<3 {
                    if let continuation {
                        visited.insert(continuation)
                    } else if !needsInitialPage {
                        seed = upcoming.last ?? current
                    }
                    let page = try await YouTubeMusicAPI.shared.queue(seed, continuation: continuation)
                    try Task.checkCancellation()
                    guard sessionID == YTTVAuthManager.shared.sessionID else { return }
                    if current.isPlaylist {
                        guard let first = page.tracks.first else { failed = true; return }
                        current = first
                        engine.play(self, automatic: true)
                    }
                    append(page)
                    needsInitialPage = false
                    if let continuation, visited.contains(continuation) { self.continuation = nil }
                    if !upcoming.isEmpty {
                        if pendingAdvance { advance(automatic: true) } else { engine.prepareNext() }
                        return
                    }
                    if !pendingAdvance || continuation == nil { break }
                }
                failed = pendingAdvance
            } catch {
                if !Task.isCancelled {
                    continuation = nil
                    failed = true
                }
            }
        }
    }
}
