import SwiftUI

/// The detail header controls the same player as the Shorts feed and accessory.
struct ShortDetailPlayerView: View {
    let feed: ShortsFeed

    var body: some View {
        Button(action: feed.togglePlayback) {
            ShortPlayerLayerView(player: feed.currentPlayer)
                .frame(maxWidth: .infinity)
                .aspectRatio(16 / 9, contentMode: .fit)
                .background(.black)
                .overlay {
                    if feed.isReady && !feed.isPlaying {
                        Image(systemName: "play.fill")
                            .font(.largeTitle)
                            .foregroundStyle(.white)
                            .shadow(radius: 4)
                    }
                }
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(!feed.isReady)
        .accessibilityLabel(feed.isPlaying ? "Pause" : "Play")
    }
}
