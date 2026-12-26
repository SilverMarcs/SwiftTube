//
//  AppCommands.swift
//  SwiftTube
//

import SwiftUI

struct AppCommands: Commands {
    @Binding var selectedTab: TabSelection

    var body: some Commands {
        CommandGroup(before: .toolbar) {
            ForEach(TabSelection.commandTabs, id: \.self) { tab in
                Button {
                    selectedTab = tab
                } label: {
                    Label(tab.title, systemImage: tab.systemImage)
                }
                .keyboardShortcut(KeyEquivalent(tab.shortcutKey), modifiers: [.command])
            }
        }
    }
}
