import SwiftUI
import AVKit

struct AVPlayerViewIos: View {
    @Environment(VideoManager.self) var manager

    var body: some View {
        @Bindable var manager = manager
        Group {
            if let error = manager.playbackError {
                PlaybackErrorView(message: error) { manager.retryPlayback() }
            } else if let player = manager.player {
                AVPlayerIos()
                    .task(id: player.timeControlStatus) {
                        manager.persistCurrentTime()
                    }
                    .onDisappear {
                        manager.persistCurrentTime()
                    }
            } else {
                Color.black
            }
        }
        .aspectRatio(16/9, contentMode: .fit)
        .overlay {
            SponsorSkipOverlay()
        }
        .overlay {
            if manager.isSetting {
                ZStack(alignment: .bottom) {
                    Color.black
                    PlaybackToggleLabel(isPlaying: false)
                        .font(.system(size: 40))
                        .foregroundStyle(.white.opacity(0.45))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .accessibilityHidden(true)
                    Capsule()
                        .fill(.white.opacity(0.35))
                        .frame(height: 5)
                        .modifier(PlaybackLoadingPulse(isLoading: true))
                        .padding(20)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Loading video")
            }
        }
        .sheet(isPresented: $manager.showUpNext) {
            UpNextSheet()
        }
    }
}
