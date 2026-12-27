import SwiftUI

struct ProfileView: View {
    var body: some View {
        Form { // TODO: use list view here
            BookmarkView()

            HistoryView()
        }
        .formStyle(.grouped)
        .contentMargins(.top, 5)
        .platformTopBar("Library")
        .iosSettingsToolbarItem()
    }
}
