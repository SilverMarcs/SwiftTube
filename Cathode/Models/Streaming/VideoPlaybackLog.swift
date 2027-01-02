import AVFoundation
import Foundation
import os

/// One in-memory timeline per video. Only record app-defined labels, numbers
/// and known codes. URLs, response bodies and NSError text can contain secrets.
nonisolated final class VideoPlaybackLog: Sendable {
    @TaskLocal static var current: VideoPlaybackLog?
    @TaskLocal static var track: String?

    private struct State: Sendable {
        var events: [String] = []
        var omitted = 0
        var pending: [UUID: (String, Int)] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let start = ProcessInfo.processInfo.systemUptime
    private var elapsed: Int { Int((ProcessInfo.processInfo.systemUptime - start) * 1000) }

    func record(_ message: String) {
        state.withLock { state in
            // Retain startup even if hundreds of segments have since played.
            if state.events.count >= 120 {
                state.events.remove(at: 36)
                state.omitted += 1
            }
            state.events.append("+\(elapsed)ms \(message)")
        }
    }

    static func data(_ label: String, session: URLSession, request: URLRequest) async throws -> (Data, URLResponse) {
        guard let log = current else { return try await session.data(for: request) }
        let name = (track.map { $0 + " " } ?? "") + label
        let id = UUID()
        let began = log.elapsed
        log.state.withLock { $0.pending[id] = (name, began) }
        defer { log.state.withLock { $0.pending[id] = nil } }
        do {
            let result = try await session.data(for: request)
            let status = (result.1 as? HTTPURLResponse)?.statusCode ?? 0
            log.record("\(name) HTTP \(status) \(result.0.count)B in \(log.elapsed - began)ms")
            return result
        } catch {
            let outcome = Task.isCancelled ? "cancelled" : "failed \(code(error))"
            log.record("\(name) \(outcome) in \(log.elapsed - began)ms")
            throw error
        }
    }

    static func code(_ error: Error) -> String {
        let e = error as NSError
        let known = [NSURLErrorDomain, AVFoundationErrorDomain, NSOSStatusErrorDomain, NSCocoaErrorDomain]
        let domain = known.contains(e.domain) ? e.domain : "other"
        return "\(domain)/\(e.code)"
    }

    static func seconds(_ value: Double) -> String {
        value.isFinite ? String(format: "%.2f", value) : "?"
    }

    @MainActor static func snapshot(_ player: AVPlayer, item: AVPlayerItem) -> String {
        let time = item.currentTime()
        let ranges = item.loadedTimeRanges.map(\.timeRangeValue)
        let end = ranges.first { $0.containsTime(time) }?.end.seconds ?? time.seconds
        let status: String
        switch player.timeControlStatus {
        case .paused: status = "paused"
        case .playing: status = "playing"
        case .waitingToPlayAtSpecifiedRate:
            status = "waiting " + (player.reasonForWaitingToPlay?.rawValue ?? "unknown")
        @unknown default: status = "unknown"
        }
        return "\(status) rate=\(player.rate) at=\(seconds(time.seconds))/\(seconds(item.duration.seconds))s"
            + " buffered=\(seconds(end - time.seconds))s empty=\(item.isPlaybackBufferEmpty) keepUp=\(item.isPlaybackLikelyToKeepUp)"
    }

    @MainActor static func metrics(_ item: AVPlayerItem) -> String {
        var lines: [String] = []
        if let event = item.accessLog()?.events.last {
            lines.append("AV requests=\(event.numberOfMediaRequests) stalls=\(event.numberOfStalls)"
                + " dropped=\(event.numberOfDroppedVideoFrames) bytes=\(event.numberOfBytesTransferred)"
                + " observed=\(seconds(event.observedBitrate / 1000))kbps indicated=\(seconds(event.indicatedBitrate / 1000))kbps")
        }
        if let error = item.error as NSError? {
            lines.append("AV error " + code(error))
            if let cause = error.userInfo[NSUnderlyingErrorKey] as? NSError {
                lines.append("Underlying " + code(cause))
            }
        }
        if let errors = item.errorLog()?.events, !errors.isEmpty {
            lines.append("AV error statuses " + errors.suffix(5).map { String($0.errorStatusCode) }.joined(separator: ","))
        }
        return lines.joined(separator: "\n")
    }

    func report() -> String {
        let snapshot = state.withLock { $0 }
        var events = snapshot.events
        if snapshot.omitted > 0 { events.insert("… \(snapshot.omitted) older events omitted …", at: 36) }
        let now = elapsed
        for (label, began) in snapshot.pending.values.sorted(by: { $0.1 < $1.1 }) {
            events.append("PENDING \(label) for \(now - began)ms")
        }
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        return "Cathode \(version) (\(build)) | \(os) | video +\(now)ms\n" + events.joined(separator: "\n")
    }
}
