import Foundation

/// One local HLS presentation. Only the original audio and video need indexes
/// up front. AVKit requests other playlists and WebVTT files as needed.
nonisolated struct HLSPlaylists: Sendable {
    enum Resource: Sendable {
        case playlist(String)
        case media(YouTubeStream)
        case alternateAudioPlaylist(stream: YouTubeStream, filename: String)
        case subtitle(URL)
    }

    private(set) var resources: [String: Resource] = [:]

    // Give AVPlayer the indexed audio timeline, just like the audio leg of a video.
    init(audio: YouTubeStream, info: FMP4Info) {
        resources["audio.m4a"] = .media(audio)
        resources["master.m3u8"] = .playlist(Self.mediaPlaylist(filename: "audio.m4a", info: info))
    }

    init(selection: PlaybackSourceSelector.AdaptiveSelection, videoInfo: FMP4Info, audioInfo: FMP4Info) {
        resources["video.mp4"] = .media(selection.video)
        resources["video.m3u8"] = .playlist(Self.mediaPlaylist(filename: "video.mp4", info: videoInfo))

        var master = ["#EXTM3U", "#EXT-X-VERSION:7", "#EXT-X-INDEPENDENT-SEGMENTS"]
        var names = Set<String>()
        for (index, stream) in ([selection.audio] + selection.alternateAudio).enumerated() {
            let key = index == 0 ? "audio" : "audio-\(index)"
            let filename = "\(key).m4a"
            resources[filename] = .media(stream)
            resources["\(key).m3u8"] = index == 0
                ? .playlist(Self.mediaPlaylist(filename: filename, info: audioInfo))
                : .alternateAudioPlaylist(stream: stream, filename: filename)
            let track = stream.audioTrack
            let name = Self.uniqueName(track?.displayName ?? "default", in: &names)
            let language = track?.languageTag.map { ",LANGUAGE=\"\(Self.quoted($0))\"" } ?? ""
            // Keep Cathode’s original-language preference even on dubbed videos.
            let flags = index == 0 ? "DEFAULT=YES,AUTOSELECT=YES" : "DEFAULT=NO,AUTOSELECT=NO"
            master.append("#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"aud\",NAME=\"\(name)\"\(language),\(flags),URI=\"\(key).m3u8\"")
        }

        names.removeAll()
        for (index, caption) in selection.captions.enumerated() {
            let key = "subtitles-\(index)"
            let name = Self.uniqueName(caption.displayName, in: &names)
            let language = Self.quoted(caption.languageCode)
            master.append("#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID=\"subs\",NAME=\"\(name)\",LANGUAGE=\"\(language)\",DEFAULT=NO,AUTOSELECT=YES,FORCED=NO,URI=\"\(key).m3u8\"")
            resources["\(key).vtt"] = .subtitle(caption.url)
            resources["\(key).m3u8"] = .playlist("""
            #EXTM3U
            #EXT-X-VERSION:7
            #EXT-X-PLAYLIST-TYPE:VOD
            #EXT-X-TARGETDURATION:\(Int(videoInfo.totalDuration.rounded(.up)))
            #EXTINF:\(videoInfo.totalDuration),
            \(key).vtt
            #EXT-X-ENDLIST
            """)
        }
        let videoCodec = selection.video.videoCodec ?? "avc1.4d4028"
        let audioCodec = selection.audio.audioCodec ?? "mp4a.40.2"
        let bandwidth = max(selection.video.bitrate, 2_000_000)
        let subtitleGroup = selection.captions.isEmpty ? "" : ",SUBTITLES=\"subs\""
        master.append("#EXT-X-STREAM-INF:BANDWIDTH=\(bandwidth),CODECS=\"\(videoCodec),\(audioCodec)\",AUDIO=\"aud\"\(subtitleGroup)")
        master.append("video.m3u8")
        resources["master.m3u8"] = .playlist(master.joined(separator: "\n") + "\n")
    }

    private static func uniqueName(_ value: String, in names: inout Set<String>) -> String {
        let base = quoted(value)
        var name = base
        var suffix = 2
        while !names.insert(name).inserted {
            name = "\(base) (\(suffix))"
            suffix += 1
        }
        return name
    }

    private static func quoted(_ value: String) -> String {
        value.replacing("\"", with: "′").replacing("\r", with: " ").replacing("\n", with: " ")
    }

    static func mediaPlaylist(filename: String, info: FMP4Info) -> String {
        let maxDur = info.segments.map(\.duration).max() ?? 6.0
        var lines: [String] = [
            "#EXTM3U",
            "#EXT-X-VERSION:7",
            "#EXT-X-PLAYLIST-TYPE:VOD",
            "#EXT-X-TARGETDURATION:\(Int(maxDur.rounded(.up)))",
            "#EXT-X-MAP:URI=\"\(filename)?start=0&length=\(info.initSize)\"",
        ]
        for seg in info.segments {
            let duration = seg.duration.formatted(
                .number
                    .locale(Locale(identifier: "en_US_POSIX"))
                    .precision(.fractionLength(6))
            )
            lines.append("#EXTINF:\(duration),")
            lines.append("\(filename)?start=\(seg.offset)&length=\(seg.size)")
        }
        lines.append("#EXT-X-ENDLIST")
        return lines.joined(separator: "\n")
    }
}
