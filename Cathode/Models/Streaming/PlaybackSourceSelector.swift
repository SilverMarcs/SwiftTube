import Foundation

nonisolated enum PlaybackSourceSelector {
    struct AdaptiveSelection: Sendable {
        let video: YouTubeStream
        let audio: YouTubeStream
        let alternateAudio: [YouTubeStream]
        let captions: [YouTubeCaptionTrack]
    }

    private static let adaptiveVideoItags: Set<Int> = [134, 135, 136, 137, 298, 299]
    private static let adaptiveAudioItags: Set<Int> = [139, 140]
    private static let progressiveItags: Set<Int> = [18, 22]

    static func adaptiveSelection(from extraction: YouTubeStreamExtraction) -> AdaptiveSelection? {
        let streams = extraction.streams
        let audioStreams = streams.filter {
            adaptiveAudioItags.contains($0.itag) && $0.isNativelyPlayable && $0.includesAudio && !$0.includesVideo
        }
        guard let video = streams
            .filter({ adaptiveVideoItags.contains($0.itag) })
            .filter(\.isNativelyPlayable)
            .filter({ $0.includesVideo && !$0.includesAudio })
            .max(by: videoQualityAscending),
              let audio = audioStreams.max(by: audioPreferenceAscending)
        else { return nil }

        // Offer one encoding per track, using the same bitrate and DRC
        // preferences as the default audio.
        let others = audioStreams.filter {
            guard let id = $0.audioTrack?.id else { return false }
            return !id.isEmpty && id != audio.audioTrack?.id
        }
        let alternates = Dictionary(grouping: others, by: { $0.audioTrack?.id })
            .values.compactMap { $0.max(by: audioPreferenceAscending) }
            .sorted { ($0.audioTrack?.displayName ?? "") < ($1.audioTrack?.displayName ?? "") }
        return AdaptiveSelection(
            video: video,
            audio: audio,
            alternateAudio: alternates,
            captions: extraction.captions
        )
    }

    static func musicAudio(from streams: [YouTubeStream], avoiding failedItag: Int?) -> [YouTubeStream] {
        let audio = streams.filter {
            adaptiveAudioItags.contains($0.itag) && $0.isNativelyPlayable && $0.includesAudio && !$0.includesVideo
        }
        guard let preferred = audio.max(by: audioPreferenceAscending) else { return [] }
        // Try one rendition per bitrate without changing language or switching to a dub.
        let track = audio.filter { $0.audioTrack?.id == preferred.audioTrack?.id }
        return Dictionary(grouping: track, by: \.itag).values
            .compactMap { $0.max(by: audioPreferenceAscending) }
            .sorted {
                if ($0.itag == failedItag) != ($1.itag == failedItag) { return $1.itag == failedItag }
                return $0.bitrate < $1.bitrate
            }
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
