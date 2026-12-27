import Foundation
@preconcurrency import JavaScriptCore
import OSLog

/// Runs YouTube's current player transformations inside JavaScriptCore.
///
/// The helper is yt-dlp/ejs's solver bundled with meriyah and astring, supplied
/// by `YouTubeSolverScriptStore`. Rebuild it with `Tools/solver`.
nonisolated final class YouTubeSignatureSolver {
    enum SolverError: LocalizedError {
        case contextCreationFailed
        case evaluationFailed
        case resultConversionFailed
        case decodingFailed(Error)
        case challengeFailed(type: String, message: String)

        var errorDescription: String? {
            switch self {
            case .contextCreationFailed:
                "Could not create the JavaScript signing context."
            case .evaluationFailed:
                "The YouTube signing script could not be evaluated."
            case .resultConversionFailed:
                "The YouTube signing result was invalid."
            case .decodingFailed(let error):
                "The YouTube signing result could not be decoded: \(error.localizedDescription)"
            case .challengeFailed(let type, let message):
                "The YouTube \(type) challenge failed: \(message)"
            }
        }
    }

    struct SolveRequest {
        let nInputs: [String]
        let signatureInputs: [String]
    }

    struct SolveResponse {
        let nValues: [String: String]
        let signatureValues: [String: String]
    }

    private struct Request: Encodable {
        let type: RequestType
        let challenges: [String]

        enum RequestType: String, Encodable {
            case n
            case signature = "sig"
        }
    }

    private struct Input: Encodable {
        let type: PlayerType
        let player: String?
        let preprocessedPlayer: String?
        let requests: [Request]
        let outputPreprocessed: Bool

        enum CodingKeys: String, CodingKey {
            case type
            case player
            case preprocessedPlayer = "preprocessed_player"
            case requests
            case outputPreprocessed = "output_preprocessed"
        }

        enum PlayerType: String, Encodable {
            case player
            case preprocessedPlayer = "preprocessed_player"
        }
    }

    private struct Response: Decodable {
        struct Item: Decodable {
            let type: ItemType
            let data: [String: String]?
            let error: String?

            enum ItemType: String, Decodable {
                case result
                case error
            }
        }

        let responses: [Item]
        let preprocessedPlayer: String?

        enum CodingKeys: String, CodingKey {
            case responses
            case preprocessedPlayer = "preprocessed_player"
        }
    }

    private static let logger = Logger(
        subsystem: "com.SilverMarcs.SwiftTube",
        category: "YouTubeSignatureSolver"
    )

    /// The player source to solve against. Preprocessing the raw player
    /// parses all of YouTube's ~3 MB base.js inside JavaScriptCore and takes
    /// seconds; a preprocessed player from an earlier run solves in a fraction
    /// of that.
    enum Player {
        case raw(String)
        case preprocessed(String)
    }

    private let context: JSContext
    private let playerJavaScript: String?
    /// Available after the first successful solve, for callers to persist.
    private(set) var preprocessedPlayer: String? {
        didSet { exposePreprocessedPlayer() }
    }

    init(player: Player, helperScript: String) throws {
        switch player {
        case .raw(let javaScript):
            playerJavaScript = javaScript
            preprocessedPlayer = nil
        case .preprocessed(let preprocessed):
            playerJavaScript = nil
            preprocessedPlayer = preprocessed
        }
        guard let context = JSContext(virtualMachine: JSVirtualMachine()) else {
            throw SolverError.contextCreationFailed
        }
        self.context = context
        context.exceptionHandler = { _, exception in
            Self.logger.error("JavaScript signing error: \(exception?.toString() ?? "unknown", privacy: .public)")
        }

        context.evaluateScript(
            #"""
            globalThis.XMLHttpRequest = { prototype: {} };
            globalThis.URL = class URL {
                constructor(url) {
                    this.href = url;
                    const match = url.match(/^(https?:)\/\/([^/:]+)(:(\d+))?(\/[^?#]*)?(\?[^#]*)?(#.*)?$/);
                    this.protocol = match ? match[1] : '';
                    this.hostname = match ? match[2] : '';
                    this.port = match && match[4] ? match[4] : '';
                    this.pathname = match && match[5] ? match[5] : '/';
                    this.search = match && match[6] ? match[6] : '';
                    this.hash = match && match[7] ? match[7] : '';
                }
            };
            globalThis.navigator = {
                userAgent: 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36'
            };
            const window = Object.assign(Object.create(null), globalThis);
            window.location = new URL("https://www.youtube.com/watch?v=cathode");
            const document = {};
            let self = globalThis;
            """#
        )

        context.evaluateScript(helperScript)
        exposePreprocessedPlayer()
    }

    /// Hands the preprocessed player to JavaScript once, as the same string
    /// object every solve. Re-sending it through JSON each time made the helper
    /// re-parse and recompile all ~4 MB of it per video; reusing one string
    /// lets JavaScriptCore reuse the compiled code.
    private func exposePreprocessedPlayer() {
        guard let preprocessedPlayer else { return }
        context.setObject(preprocessedPlayer, forKeyedSubscript: "cathodePreprocessedPlayer" as NSString)
    }

    func solve(_ request: SolveRequest) throws -> SolveResponse {
        let requests = [
            Request(type: .n, challenges: request.nInputs),
            Request(type: .signature, challenges: request.signatureInputs),
        ]
        let input: Input
        if preprocessedPlayer != nil {
            // `evaluate` attaches `cathodePreprocessedPlayer` in JavaScript.
            input = Input(
                type: .preprocessedPlayer,
                player: nil,
                preprocessedPlayer: nil,
                requests: requests,
                outputPreprocessed: false
            )
        } else if let playerJavaScript {
            input = Input(
                type: .player,
                player: playerJavaScript,
                preprocessedPlayer: nil,
                requests: requests,
                outputPreprocessed: true
            )
        } else {
            throw SolverError.evaluationFailed
        }

        let response = try evaluate(input)
        if preprocessedPlayer == nil {
            preprocessedPlayer = response.preprocessedPlayer
        }

        var nValues: [String: String] = [:]
        var signatureValues: [String: String] = [:]
        for (request, item) in zip(requests, response.responses) {
            switch item.type {
            case .error:
                throw SolverError.challengeFailed(
                    type: request.type.rawValue,
                    message: item.error ?? "unknown error"
                )
            case .result:
                guard let values = item.data else { continue }
                switch request.type {
                case .n:
                    nValues.merge(values) { _, new in new }
                case .signature:
                    signatureValues.merge(values) { _, new in new }
                }
            }
        }
        return SolveResponse(nValues: nValues, signatureValues: signatureValues)
    }

    private func evaluate(_ input: Input) throws -> Response {
        let json = String(decoding: try JSONEncoder().encode(input), as: UTF8.self)
        context.setObject(json, forKeyedSubscript: "cathodeSigningInput" as NSString)
        guard let result = context.evaluateScript(
            """
            (() => {
                const input = JSON.parse(cathodeSigningInput);
                if (input.type === "preprocessed_player") {
                    input.preprocessed_player = cathodePreprocessedPlayer;
                }
                return JSON.stringify(jsc(input));
            })()
            """
        ) else {
            throw SolverError.evaluationFailed
        }
        guard let output = result.toString() else {
            throw SolverError.resultConversionFailed
        }
        do {
            return try JSONDecoder().decode(Response.self, from: Data(output.utf8))
        } catch {
            Self.logger.error("Invalid signing response: \(output, privacy: .private(mask: .hash))")
            throw SolverError.decodingFailed(error)
        }
    }
}
