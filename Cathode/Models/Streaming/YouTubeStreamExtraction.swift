import Foundation

nonisolated struct YouTubeStreamExtraction: Sendable {
    let streams: [YouTubeStream]
    let captions: [YouTubeCaptionTrack]
    let details: PlayerVideoDetails?
}
