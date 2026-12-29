import Foundation

nonisolated struct YouTubeAudioTrackMetadata: Sendable {
    let id: String
    let displayName: String
    let isAutoDubbed: Bool

    var languageTag: String? {
        id.split(separator: ".").first.map(String.init)
    }

    var primaryLanguageCode: String? {
        languageTag?.split(separator: "-").first?.lowercased()
    }

    var isOriginal: Bool {
        displayName.localizedStandardContains("original")
    }
}
