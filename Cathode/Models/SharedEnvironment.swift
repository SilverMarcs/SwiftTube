import SwiftUI

struct SharedEnvironment: ViewModifier {
    let videoLoader: VideoLoader
    let videoManager: VideoManager
    let store: LibraryStore
    let ytAuth: YTTVAuthManager

    func body(content: Content) -> some View {
        content
            .environment(videoLoader)
            .environment(videoManager)
            .environment(store)
            .environment(ytAuth)
            .environment(\.openURL, OpenURLAction { url in
                if let videoId = url.youtubeVideoID {
                    videoManager.setVideo(Video(id: videoId, title: "", channelTitle: ""))
                    return .handled
                }
                return .systemAction
            })
            .onChange(of: ytAuth.isSignedIn) { _, isSignedIn in
                // Re-fetch the library when sign-in completes after launch.
                // coldLaunchLoad covers launch, and opening another window
                // (the macOS Media Player) must not refresh again.
                if isSignedIn {
                    Task { await store.refresh() }
                }
            }
    }
}