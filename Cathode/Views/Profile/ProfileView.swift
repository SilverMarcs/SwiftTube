import SwiftUI

struct ProfileView: View {
    var body: some View {
        Form { // TODO: use list view here
            #if os(iOS)
            NavigationLink {
                ChannelListView()
            } label: {
                Label("Channels", systemImage: "bell")
            }
            #endif
            BookmarkView()

            HistoryView()
        }
        .formStyle(.grouped)
        .navigationDestination(for: HistoryView.Route.self) { _ in HistoryFullView() }
        .contentMargins(.top, 5)
        .platformTopBar("Library")
        .iosSettingsToolbarItem()
    }
}
