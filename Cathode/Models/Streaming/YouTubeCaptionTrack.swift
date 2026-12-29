import Foundation

nonisolated struct YouTubeCaptionTrack: Sendable {
    let url: URL
    let languageCode: String
    let displayName: String
}

nonisolated struct YouTubeCaptions: Decodable, Sendable {
    let tracks: [YouTubeCaptionTrack]

    private enum Keys: String, CodingKey {
        case playerCaptionsTracklistRenderer, captionTracks
    }

    private struct Track: Decodable {
        let baseUrl: String
        let languageCode: String
        let kind: String?
        let name: Name?

        struct Name: Decodable {
            struct Run: Decodable { let text: String }
            let runs: [Run]?
            let simpleText: String?
        }

        var caption: YouTubeCaptionTrack? {
            guard !languageCode.isEmpty, let url = URL(string: baseUrl),
                  url.scheme == "https", url.host != nil else { return nil }
            return YouTubeCaptionTrack(
                url: url.appending(queryItems: [URLQueryItem(name: "fmt", value: "vtt")]),
                languageCode: languageCode,
                displayName: name?.runs?.map(\.text).joined() ?? name?.simpleText ?? languageCode
            )
        }
    }

    init(from decoder: Decoder) throws {
        guard let container = try? decoder.container(keyedBy: Keys.self),
              let renderer = try? container.nestedContainer(keyedBy: Keys.self, forKey: .playerCaptionsTracklistRenderer),
              var list = try? renderer.nestedUnkeyedContainer(forKey: .captionTracks)
        else {
            tracks = []
            return
        }

        // AVKit labels both authored and automatic subtitles by language.
        // Keep the authored copy when both would appear under the same label.
        var authored: [YouTubeCaptionTrack] = []
        var automatic: [YouTubeCaptionTrack] = []
        while !list.isAtEnd {
            let entry = try list.superDecoder()
            guard let track = try? Track(from: entry), let caption = track.caption else { continue }
            if track.kind == "asr" {
                automatic.append(caption)
            } else {
                authored.append(caption)
            }
        }
        let languages = Set(authored.map(\.languageCode))
        tracks = authored + automatic.filter { !languages.contains($0.languageCode) }
    }
}
