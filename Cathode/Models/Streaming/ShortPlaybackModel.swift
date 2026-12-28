import Foundation
import Observation

@MainActor
@Observable
final class ShortPlaybackModel {
    private(set) var source: PlaybackSource?
    private(set) var isResolving = false
    private(set) var error: String?

    @ObservationIgnored private let resolver: StreamResolver
    private var loadID = UUID()

    init(resolver: StreamResolver = .shared) {
        self.resolver = resolver
    }

    func resolveIfNeeded(videoID: String) async {
        guard source == nil, !isResolving else { return }
        await resolve(videoID: videoID)
    }

    func retry(videoID: String) async {
        guard !isResolving else { return }
        source = nil
        await resolve(videoID: videoID)
    }

    func playerFailed(_ message: String, source failedSource: PlaybackSource, videoID: String) async {
        guard source?.url == failedSource.url, !isResolving else { return }
        source = nil
        error = message
    }

    private func resolve(videoID: String) async {
        let id = UUID()
        loadID = id
        isResolving = true
        error = nil
        defer { if loadID == id { isResolving = false } }

        do {
            let result = try await resolver.resolvePlaybackSource(videoID: videoID)
            guard !Task.isCancelled, loadID == id else { return }
            source = result
        } catch {
            guard !Task.isCancelled, loadID == id else { return }
            self.error = error.localizedDescription
        }
    }
}
