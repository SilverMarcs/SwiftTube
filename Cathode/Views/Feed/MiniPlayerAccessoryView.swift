#if !os(tvOS)
import SwiftUI
import SwiftMediaViewer

struct MiniPlayerAccessoryView: View {
    @Environment(VideoManager.self) var manager

    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif

    var transitionNamespace: Namespace.ID?

    var body: some View {
        if let video = manager.miniPlayerVideo {
            MiniPlayerRow(
                title: video.title,
                subtitle: video.channelTitle,
                isPlaying: manager.radio?.engine.isPlaying ?? manager.isPlaying,
                isLoading: manager.radio?.engine.isSetting ?? manager.isSetting,
                transitionNamespace: transitionNamespace,
                openDetails: {
                    if manager.radio == nil { manager.setVideo(video) }
                    #if os(macOS)
                    openWindow(id: "media-player")
                    #else
                    manager.isExpanded = true
                    #endif
                },
                togglePlayback: manager.togglePlayPause
            ) {
                CachedAsyncImage(url: manager.radio?.current.artwork ?? video.thumbnailURL, targetSize: 500)
                    .aspectRatio(contentMode: .fill)
                    .frame(width: manager.radio == nil ? 40 : 34, height: 34)
                    .clipShape(.rect(cornerRadius: 10))
            }
        }
    }
}
#endif
