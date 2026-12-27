import SwiftUI

/// Horizontal rail of Shorts shown atop a `VideoGridView`. Reaching the last card
/// pages the underlying stream (best-effort — a page may add no Shorts), but only
/// after the user has scrolled the rail: on wide screens the lazy stack creates the
/// last card at once, which would page immediately (and could chain). The grid's
/// own paging still brings in more Shorts.
struct ShortsRail: View {
    let shorts: [Video]
    var onReachEnd: (() -> Void)? = nil

    @State private var hasScrolled = false

    var body: some View {
        HorizontalShelf(spacing: 12, onUserScroll: { hasScrolled = true }) {
            ForEach(shorts) { video in
                ShortRailCard(video: video)
                    .task(id: hasScrolled) {
                        if hasScrolled, video.id == shorts.last?.id { onReachEnd?() }
                    }
            }
        }
        .padding(.bottom, 20)
    }
}
