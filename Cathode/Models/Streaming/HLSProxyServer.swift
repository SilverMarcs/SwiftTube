import Foundation
import Network

/// Tiny localhost HTTP server serving namespaced synthesized HLS playlists
/// and authorized fragmented-MP4 byte ranges.
///
/// The listener socket does NOT survive app suspension — the system defuncts
/// it, sometimes without ever delivering a `.failed` state update (Apple's
/// guidance: don't keep listeners across suspension; a dead NWListener can't
/// be restarted, only replaced). That killed every post-resume playback until
/// app relaunch (2026-07 "new videos stop loading after a while" bug), so
/// `start(on:)` is re-callable — it builds a fresh listener, preferentially on
/// the previous port so installed AVPlayer items remain valid — and
/// `healthCheck()` proves the socket actually accepts connections.
///
/// Direct media URLs can reject AVFoundation's requests even when the same
/// range succeeds through Cathode's isolated media transport. Relaying ranges
/// here keeps the client headers and range semantics consistent.
nonisolated final class HLSProxyServer: @unchecked Sendable {
    /// Access is confined to the listener's serial queue. A reference type is
    /// used so the sendable state callback never captures mutable stack state.
    private final class ListenerStartState: @unchecked Sendable {
        var didResumeContinuation = false
        var timeoutTask: Task<Void, Never>?
    }

    private struct Registration: Sendable {
        let playlists: HLSPlaylists
        var session: URLSession
        // AVPlayer requests the complete WebVTT file again on seeks.
        // Keep only the last selected track for the lifetime of this lease.
        var lastSubtitle: (url: URL, data: Data)?
    }

    private enum MediaProxyError: Error {
        case invalidResponse
        case rejected(Int)
    }

    private static let maximumMediaAttempts = 3
    private static let listenerStartTimeout: Duration = .seconds(5)

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "hls-proxy")
    private var registrations: [String: Registration] = [:]
    private var alive = false
    private(set) var boundPort: UInt16 = 0

    /// Registers an immutable manifest set and returns a lease that removes it
    /// when its owning player goes away. Each resolution gets unique paths so
    /// resolving a Short or another window cannot overwrite an active player.
    func register(_ playlists: HLSPlaylists, session: URLSession) -> HLSManifestLease? {
        let namespace = UUID().uuidString.lowercased()
        let basePath = "/streams/\(namespace)"
        let port = queue.sync { boundPort }
        guard port != 0 else { return nil }

        guard let url = URL(string: "http://127.0.0.1:\(port)\(basePath)/master.m3u8") else { return nil }
        queue.sync {
            registrations[basePath] = Registration(playlists: playlists, session: session)
        }
        return HLSManifestLease(url: url) { [weak self] in
            self?.removeRegistration(at: basePath)
        }
    }

    private func removeRegistration(at basePath: String) {
        queue.async { [weak self] in
            self?.registrations.removeValue(forKey: basePath)?.session.invalidateAndCancel()
        }
    }

    /// (Re)creates the listener. Any previous listener is cancelled and
    /// replaced; configured manifests survive the swap. Rebinding the previous
    /// port preserves every URL already installed in an AVPlayer item.
    func start(on preferredPort: UInt16? = nil) async throws {
        let requestedPort: NWEndpoint.Port
        if let preferredPort,
           let exactPort = NWEndpoint.Port(rawValue: preferredPort) {
            requestedPort = exactPort
        } else {
            requestedPort = .any
        }

        let fresh = try NWListener(using: .tcp, on: requestedPort)
        fresh.newConnectionHandler = { [weak self] conn in self?.handle(conn) }
        let (old, previousPort): (NWListener?, UInt16) = queue.sync {
            let previous = listener
            listener = fresh
            alive = false
            return (previous, boundPort)
        }
        old?.cancel()
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let startState = ListenerStartState()
            // Network normally reports ready/waiting/failed promptly, but a
            // listener restarted around suspension can remain in setup with no
            // terminal callback. Without a deadline, HLSManifestService keeps
            // that start task forever and every later video waits behind it
            // until process relaunch. Timing out lets the existing bounded
            // same-port retries and fresh-port fallback continue.
            startState.timeoutTask = Task { [weak self, weak fresh] in
                do {
                    try await Task.sleep(for: Self.listenerStartTimeout)
                } catch {
                    return
                }
                guard let self, let fresh else { return }
                self.queue.async {
                    guard self.listener === fresh,
                          !startState.didResumeContinuation
                    else { return }
                    startState.didResumeContinuation = true
                    startState.timeoutTask = nil
                    self.alive = false
                    fresh.cancel()
                    cont.resume(throwing: URLError(.timedOut))
                }
            }
            fresh.stateUpdateHandler = { [weak self] state in
                // Ignore callbacks from a listener that start() has already
                // replaced — a late .cancelled from the old one must not
                // clobber `alive` for the new one.
                guard let self, self.listener === fresh else { return }
                switch state {
                case .ready:
                    self.alive = true
                    if !startState.didResumeContinuation, let port = fresh.port?.rawValue {
                        startState.timeoutTask?.cancel()
                        startState.timeoutTask = nil
                        self.boundPort = port
                        if previousPort != 0, previousPort == port {
                            self.refreshRegistrationTransports()
                        }
                        startState.didResumeContinuation = true
                        cont.resume()
                    }
                case .failed(let err):
                    self.alive = false
                    if !startState.didResumeContinuation {
                        startState.timeoutTask?.cancel()
                        startState.timeoutTask = nil
                        startState.didResumeContinuation = true
                        cont.resume(throwing: err)
                    }
                case .waiting(let err):
                    self.alive = false
                    if !startState.didResumeContinuation {
                        startState.timeoutTask?.cancel()
                        startState.timeoutTask = nil
                        startState.didResumeContinuation = true
                        cont.resume(throwing: err)
                    }
                case .cancelled:
                    self.alive = false
                    if !startState.didResumeContinuation {
                        startState.timeoutTask?.cancel()
                        startState.timeoutTask = nil
                        startState.didResumeContinuation = true
                        cont.resume(throwing: CancellationError())
                    }
                default: break
                }
            }
            fresh.start(queue: queue)
        }
    }

    /// URLSession connection pools may be stale after suspension even when the
    /// signed upstream URLs remain fresh. Replace them without changing any
    /// registered path or manifest URL.
    private func refreshRegistrationTransports() {
        for path in registrations.keys {
            registrations[path]?.session.invalidateAndCancel()
            registrations[path]?.session = YouTubeMediaTransport.makePlaybackSession()
        }
    }

    /// Round-trips a real HTTP request through the listener. State callbacks
    /// alone can't be trusted here: a suspended app's socket can be defuncted
    /// with no `.failed` delivery, leaving `alive` stale-true.
    func healthCheck(matching localURL: URL? = nil) async -> Bool {
        let (isAlive, port) = queue.sync { (alive, boundPort) }
        guard isAlive, port != 0 else { return false }
        if let localURL,
           (localURL.host != "127.0.0.1" || localURL.port != Int(port)) {
            return false
        }
        guard let url = URL(string: "http://127.0.0.1:\(port)/health") else { return false }
        var req = URLRequest(url: url)
        // Never satisfy from URLCache — a cached response would fake health.
        req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        req.timeoutInterval = 1
        guard let (_, response) = try? await URLSession.shared.data(for: req) else { return false }
        return response is HTTPURLResponse
    }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: queue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, _, _ in
            guard let self, let data, let request = String(data: data, encoding: .utf8) else {
                conn.cancel(); return
            }
            let firstLine = request.components(separatedBy: "\r\n").first ?? ""
            let parts = firstLine.split(separator: " ")
            guard parts.count >= 2 else { conn.cancel(); return }
            self.respond(conn, target: String(parts[1]))
        }
    }

    private func respond(_ conn: NWConnection, target: String) {
        guard let components = URLComponents(string: "http://127.0.0.1\(target)"),
              let path = components.url else {
            sendResponse(conn, status: "400 Bad Request", contentType: nil, body: Data())
            return
        }
        if path.path == "/health" {
            sendResponse(conn, status: "200 OK", contentType: nil, body: Data())
            return
        }
        let basePath = path.deletingLastPathComponent().path
        guard let registration = registrations[basePath] else {
            sendResponse(conn, status: "404 Not Found", contentType: nil, body: Data())
            return
        }
        let session = registration.session
        switch registration.playlists.resources[path.lastPathComponent] {
        case .playlist(let body):
            sendPlaylist(conn, body)
        case .media(let source):
            guard let range = Self.mediaRange(from: components) else {
                sendResponse(conn, status: "400 Bad Request", contentType: nil, body: Data())
                return
            }
            proxyMedia(conn, source: source, session: session, range: range)
        case .subtitle(let url):
            if let cached = registration.lastSubtitle, cached.url == url {
                sendResponse(conn, status: "200 OK", contentType: "text/vtt", body: cached.data)
            } else {
                proxySubtitle(conn, url: url, basePath: basePath, session: session)
            }
        case .alternateAudioPlaylist(let stream, let filename):
            proxyAudioPlaylist(conn, stream: stream, filename: filename, session: session)
        case nil:
            sendResponse(conn, status: "404 Not Found", contentType: nil, body: Data())
        }
    }

    private func sendPlaylist(_ conn: NWConnection, _ body: String) {
        sendResponse(conn, status: "200 OK", contentType: "application/vnd.apple.mpegurl", body: Data(body.utf8))
    }

    private func proxyAudioPlaylist(_ conn: NWConnection, stream: YouTubeStream, filename: String, session: URLSession) {
        Task {
            do {
                let info = try await stream.prepareForPlayback(using: session)
                sendPlaylist(conn, HLSPlaylists.mediaPlaylist(filename: filename, info: info))
            } catch {
                sendResponse(conn, status: "502 Bad Gateway", contentType: nil, body: Data())
            }
        }
    }

    private func proxySubtitle(_ conn: NWConnection, url: URL, basePath: String, session: URLSession) {
        Task {
            do {
                var request = URLRequest(url: url)
                request.setValue(InnerTubeClients.VisionOS.userAgent, forHTTPHeaderField: "User-Agent")
                let (data, response) = try await session.data(for: request)
                guard (response as? HTTPURLResponse)?.statusCode == 200,
                      data.starts(with: "WEBVTT".utf8) else { throw MediaProxyError.invalidResponse }
                queue.async {
                    self.registrations[basePath]?.lastSubtitle = (url, data)
                }
                sendResponse(conn, status: "200 OK", contentType: "text/vtt", body: data)
            } catch {
                sendResponse(conn, status: "502 Bad Gateway", contentType: nil, body: Data())
            }
        }
    }

    private static func mediaRange(from components: URLComponents) -> String? {
        let queryItems = components.queryItems ?? []
        guard let startValue = queryItems.first(where: { $0.name == "start" })?.value,
              let lengthValue = queryItems.first(where: { $0.name == "length" })?.value,
              let start = Int64(startValue),
              let length = Int64(lengthValue),
              start >= 0,
              length > 0,
              start <= Int64.max - length
        else { return nil }
        return "bytes=\(start)-\(start + length - 1)"
    }

    private func proxyMedia(
        _ conn: NWConnection,
        source: YouTubeStream,
        session: URLSession,
        range: String
    ) {
        Task { [weak self] in
            guard let self else {
                conn.cancel()
                return
            }

            do {
                let (data, contentType) = try await fetchMedia(source: source, session: session, range: range)
                sendResponse(
                    conn,
                    status: "200 OK",
                    contentType: contentType,
                    body: data
                )
            } catch {
                print("HLS media proxy failed after retries for \(range): \(error)")
                sendResponse(
                    conn,
                    status: "502 Bad Gateway",
                    contentType: nil,
                    body: Data()
                )
            }
        }
    }

    private func fetchMedia(
        source: YouTubeStream,
        session: URLSession,
        range: String
    ) async throws -> (Data, String) {
        var lastError: Error = MediaProxyError.invalidResponse

        for attempt in 0..<Self.maximumMediaAttempts {
            do {
                var request = URLRequest(url: source.url)
                request.httpShouldHandleCookies = false
                request.setValue(range, forHTTPHeaderField: "Range")
                request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
                for (header, value) in source.requestHeaders {
                    request.setValue(value, forHTTPHeaderField: header)
                }

                let transport = attempt == 0
                    ? session
                    : YouTubeMediaTransport.makePlaybackSession()
                defer {
                    if attempt > 0 {
                        transport.invalidateAndCancel()
                    }
                }
                let (data, response) = try await transport.data(for: request)
                guard let http = response as? HTTPURLResponse else {
                    throw MediaProxyError.invalidResponse
                }
                guard http.statusCode == 206 else {
                    throw MediaProxyError.rejected(http.statusCode)
                }
                return (
                    data,
                    http.value(forHTTPHeaderField: "Content-Type") ?? "video/mp4"
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                if attempt + 1 < Self.maximumMediaAttempts {
                    try await Task.sleep(for: .milliseconds(150 * (attempt + 1)))
                }
            }
        }

        throw lastError
    }

    private func sendResponse(
        _ conn: NWConnection,
        status: String,
        contentType: String?,
        body: Data
    ) {
        var header = "HTTP/1.1 \(status)\r\n"
        if let contentType {
            header += "Content-Type: \(contentType)\r\n"
        }
        header += "Content-Length: \(body.count)\r\n"
        header += "Accept-Ranges: bytes\r\n"
        header += "Access-Control-Allow-Origin: *\r\n"
        header += "Connection: close\r\n\r\n"
        var response = Data(header.utf8)
        response.append(body)
        conn.send(content: response, completion: .contentProcessed { _ in conn.cancel() })
    }
}
