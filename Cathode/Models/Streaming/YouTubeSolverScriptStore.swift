import CryptoKit
import Foundation

/// Supplies the yt-dlp/ejs helper that solves YouTube's n/sig challenges.
///
/// YouTube ships player changes that break the solver several times a year.
/// A newer helper published to the solver host replaces the bundled one
/// without an App Store release, but only if it carries a valid signature.
actor YouTubeSolverScriptStore {
    struct Script: Sendable, Equatable {
        let version: Int
        let source: String
    }

    private struct Manifest: Decodable {
        let version: Int
        let script: String
        let sha256: String
        let signature: String
    }

    static let shared = YouTubeSolverScriptStore()

    static let bundledVersion = 2026112501
    private static let manifestURL = URL(string: "https://cathode-solver.zabirraihan.workers.dev/manifest.json")!
    private static let publicKey = Data(base64Encoded: "T8zk+dQNoh89ymKihFUdfFbPV5YRczQKIHLzOCkkZtA=")!
    private static let refreshInterval: TimeInterval = 6 * 60 * 60
    private static let lastCheckKey = "solverScriptLastCheck"

    private let session: URLSession
    private let directory: URL
    private var bundled: Script?
    private var downloaded: Script?
    private var loadedDownloaded = false
    private var refreshTask: Task<Script?, Never>?

    init(session: URLSession = YouTubeMediaTransport.session) {
        self.session = session
        directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appending(path: "YouTubePlayerSolver", directoryHint: .isDirectory)
    }

    /// Newest first; callers fall back to later entries when one fails.
    func candidates() throws -> [Script] {
        let bundled = try bundledScript()
        guard let downloaded = downloadedScript(), downloaded.version > bundled.version else {
            return [bundled]
        }
        return [downloaded, bundled]
    }

    func refreshIfStale() {
        let lastCheck = UserDefaults.standard.double(forKey: Self.lastCheckKey)
        guard Date().timeIntervalSince1970 - lastCheck > Self.refreshInterval else { return }
        _ = startRefresh()
    }

    /// Returns a script newer than every candidate tried, if the host has one.
    func refreshNow() async -> Script? {
        await startRefresh().value
    }

    private func startRefresh() -> Task<Script?, Never> {
        if let refreshTask { return refreshTask }
        let task = Task { await fetchNewerScript() }
        refreshTask = task
        Task {
            _ = await task.value
            refreshTask = nil
        }
        return task
    }

    private func fetchNewerScript() async -> Script? {
        do {
            let (manifestData, _) = try await fetch(Self.manifestURL)
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.lastCheckKey)
            let manifest = try JSONDecoder().decode(Manifest.self, from: manifestData)
            let current = max(try bundledScript().version, downloadedScript()?.version ?? 0)
            guard manifest.version > current else { return nil }

            guard let scriptURL = URL(string: manifest.script, relativeTo: Self.manifestURL) else { return nil }
            let (data, _) = try await fetch(scriptURL)
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard digest == manifest.sha256,
                  let signature = Data(base64Encoded: manifest.signature),
                  try Curve25519.Signing.PublicKey(rawRepresentation: Self.publicKey)
                    .isValidSignature(signature, for: Self.signedMessage(version: manifest.version, sha256: digest)),
                  let source = String(data: data, encoding: .utf8)
            else {
                print("Solver script \(manifest.version) failed verification")
                return nil
            }

            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: scriptFile(version: manifest.version), options: .atomic)
            for file in (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
            where file.lastPathComponent != scriptFile(version: manifest.version).lastPathComponent {
                try? FileManager.default.removeItem(at: file)
            }
            let script = Script(version: manifest.version, source: source)
            downloaded = script
            print("Solver script updated to \(manifest.version)")
            return script
        } catch {
            print("Solver script refresh failed: \(error)")
            return nil
        }
    }

    static func signedMessage(version: Int, sha256: String) -> Data {
        Data("cathode-solver\n\(version)\n\(sha256)".utf8)
    }

    private func fetch(_ url: URL) async throws -> (Data, URLResponse) {
        var request = URLRequest(url: url)
        request.httpShouldHandleCookies = false
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return (data, response)
    }

    private func bundledScript() throws -> Script {
        if let bundled { return bundled }
        guard let url = Bundle.main.url(forResource: "yt_ejs_helper", withExtension: "js") else {
            throw CocoaError(.fileNoSuchFile)
        }
        let script = Script(version: Self.bundledVersion, source: try String(contentsOf: url, encoding: .utf8))
        bundled = script
        return script
    }

    /// Only files that passed verification are ever written to the cache.
    private func downloadedScript() -> Script? {
        if loadedDownloaded { return downloaded }
        loadedDownloaded = true
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        downloaded = files
            .compactMap { file -> Script? in
                guard let version = Int(file.deletingPathExtension().lastPathComponent),
                      let source = try? String(contentsOf: file, encoding: .utf8)
                else { return nil }
                return Script(version: version, source: source)
            }
            .max { $0.version < $1.version }
        return downloaded
    }

    private func scriptFile(version: Int) -> URL {
        directory.appending(path: "\(version).js")
    }
}
