import SwiftUI

struct VideoActionsToolbarContent: ToolbarContent {
    let video: Video
    @Environment(LibraryStore.self) private var library

    #if DEBUG && !os(tvOS)
    @Environment(VideoManager.self) private var manager
    #endif

    var body: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            #if DEBUG && !os(tvOS)
            if !video.isShort, manager.hasPlaybackLog(for: video.id) {
                CopyPlaybackLogButton(videoID: video.id)
                    .id(video.id)
            }
            #endif
            if let url = video.watchURL {
                ShareLink(item: url) {
                    Label("Share Video", systemImage: "square.and.arrow.up")
                }
            }

            Button {
                library.toggleBookmark(video)
            } label: {
                Label(
                    library.isBookmarked(video.id) ? "Remove Bookmark" : "Add Bookmark",
                    systemImage: library.isBookmarked(video.id) ? "bookmark.fill" : "bookmark"
                )
            }
        }
    }
}

#if DEBUG && !os(tvOS)
private struct CopyPlaybackLogButton: View {
    let videoID: String
    @Environment(VideoManager.self) private var manager
    @State private var copied = false

    var body: some View {
        Button {
            guard let report = manager.playbackReport(for: videoID) else { return }
            #if os(macOS)
            NSPasteboard.general.clearContents()
            copied = NSPasteboard.general.setString(report, forType: .string)
            #else
            UIPasteboard.general.string = report
            copied = true
            #endif
        } label: {
            Label(copied ? "Playback Logs Copied" : "Copy Playback Logs",
                  systemImage: copied ? "checkmark" : "doc.on.doc")
                .contentTransition(.symbolEffect(.replace))
        }
        .help("Copy Playback Logs")
        .sensoryFeedback(.success, trigger: copied) { _, new in new }
        .task(id: copied) {
            guard copied else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            copied = false
        }
    }
}
#endif
