#if !os(macOS)
import AVFoundation
import MediaPlayer
import UIKit

@MainActor
final class MusicRemoteControls {
    private let session: MPNowPlayingSession

    init(player: AVPlayer, engine: MusicPlaybackEngine) {
        session = MPNowPlayingSession(players: [player])
        session.automaticallyPublishesNowPlayingInfo = true
        let center = session.remoteCommandCenter
        bind(center.nextTrackCommand) { [weak engine] in engine?.radio?.advance() }
        bind(center.previousTrackCommand) { [weak engine] in engine?.radio?.previous() }
        bind(center.playCommand) { [weak engine] in engine?.setPlaying(true) }
        bind(center.pauseCommand) { [weak engine] in engine?.setPlaying(false) }
        bind(center.togglePlayPauseCommand) { [weak engine] in engine?.togglePlayPause() }
        session.becomeActiveIfPossible { _ in }
    }

    private func bind(_ command: MPRemoteCommand, _ action: @escaping @MainActor @Sendable () -> Void) {
        command.isEnabled = true
        command.addTarget { _ in
            Task { @MainActor in action() }
            return .success
        }
    }

    func update(item: AVPlayerItem, track: MusicItem, artwork: Data?) {
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: track.title,
            MPMediaItemPropertyArtist: track.artist,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue
        ]
        if let artwork, let image = UIImage(data: artwork) {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
        }
        item.nowPlayingInfo = info
    }
}
#endif
