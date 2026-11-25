import Foundation

actor YouTubePlayerURLSigner {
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
        case unsupportedPlatform
        case invalidPlayerResponse
        case missingSolution

        var errorDescription: String? {
            switch self {
            case .unsupportedPlatform:
                "YouTube URL signing is unavailable on this platform."
            case .invalidPlayerResponse:
                "YouTube returned an invalid player script."
            case .missingSolution:
                "YouTube did not return a valid URL transformation."
            }
        }
    }

    private let session: URLSession
    private let scripts: YouTubeSolverScriptStore
#if canImport(JavaScriptCore)
    private var cachedPlayer: (url: URL, javaScript: String)?
    private var cachedSolver: (playerURL: URL, scriptVersion: Int, solver: YouTubeSignatureSolver)?
    private var failedSolvers: Set<String> = []
#endif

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
#if canImport(JavaScriptCore)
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
#else
        throw SigningError.unsupportedPlatform
#endif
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

#if canImport(JavaScriptCore)
    /// Tries the newest helper first, then the bundled one, then whatever the
    /// solver host has published since, so a broken player only blocks
    /// playback until a fixed helper is uploaded.
    private func solve(
        _ request: YouTubeSignatureSolver.SolveRequest,
        playerJavaScriptURL: URL
    ) async throws -> YouTubeSignatureSolver.SolveResponse {
        await scripts.refreshIfStale()
        let playerJavaScript = try await playerJavaScript(for: playerJavaScriptURL)
        var lastError: Error = SigningError.missingSolution
        for script in try await scripts.candidates()
        where !failedSolvers.contains(Self.solverKey(playerJavaScriptURL, script)) {
            do {
                return try solve(request, playerJavaScriptURL: playerJavaScriptURL,
                                 playerJavaScript: playerJavaScript, script: script)
            } catch {
                lastError = error
            }
        }
        if let script = await scripts.refreshNow() {
            return try solve(request, playerJavaScriptURL: playerJavaScriptURL,
                             playerJavaScript: playerJavaScript, script: script)
        }
        throw lastError
    }

    private func solve(
        _ request: YouTubeSignatureSolver.SolveRequest,
        playerJavaScriptURL: URL,
        playerJavaScript: String,
        script: YouTubeSolverScriptStore.Script
    ) throws -> YouTubeSignatureSolver.SolveResponse {
        do {
            let solver: YouTubeSignatureSolver
            if let cachedSolver, cachedSolver.playerURL == playerJavaScriptURL,
               cachedSolver.scriptVersion == script.version {
                solver = cachedSolver.solver
            } else {
                solver = try YouTubeSignatureSolver(playerJavaScript: playerJavaScript, helperScript: script.source)
            }
            let response = try solver.solve(request)
            let solvedN = request.nInputs.allSatisfy { input in
                response.nValues[input].map { !$0.isEmpty && $0 != input } ?? false
            }
            let solvedSignatures = request.signatureInputs.allSatisfy {
                response.signatureValues[$0]?.isEmpty == false
            }
            guard solvedN, solvedSignatures else { throw SigningError.missingSolution }
            cachedSolver = (playerJavaScriptURL, script.version, solver)
            return response
        } catch {
            print("Solver script \(script.version) failed for \(playerJavaScriptURL.path()): \(error)")
            failedSolvers.insert(Self.solverKey(playerJavaScriptURL, script))
            throw error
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
#endif
}
