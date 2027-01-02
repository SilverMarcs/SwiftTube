import Foundation

nonisolated struct MusicItem: Identifiable, Sendable {
    let id: String
    let title: String
    let artist: String
    let artwork: URL?
    var isPlaylist = false
    // TV mixes can have a starting video as well as a station ID.
    var startVideoID: String?

    @MainActor var playerArtwork: URL? { artworkURL(pixels: 1000) }

    // Search thumbnails are typically 120 pixels. Reuse a few common sizes
    // across shelves and grids, and keep each mix's own artwork.
    @MainActor func cardArtwork(pixelWidth: CGFloat) -> URL? {
        let pixels = [192, 384, 544, 640].first { CGFloat($0) >= pixelWidth } ?? 640
        return artworkURL(pixels: pixels)
    }

    @MainActor private func artworkURL(pixels: Int) -> URL? {
        guard let artwork else { return isPlaylist ? nil : video.thumbnailURL }
        let host = artwork.host ?? ""
        if host.hasSuffix(".googleusercontent.com") || host.hasSuffix(".ggpht.com") {
            var components = URLComponents(url: artwork, resolvingAgainstBaseURL: false)
            if let path = components?.path,
               let dimensions = path.firstMatch(of: /=w([0-9]+)-h([0-9]+)/),
               dimensions.1 == dimensions.2, let width = Int(dimensions.1), width < pixels {
                components?.path = path.replacingCharacters(in: dimensions.range, with: "=w\(pixels)-h\(pixels)")
                return components?.url ?? artwork
            }
        }
        if !isPlaylist, host.hasSuffix(".ytimg.com"), !artwork.lastPathComponent.hasPrefix("maxres"),
           artwork.path.hasPrefix("/vi/\(id)/") || artwork.path.hasPrefix("/vi_webp/\(id)/") {
            return video.thumbnailURL ?? artwork
        }
        return artwork
    }

    @MainActor var video: Video { Video(id: id, title: title, channelTitle: artist) }
}

nonisolated struct MusicShelf: Identifiable, Sendable {
    let id = UUID()
    let title: String
    var items: [MusicItem]
    var continuation: String?
}

nonisolated struct MusicHomePage: Sendable {
    let shelves: [MusicShelf]
    let continuation: String?
}

nonisolated struct MusicPage: Sendable {
    let tracks: [MusicItem]
    let continuation: String?
}

