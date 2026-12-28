import Foundation

nonisolated enum PlaybackSourceSelector {
    struct AdaptivePair: Sendable {
        let video: YouTubeStream
        let audio: YouTubeStream
    }

    private static let adaptiveVideoItags: Set<Int> = [134, 135, 136, 137, 298, 299]
    private static let adaptiveAudioItags: Set<Int> = [139, 140]
    private static let progressiveItags: Set<Int> = [18, 22]

    static func adaptivePair(from streams: [YouTubeStream]) -> AdaptivePair? {
        guard let video = streams
            .filter({ adaptiveVideoItags.contains($0.itag) })
            .filter(\.isNativelyPlayable)
            .filter({ $0.includesVideo && !$0.includesAudio })
            .max(by: videoQualityAscending),
              let audio = streams
            .filter({ adaptiveAudioItags.contains($0.itag) })
            .filter(\.isNativelyPlayable)
            .filter({ $0.includesAudio && !$0.includesVideo })
            .max(by: audioPreferenceAscending)
        else { return nil }
        return AdaptivePair(video: video, audio: audio)
    }

    static func progressive(from streams: [YouTubeStream]) -> YouTubeStream? {
        streams
            .filter({ progressiveItags.contains($0.itag) })
            .filter(\.isNativelyPlayable)
            .filter({ $0.includesVideo && $0.includesAudio })
            .max(by: videoQualityAscending)
    }

    private static func videoQualityAscending(_ lhs: YouTubeStream, _ rhs: YouTubeStream) -> Bool {
        let left = (lhs.height ?? 0, lhs.bitrate)
        let right = (rhs.height ?? 0, rhs.bitrate)
        return left < right
    }

    private static func audioPreferenceAscending(_ lhs: YouTubeStream, _ rhs: YouTubeStream) -> Bool {
        let leftPreference = audioPreference(for: lhs)
        let rightPreference = audioPreference(for: rhs)
        if leftPreference != rightPreference {
            return leftPreference < rightPreference
        }

        if lhs.isDRC != rhs.isDRC {
            return lhs.isDRC
        }
        return lhs.bitrate < rhs.bitrate
    }

    private static func audioPreference(for stream: YouTubeStream) -> Int {
        guard let track = stream.audioTrack else { return 2 }
        return audioTrackPreference(for: track)
    }

    private static func audioTrackPreference(
        for track: YouTubeAudioTrackMetadata
    ) -> Int {
        if track.isOriginal { return 4 }
        if track.primaryLanguageCode == "en" { return 3 }
        if !track.isAutoDubbed { return 1 }
        return 0
    }
}
