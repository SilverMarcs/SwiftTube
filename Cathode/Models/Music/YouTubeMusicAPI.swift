import Foundation

actor YouTubeMusicAPI {
    static let shared = YouTubeMusicAPI()
    nonisolated static let origin = "https://music.youtube.com"
    private let version = "1.20260101.01.00"
    private var visitor: String?
    private let session = URLSession(configuration: .ephemeral)

    func home(continuation: String? = nil) async throws -> MusicHomePage {
        if await YTTVAuthManager.shared.isSignedIn {
            return try await InnerTubeAPI.shared.musicHome(continuation: continuation)
        }
        guard continuation == nil else { throw CancellationError() }
        let root = try await post("browse", ["browseId": "FEmusic_home"])
        let shelves = MusicCatalog.home(root)
        guard !shelves.isEmpty else { throw URLError(.cannotParseResponse) }
        return MusicHomePage(shelves: shelves, continuation: nil)
    }

    func search(_ query: String) async throws -> [MusicItem] {
        // Songs filter from the Music search tab.
        let root = try await post("search", ["query": query, "params": "EgWKAQIIAWoKEAkQBRAKEAMQBA%3D%3D"])
        return MusicCatalog.search(root)
    }

    func queue(_ seed: MusicItem, continuation: String? = nil) async throws -> MusicPage {
        if await YTTVAuthManager.shared.isSignedIn {
            let token = try await YTTVAuthManager.shared.validAccessToken()
            return try await InnerTubeAPI.shared.musicRadio(seed: seed, continuation: continuation, token: token)
        }
        var body: MusicCatalog.Object = ["isAudioOnly": true, "enablePersistentPlaylistPanel": true]
        if let continuation {
            body["continuation"] = continuation
        } else if seed.isPlaylist {
            body["playlistId"] = seed.id
        } else {
            body["videoId"] = seed.id
            body["playlistId"] = "RDAMVM" + seed.id
        }
        return try MusicCatalog.queue(await post("next", body))
    }

    private func post(_ endpoint: String, _ fields: MusicCatalog.Object) async throws -> MusicCatalog.Object {
        var client = ["clientName": "WEB_REMIX", "clientVersion": version, "hl": "en"]
        client["visitorData"] = visitor
        var body = fields
        body["context"] = ["client": client]
        let url = URL(string: Self.origin + "/youtubei/v1/" + endpoint + "?prettyPrint=false")!
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(Self.origin, forHTTPHeaderField: "Origin")
        request.setValue(Self.origin + "/", forHTTPHeaderField: "Referer")
        request.setValue("67", forHTTPHeaderField: "X-YouTube-Client-Name")
        request.setValue(version, forHTTPHeaderField: "X-YouTube-Client-Version")
        request.setValue(visitor, forHTTPHeaderField: "X-Goog-Visitor-Id")
        let (data, response) = try await session.data(for: request)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let root = try JSONSerialization.jsonObject(with: data) as? MusicCatalog.Object else {
            throw URLError(.badServerResponse)
        }
        let context = root["responseContext"] as? MusicCatalog.Object
        visitor = context?["visitorData"] as? String ?? visitor
        return root
    }
}

extension InnerTubeAPI {
    // YouTube TV's Music guide entry uses FEtopics_music, whereas WEB_REMIX
    // uses FEmusic_home and does not accept the TV account token.
    private func musicBrowse(continuation: String?) async throws -> MusicCatalog.Object {
        let token = try await YTTVAuthManager.shared.validAccessToken()
        var body = makeBody(client: tvClientContext, continuationToken: continuation)
        if continuation == nil { body["browseId"] = "FEtopics_music" }
        return try await postTV(endpoint: "browse", body: body, explicitBearerToken: token)
    }

    func musicHome(continuation: String?) async throws -> MusicHomePage {
        let root = try await musicBrowse(continuation: continuation)
        let page = try MusicCatalog.tvHome(root)
        guard continuation != nil || !page.shelves.isEmpty else { throw URLError(.cannotParseResponse) }
        return page
    }

    func moreMusicItems(title: String, continuation: String) async throws -> MusicShelf {
        let root = try await musicBrowse(continuation: continuation)
        guard let more = root["continuationContents"] as? MusicCatalog.Object,
              let list = more["horizontalListContinuation"] as? MusicCatalog.Object else {
            throw URLError(.cannotParseResponse)
        }
        return MusicCatalog.tvShelf(list, title: title)
    }

    func musicRadio(seed: MusicItem, continuation: String?, token: String) async throws -> MusicPage {
        var body = makeBody(client: tvClientContext, continuationToken: continuation)
        body["isAudioOnly"] = true
        if continuation == nil {
            body["videoId"] = seed.isPlaylist ? seed.startVideoID : seed.id
            body["playlistId"] = seed.isPlaylist ? seed.id : "RDAMVM" + seed.id
        }
        let root = try await postTV(endpoint: "next", body: body, explicitBearerToken: token)
        return try MusicCatalog.tvRadio(root)
    }
}
