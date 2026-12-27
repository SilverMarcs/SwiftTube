import Foundation
import Network

// MARK: - InnerTubeAPI
//
// Implements a subset of YouTube's unofficial InnerTube API.
//
// References:
//   https://github.com/LuanRT/YouTube.js/blob/main/src/core/clients/Web.ts
//   https://github.com/TeamNewPipe/NewPipeExtractor

public actor InnerTubeAPI {

    /// Shared singleton — used as the foundation facade by Cathode.
    /// Token observation pushes the latest OAuth bearer in via `setAuthToken`
    /// from `YTTVAuthManager`.
    public static let shared = InnerTubeAPI()

    // MARK: - Configuration

    let session: URLSession
    var visitorData: String?
    var authToken: String?

    // MARK: - Network path monitoring
    //
    // Resets `visitorData` when the network path changes (VPN connect/disconnect,
    // WiFi switch, cellular handover). A fresh visitorData is issued on the next
    // browse request and is tied to the new IP context, avoiding UNPLAYABLE responses
    // caused by session/IP mismatch after a network transition.
    nonisolated private let pathMonitor = NWPathMonitor()
    private var lastPathStatus: NWPath.Status? = nil

    // MARK: - WEB /next cache
    //
    // Related videos (signed out) and comments both read the same WEB `/next`
    // response. One request per video serves both, and the first comments page
    // is kept so reopening comments doesn't refetch. See InnerTubeAPI+Social.
    var webNextCache: [String: WebNextCacheEntry] = [:]
    /// Comments tokens from signed-in TV `/next` (related videos), so comments
    /// skip the WEB `/next`. Same lifetime and pruning as `webNextCache`.
    var tvCommentsTokens: [String: TVCommentsEntry] = [:]

    /// The web client context used to fetch home/search/channel feeds.
    let webClientContext: [String: Any] = [
        "client": [
            "hl": "en",
            "gl": "US",
            "clientName": InnerTubeClients.Web.name,
            "clientVersion": InnerTubeClients.Web.version,
        ]
    ]

    /// The TVHTML5 client context required for all authenticated InnerTube requests
    /// (subscriptions, history, playlists, personalised home).
    /// The OAuth token issued by the TV device-code flow is bound to this client.
    /// The WEB client on www.youtube.com rejects Bearer tokens and returns 400.
    let tvClientContext: [String: Any] = [
        "client": [
            "hl": "en",
            "gl": "US",
            "clientName": InnerTubeClients.TV.name,
            "clientVersion": InnerTubeClients.TV.version,
        ]
    ]

    let baseURL = URL(string: "https://www.youtube.com/youtubei/v1")!
    let playerBaseURL = URL(string: "https://youtubei.googleapis.com/youtubei/v1")!
    // Public InnerTube API key embedded in YouTube's own web client JS — not a developer secret.
    // nosec: false positive — this key is published by Google in youtube.com/s/player JS.
    // Used only for unauthenticated requests.
    let apiKey = InnerTubeClients.apiKey

    /// Request timeout for all InnerTube API calls. 30 s fails fast on
    /// slow/throttled youtubei.googleapis.com requests, which hung for minutes
    /// at the OS default, while tolerating slow cellular connections.
    static let requestTimeoutInterval: TimeInterval = 30

    public init() {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = Self.requestTimeoutInterval
        config.timeoutIntervalForResource = 60
        config.waitsForConnectivity = true
        // Native API calls are either anonymous or carry explicit OAuth/cookie
        // headers. Never let WebKit sign-in cookies leak into unrelated player
        // extraction requests through the shared cookie store.
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        self.session = URLSession(configuration: config)
        // Start observing network path changes so visitorData is cleared on network transitions.
        // Callbacks arrive on pathMonitor's private queue; actor re-entry via Task is safe.
        pathMonitor.pathUpdateHandler = { [weak self] path in
            Task { await self?.handlePathUpdate(path) }
        }
        pathMonitor.start(queue: .global(qos: .background))
    }

    // MARK: - Private: Network path handler

    private func handlePathUpdate(_ path: NWPath) {
        // Only reset visitorData when transitioning between satisfied states
        // (e.g. VPN connect, WiFi switch). Ignore transient unsatisfied -> satisfied
        // on first start by comparing to the previously recorded status.
        let prev = lastPathStatus
        lastPathStatus = path.status
        guard path.status == .satisfied, prev == .satisfied else { return }
        visitorData = nil
    }

    // MARK: - Auth

    public func setAuthToken(_ token: String?) {
        self.authToken = token
    }
}
