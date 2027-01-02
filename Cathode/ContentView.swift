import SwiftUI
import AVFoundation

struct ContentView: View {
    @Environment(VideoManager.self) var manager
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    @State private var searchFromMusic = false
    @Binding var selectedTab: TabSelection

    @Namespace private var animation
    #if os(iOS)
    @State private var shorts = ShortsSession()
    #endif

    private var isCompactSize: Bool { horizontalSizeClass == .compact }

    #if os(iOS)
    private var showsAccessory: Bool {
        selectedTab == .shorts ? shorts.feed?.currentVideo != nil : manager.miniPlayerVideo != nil
    }
    #endif

    private var primaryTabs: [TabSelection] {
        isCompactSize ? TabSelection.tabBarTabs : TabSelection.sidebarTabs
    }

    var body: some View {
        @Bindable var manager = manager

        TabView(selection: $selectedTab) {
            ForEach(primaryTabs, id: \.self) { tab in
                Tab(tab.title,
                    systemImage: tab.systemImage,
                    value: tab,
                    role: tab == .search ? .search : .none)
                {
                    NavigationStack {
                        tab.tabView
                    }
                }
            }

            if !isCompactSize {
                TabSection {
                    ForEach(TabSelection.sidebarSubscriptionTabs, id: \.self) { tab in
                        Tab(tab.title,
                            systemImage: tab.systemImage,
                            value: tab)
                        {
                            NavigationStack {
                                tab.tabView
                            }
                        }
                    }
                } header: {
                    Text("Subscriptions")
                }

                TabSection {
                    ForEach(TabSelection.sidebarLibraryTabs, id: \.self) { tab in
                        Tab(tab.title,
                            systemImage: tab.systemImage,
                            value: tab)
                        {
                            NavigationStack {
                                tab.tabView
                            }
                        }
                    }
                } header: {
                    Text("Library")
                }
            }
        }
        .tabViewStyle(.sidebarAdaptable)
        .onChange(of: selectedTab) { previous, next in
            if next == .search { searchFromMusic = previous == .music }
        }
        .environment(\.searchFromMusic, searchFromMusic)
        #if !os(tvOS)
        .tabViewSearchActivation(.searchTabSelection)
        #endif
        #if os(macOS)
        .tabViewSidebarBottomBar {
            MiniPlayerAccessoryView()
        }
        #elseif os(tvOS)
        .environment(\.requestVideoPresentation) {
            manager.isExpanded = true
        }
        .fullScreenCover(isPresented: $manager.isExpanded, onDismiss: {
            manager.playerDidDisappear()
        }) {
            if let radio = manager.radio {
                MusicPlayerView(radio: radio)
            } else {
                AVPlayerViewTvos()
            }
        }
        #else
        .environment(\.requestVideoPresentation) {
            manager.isExpanded = true
        }
        .tabBarMinimizeBehavior(.onScrollDown)
        .tabViewBottomAccessory(isEnabled: showsAccessory) {
            if selectedTab == .shorts {
                ShortsAccessoryView(transitionNamespace: animation)
            } else {
                MiniPlayerAccessoryView(transitionNamespace: animation)
            }
        }
        .fullScreenCover(isPresented: $shorts.isShowingDetail) {
            if let feed = shorts.feed, let video = feed.currentVideo {
                VideoDetailView(video: video) {
                    ShortDetailPlayerView(feed: feed)
                }
                .navigationTransition(.zoom(sourceID: "MINIPLAYER", in: animation))
            }
        }
        .environment(shorts)
        .fullScreenCover(isPresented: $manager.isExpanded, onDismiss: manager.playerDidDisappear) {
            if let radio = manager.radio {
                MusicPlayerView(radio: radio)
                    .navigationTransition(.zoom(sourceID: "MINIPLAYER", in: animation))
            } else if let video = manager.currentVideo {
                VideoDetailView(video: video) {
                    AVPlayerViewIos()
                }
                .navigationTransition(.zoom(sourceID: "MINIPLAYER", in: animation))
            }
        }
        #endif
        .tipPrompt(appName: "Cathode", isPresented: $manager.showTipPrompt)
    }
}
