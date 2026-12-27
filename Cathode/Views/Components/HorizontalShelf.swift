import SwiftUI

/// A horizontal scrolling row primitive: a `ScrollView(.horizontal)` + `LazyHStack`
/// with edge scene padding and hidden indicators. `.scrollClipDisabled()` on tvOS
/// so focus-scaled cards aren't clipped. `onUserScroll` (opt-in) fires once the row
/// has been scrolled away from its leading edge.
struct HorizontalShelf<Content: View>: View {
    let spacing: CGFloat
    var onUserScroll: (() -> Void)? = nil
    @ViewBuilder var content: () -> Content

    var body: some View {
        ScrollView(.horizontal) {
            LazyHStack(alignment: .top, spacing: spacing) {
                content()
            }
            .scenePadding(.horizontal)
        }
        .scrollIndicators(.hidden)
        .onScrollGeometryChange(for: Bool.self) { geometry in
            onUserScroll != nil && geometry.contentOffset.x + geometry.contentInsets.leading > 0
        } action: { _, scrolled in
            if scrolled { onUserScroll?() }
        }
        #if os(tvOS)
        .scrollClipDisabled()
        #endif
    }
}
