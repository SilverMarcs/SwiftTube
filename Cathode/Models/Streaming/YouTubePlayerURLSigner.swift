import CryptoKit
import Foundation

actor YouTubePlayerURLSigner {
    static let shared = YouTubePlayerURLSigner()

    struct Challenge: Sendable {
        let url: URL
        let signature: String?
        let signatureParameter: String?

        init(url: URL, signature: String? = nil, signatureParameter: String? = nil) {
            self.url = url
            self.signature = signature
            self.signatureParameter = signatureParameter
        }
    }

    enum SigningError: LocalizedError {
        case invalidPlayerResponse
        case missingSolution

        var errorDescription: String? {
            switch self {
            case .invalidPlayerResponse:
                "YouTube returned an invalid player script."
            case .missingSolution:
                "YouTube did not return a valid URL transformation."
            }
        }
    }

    private let session: URLSession
    private let scripts: YouTubeSolverScriptStore
    private var cachedPlayer: (url: URL, javaScript: String)?
    private var cachedSolver: (playerURL: URL, scriptVersion: Int, solver: YouTubeSignatureSolver)?
    private var failedSolvers: Set<String> = []

    init(
        session: URLSession = YouTubeMediaTransport.session,
        scripts: YouTubeSolverScriptStore = .shared
    ) {
        self.session = session
        self.scripts = scripts
    }

    func resolve(
        _ challenges: [Challenge],
        playerJavaScriptURL: URL
    ) async throws -> [URL] {
        let nInputs = challenges.compactMap { Self.nChallenge(in: $0.url) }
        let signatureInputs = challenges.compactMap(\.signature)
        guard !nInputs.isEmpty || !signatureInputs.isEmpty else {
            return challenges.map(\.url)
        }
        let response = try await solve(
            .init(nInputs: Array(Set(nInputs)), signatureInputs: Array(Set(signatureInputs))),
            playerJavaScriptURL: playerJavaScriptURL
        )

        return try challenges.map { challenge in
            guard var components = URLComponents(
                url: challenge.url,
                resolvingAgainstBaseURL: false
            ) else {
                throw SigningError.invalidPlayerResponse
            }
            var queryItems = components.queryItems ?? []
            if let initialN = Self.nChallenge(in: challenge.url) {
                guard let solvedN = response.nValues[initialN], !solvedN.isEmpty else {
                    throw SigningError.missingSolution
                }
                if let nIndex = queryItems.firstIndex(where: { $0.name == "n" }) {
                    queryItems[nIndex].value = solvedN
                } else {
                    components.path = components.path.replacing(
                        "/n/\(initialN)",
                        with: "/n/\(solvedN)"
                    )
                }
            }
            if let signature = challenge.signature {
                guard let solvedSignature = response.signatureValues[signature],
                      !solvedSignature.isEmpty
                else {
                    throw SigningError.missingSolution
                }
                let parameter = challenge.signatureParameter ?? "signature"
                queryItems.removeAll { $0.name == parameter }
                queryItems.append(URLQueryItem(name: parameter, value: solvedSignature))
            }
            components.queryItems = queryItems
            guard let url = components.url else {
                throw SigningError.invalidPlayerResponse
            }
            return url
        }
    }

    private static func nChallenge(in url: URL) -> String? {
        if let queryValue = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?
            .first(where: { $0.name == "n" })?
            .value {
            return queryValue
        }
        let pathComponents = url.pathComponents
        guard let nIndex = pathComponents.firstIndex(of: "n"),
              pathComponents.indices.contains(pathComponents.index(after: nIndex))
        else { return nil }
        return pathComponents[pathComponents.index(after: nIndex)]
    }

    /// Tries the newest helper first, then the bundled one, then whatever the
    /// solver host has published since, so a broken player only blocks
    /// playback until a fixed helper is uploaded.
    private func solve(
        _ request: YouTubeSignatureSolver.SolveRequest,
        playerJavaScriptURL: URL
    ) async throws -> YouTubeSignatureSolver.SolveResponse {
        await scripts.refreshIfStale()
        var lastError: Error = SigningError.missingSolution
        for attempt in 0..<2 {
            if attempt == 1 { await scripts.refreshNow() }
            for script in try await scripts.candidates()
            where !failedSolvers.contains(Self.solverKey(playerJavaScriptURL, script)) {
                do {
                    return try await solve(request, playerJavaScriptURL: playerJavaScriptURL, script: script)
                } catch let error where failedSolvers.contains(Self.solverKey(playerJavaScriptURL, script)) {
                    // Only solver failures move on to the next script; a failed
                    // player download propagates as before.
                    lastError = error
                }
            }
        }
        throw lastError
    }

    /// Preprocessing the raw ~3 MB player takes seconds in JavaScriptCore, so
    /// the preprocessed result is saved per player and helper version. Later
    /// launches skip both the player download and the preprocessing.
    private func solve(
        _ request: YouTubeSignatureSolver.SolveRequest,
        playerJavaScriptURL: URL,
        script: YouTubeSolverScriptStore.Script
    ) async throws -> YouTubeSignatureSolver.SolveResponse {
        if let response = try solveWithCachedOrSavedPlayer(request, playerJavaScriptURL, script) {
            return response
        }

        let playerJavaScript = try await playerJavaScript(for: playerJavaScriptURL)
        // Another solve may have preprocessed this player while the download
        // was suspended; reuse it rather than preprocessing again.
        if let response = try solveWithCachedOrSavedPlayer(request, playerJavaScriptURL, script) {
            return response
        }
        let savedFile = Self.preprocessedPlayerFile(playerJavaScriptURL, script)
        return try markingFailure(playerJavaScriptURL, script) {
            let solver = try YouTubeSignatureSolver(player: .raw(playerJavaScript), helperScript: script.source)
            let response = try Self.verified(solver.solve(request), for: request)
            cachedSolver = (playerJavaScriptURL, script.version, solver)
            if let preprocessed = solver.preprocessedPlayer {
                Self.savePreprocessedPlayer(preprocessed, to: savedFile)
            }
            return response
        }
    }

    /// Solves with the in-memory solver or the saved preprocessed player for
    /// this player and helper, or returns nil when neither is available.
    private func solveWithCachedOrSavedPlayer(
        _ request: YouTubeSignatureSolver.SolveRequest,
        _ playerJavaScriptURL: URL,
        _ script: YouTubeSolverScriptStore.Script
    ) throws -> YouTubeSignatureSolver.SolveResponse? {
        if let cachedSolver, cachedSolver.playerURL == playerJavaScriptURL,
           cachedSolver.scriptVersion == script.version {
            return try markingFailure(playerJavaScriptURL, script) {
                try Self.verified(cachedSolver.solver.solve(request), for: request)
            }
        }

        let savedFile = Self.preprocessedPlayerFile(playerJavaScriptURL, script)
        if let saved = try? String(contentsOf: savedFile, encoding: .utf8) {
            if let solver = try? YouTubeSignatureSolver(player: .preprocessed(saved), helperScript: script.source),
               let response = try? Self.verified(solver.solve(request), for: request) {
                cachedSolver = (playerJavaScriptURL, script.version, solver)
                return response
            }
            try? FileManager.default.removeItem(at: savedFile)
        }
        return nil
    }

    private func markingFailure<T>(
        _ playerJavaScriptURL: URL,
        _ script: YouTubeSolverScriptStore.Script,
        _ body: () throws -> T
    ) throws -> T {
        do {
            return try body()
        } catch {
            print("Solver script \(script.version) failed for \(playerJavaScriptURL.path()): \(error)")
            failedSolvers.insert(Self.solverKey(playerJavaScriptURL, script))
            throw error
        }
    }

    private static func verified(
        _ response: YouTubeSignatureSolver.SolveResponse,
        for request: YouTubeSignatureSolver.SolveRequest
    ) throws -> YouTubeSignatureSolver.SolveResponse {
        let solvedN = request.nInputs.allSatisfy { input in
            response.nValues[input].map { !$0.isEmpty && $0 != input } ?? false
        }
        let solvedSignatures = request.signatureInputs.allSatisfy {
            response.signatureValues[$0]?.isEmpty == false
        }
        guard solvedN, solvedSignatures else { throw SigningError.missingSolution }
        return response
    }

    private static let preprocessedPlayerDirectory = FileManager.default
        .urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appending(path: "YouTubePreprocessedPlayer", directoryHint: .isDirectory)

    private static func preprocessedPlayerFile(
        _ playerJavaScriptURL: URL,
        _ script: YouTubeSolverScriptStore.Script
    ) -> URL {
        // The helper's contents are part of the key: an edited helper whose
        // version wasn't bumped must not reuse the old preprocessed output.
        let key = solverKey(playerJavaScriptURL, script) + "#" + script.source
        let name = SHA256.hash(data: Data(key.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        return preprocessedPlayerDirectory.appending(path: "\(name).js")
    }

    /// Keeps only the newest player, about 4 MB.
    private static func savePreprocessedPlayer(_ preprocessed: String, to file: URL) {
        let fileManager = FileManager.default
        do {
            try fileManager.createDirectory(at: preprocessedPlayerDirectory, withIntermediateDirectories: true)
            try Data(preprocessed.utf8).write(to: file, options: .atomic)
            for other in try fileManager.contentsOfDirectory(at: preprocessedPlayerDirectory, includingPropertiesForKeys: nil)
            where other.lastPathComponent != file.lastPathComponent {
                try? fileManager.removeItem(at: other)
            }
        } catch {
            print("Could not save preprocessed player: \(error)")
        }
    }

    private static func solverKey(_ playerJavaScriptURL: URL, _ script: YouTubeSolverScriptStore.Script) -> String {
        "\(playerJavaScriptURL.absoluteString)#\(script.version)"
    }

    private func playerJavaScript(for playerJavaScriptURL: URL) async throws -> String {
        if let cachedPlayer, cachedPlayer.url == playerJavaScriptURL {
            return cachedPlayer.javaScript
        }
        var request = URLRequest(url: playerJavaScriptURL)
        request.httpShouldHandleCookies = false
        let (data, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse,
              (200..<300).contains(httpResponse.statusCode),
              let javaScript = String(data: data, encoding: .utf8),
              !javaScript.isEmpty
        else {
            throw SigningError.invalidPlayerResponse
        }
        cachedPlayer = (playerJavaScriptURL, javaScript)
        return javaScript
    }
}
