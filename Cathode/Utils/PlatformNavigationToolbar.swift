import SwiftUI

private struct PlatformNavigationToolbarModifier: ViewModifier {
    var titleDisplayMode: ToolbarTitleDisplayMode

    func body(content: Content) -> some View {
        #if os(tvOS)
        content
            .toolbar(.hidden, for: .navigationBar)
        #else
        content
            .toolbarTitleDisplayMode(titleDisplayMode)
        #endif
    }
}

extension ToolbarTitleDisplayMode {
    /// tvOS hides the navigation bar, so the mode only matters elsewhere.
    static var platformDefault: Self {
        #if os(tvOS)
        .automatic
        #else
        .inlineLarge
        #endif
    }
}

extension View {
    func platformNavigationToolbar(titleDisplayMode: ToolbarTitleDisplayMode = .platformDefault) -> some View {
        modifier(PlatformNavigationToolbarModifier(titleDisplayMode: titleDisplayMode))
    }
}

/// Unified title + single trailing toolbar item that actually renders on tvOS.
///
/// On iOS/macOS: maps to `navigationTitle` + `.toolbar { ToolbarItem(.primaryAction) }`.
/// On tvOS: hides the system nav bar and prepends a header row above `content`,
/// since the system toolbar is invisible there.
private struct PlatformTopBarModifier<Trailing: View>: ViewModifier {
    let title: String
    let titleDisplayMode: ToolbarTitleDisplayMode
    let trailing: Trailing

    func body(content: Content) -> some View {
        #if os(tvOS)
        VStack(spacing: 0) {
            ZStack {
                Text(title)
                    .font(.largeTitle.weight(.bold))
                    .foregroundStyle(.secondary)
                
                HStack {
                    Spacer()
                    trailing
                }
            }
            .padding(.vertical, 24)
            .focusSection()
            content
        }
        .ignoresSafeArea(edges: [.top])
        .toolbar(.hidden, for: .navigationBar)
        #else
        content
            .navigationTitle(title)
            .toolbarTitleDisplayMode(titleDisplayMode)
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) { trailing }
            }
        #endif
    }
}

extension View {
    func platformTopBar<Trailing: View>(
        _ title: String,
        titleDisplayMode: ToolbarTitleDisplayMode = .platformDefault,
        @ViewBuilder trailing: () -> Trailing = { EmptyView() }
    ) -> some View {
        modifier(PlatformTopBarModifier(
            title: title,
            titleDisplayMode: titleDisplayMode,
            trailing: trailing()
        ))
    }
}
