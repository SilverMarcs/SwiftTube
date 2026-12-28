import Foundation

nonisolated struct YouTubeStreamExtraction: Sendable {
    let streams: [YouTubeStream]
    let details: PlayerVideoDetails?
}