nonisolated enum MusicCatalog {
    typealias Object = [String: Any]

    // Follow only shelf and queue containers. Menu endpoints, related sections
    // and song/video counterparts must never become extra queue entries.
    private static func renderers(_ key: String, in node: Any) -> [Object] {
        if let array = node as? [Object] {
            return array.flatMap { renderers(key, in: $0) }
        }
        guard let object = node as? Object else { return [] }
        if let renderer = object[key] as? Object { return [renderer] }
        return object.values.flatMap { renderers(key, in: $0) }
    }

    private static func text(_ node: Any?) -> String {
        if let simple = (node as? Object)?["simpleText"] as? String { return simple }
        let runs = (node as? Object)?["runs"] as? [Object] ?? []
        return runs.compactMap { $0["text"] as? String }.joined()
    }

    private static func artwork(_ node: Any?) -> URL? {
        guard let node else { return nil }
        let thumbnail = renderers("musicThumbnailRenderer", in: node).first?["thumbnail"] ?? node
        let images = (thumbnail as? Object)?["thumbnails"] as? [Object]
        let largest = images?.reversed().filter { $0["url"] is String }.max {
            ($0["height"] as? Int ?? 0) < ($1["height"] as? Int ?? 0)
        }
        return (largest?["url"] as? String).flatMap(URL.init(string:))
    }

    private static func item(_ wrapper: Object) -> MusicItem? {
        if let row = wrapper["musicResponsiveListItemRenderer"] as? Object {
            let columns = renderers("musicResponsiveListItemFlexColumnRenderer", in: row["flexColumns"] ?? [])
            let data = row["playlistItemData"] as? Object
            let endpoint = renderers("watchEndpoint", in: columns.first ?? [:]).first
            guard let id = (data?["videoId"] ?? endpoint?["videoId"]) as? String else { return nil }
            return MusicItem(id: id, title: text(columns.first?["text"]),
                             artist: text(columns.dropFirst().first?["text"]).components(separatedBy: " • ").first ?? "",
                             artwork: artwork(row["thumbnail"]))
        }
        guard let row = wrapper["musicTwoRowItemRenderer"] as? Object else { return nil }
        let navigation = row["navigationEndpoint"] as? Object
        let watch = navigation?["watchEndpoint"] as? Object
        let playlist = renderers("watchPlaylistEndpoint", in: row["thumbnailOverlay"] ?? [:]).first
        let videoID = watch?["videoId"] as? String
        guard let id = videoID ?? playlist?["playlistId"] as? String else { return nil }
        return MusicItem(id: id, title: text(row["title"]), artist: text(row["subtitle"]),
                         artwork: artwork(row["thumbnailRenderer"]), isPlaylist: videoID == nil)
    }

    private static func items(_ shelf: Object) -> [MusicItem] {
        var seen = Set<String>()
        return (shelf["contents"] as? [Object] ?? []).compactMap(item).filter {
            !$0.title.isEmpty && seen.insert($0.id).inserted
        }
    }

    static func home(_ root: Object) -> [MusicShelf] {
        renderers("musicCarouselShelfRenderer", in: root["contents"] ?? [:]).compactMap { shelf in
            let header = renderers("musicCarouselShelfBasicHeaderRenderer", in: shelf["header"] ?? [:]).first
            let songs = items(shelf)
            guard !songs.isEmpty else { return nil }
            let title = text(header?["title"])
            return MusicShelf(title: title.isEmpty ? "Explore" : title, items: songs)
        }
    }

    static func search(_ root: Object) -> [MusicItem] {
        renderers("musicShelfRenderer", in: root["contents"] ?? [:]).flatMap(items)
    }

    private static func nextToken(_ container: Object) -> String? {
        let tokens = container["continuations"] as? [Object]
        let next = tokens?.first?["nextContinuationData"] as? Object
        return next?["continuation"] as? String
    }

    private static func tvItem(_ item: Object, onShelf: Bool) -> MusicItem? {
        let wrapper = item["playlistPanelVideoWrapperRenderer"] as? Object
        let primary = wrapper?["primaryRenderer"] as? Object ?? item
        guard let tile = primary["tileRenderer"] as? Object,
              let command = tile["onSelectCommand"] as? Object else { return nil }

        let watch = command["watchEndpoint"] as? Object
        let browse = command["browseEndpoint"] as? Object
        let playlist = command["watchPlaylistEndpoint"] as? Object
        let id: String
        let isPlaylist: Bool
        let video = watch?["videoId"] as? String
        if onShelf, let video, let station = watch?["playlistId"] as? String,
           station != "RD" + video, station != "RDAMVM" + video {
            id = station
            isPlaylist = true
        } else if let video {
            id = video
            isPlaylist = false
        } else if let list = browse?["browseId"] as? String, list.hasPrefix("VL") {
            id = String(list.dropFirst(2))
            isPlaylist = true
        } else if let list = (playlist?["playlistId"] ?? watch?["playlistId"]) as? String {
            id = list
            isPlaylist = true
        } else {
            return nil
        }

        // The TV hero carousel only supplies its title and byline when focused.
        let metadata = (tile["metadata"] as? Object)?["tileMetadataRenderer"] as? Object
            ?? renderers("entityMetadataRenderer", in: tile["onFocusCommand"] ?? [:]).first
        let title = text(metadata?["title"])
        guard !id.isEmpty, !title.isEmpty else { return nil }
        let lines = metadata?["lines"] ?? metadata?["bylines"] ?? []
        let artist = renderers("lineItemRenderer", in: lines).lazy.map { text($0["text"]) }
            .first { !$0.isEmpty } ?? ""
        let header = (tile["header"] as? Object)?["tileHeaderRenderer"] as? Object
        return MusicItem(id: id, title: title, artist: artist,
                         artwork: artwork(header?["thumbnail"]), isPlaylist: isPlaylist,
                         startVideoID: isPlaylist ? video : nil)
    }

    static func tvShelf(_ list: Object, title: String) -> MusicShelf {
        var seen = Set<String>()
        let items = (list["items"] as? [Object] ?? []).compactMap { tvItem($0, onShelf: true) }
            .filter { seen.insert($0.id).inserted }
        return MusicShelf(title: title, items: items, continuation: nextToken(list))
    }

    static func tvHome(_ root: Object) throws -> MusicHomePage {
        let more = root["continuationContents"] as? Object
        guard let section = more?["sectionListContinuation"] as? Object
                ?? renderers("sectionListRenderer", in: root["contents"] ?? [:]).first else {
            throw URLError(.cannotParseResponse)
        }
        let shelves = renderers("shelfRenderer", in: section["contents"] ?? []).compactMap { shelf -> MusicShelf? in
            let header = renderers("shelfHeaderRenderer", in: shelf["headerRenderer"] ?? [:]).first
            let avatar = (header?["avatarLockup"] as? Object)?["avatarLockupRenderer"] as? Object
            let title = text(avatar?["title"] ?? header?["title"] ?? shelf["title"])
            guard let content = shelf["content"] as? Object,
                  let list = content["horizontalListRenderer"] as? Object else { return nil }
            let row = tvShelf(list, title: title.isEmpty ? "Music" : title)
            return row.items.isEmpty ? nil : row
        }
        return MusicHomePage(shelves: shelves, continuation: nextToken(section))
    }

    static func tvRadio(_ root: Object) throws -> MusicPage {
        let more = root["continuationContents"] as? Object
        let lists = renderers("horizontalListRenderer", in: root["contents"] ?? [:])
        guard let list = more?["horizontalListContinuation"] as? Object ?? lists.first(where: {
            $0["selectedIndex"] != nil || !renderers("nextRadioContinuationData", in: $0["continuations"] ?? []).isEmpty
        }) else { throw URLError(.cannotParseResponse) }

        let tracks = (list["items"] as? [Object] ?? []).compactMap { tvItem($0, onShelf: false) }
            .filter { !$0.isPlaylist }
        let next = renderers("nextRadioContinuationData", in: list["continuations"] ?? []).first
        guard !tracks.isEmpty else { throw URLError(.cannotParseResponse) }
        return MusicPage(tracks: tracks, continuation: next?["continuation"] as? String ?? nextToken(list))
    }

    static func queue(_ root: Object) throws -> MusicPage {
        let more = root["continuationContents"] as? Object
        guard let panel = more?["playlistPanelContinuation"] as? Object
                ?? renderers("playlistPanelRenderer", in: root["contents"] ?? [:]).first else {
            throw URLError(.cannotParseResponse)
        }
        let tracks = (panel["contents"] as? [Object] ?? []).compactMap { entry -> MusicItem? in
            let wrapper = entry["playlistPanelVideoWrapperRenderer"] as? Object
            let primary = wrapper?["primaryRenderer"] as? Object ?? entry
            guard let row = primary["playlistPanelVideoRenderer"] as? Object,
                  row["unplayableText"] == nil, let id = row["videoId"] as? String else { return nil }
            return MusicItem(id: id, title: text(row["title"]), artist: text(row["shortBylineText"]),
                             artwork: artwork(row["thumbnail"]))
        }
        let tokens = panel["continuations"] ?? []
        let next = renderers("nextRadioContinuationData", in: tokens).first
            ?? renderers("nextContinuationData", in: tokens).first
        return MusicPage(tracks: tracks, continuation: next?["continuation"] as? String)
    }
}
