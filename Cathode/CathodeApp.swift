import SwiftUI
import AVKit

@main
struct CathodeApp: App {
    #if os(iOS)
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    #endif
    @Environment(\.scenePhase) var scenePhase

    let videoLoader = VideoLoader()
    let videoManager = VideoManager()
    let store = LibraryStore.shared
    let ytAuth = YTTVAuthManager.shared

    @AppStorage("hasEnteredCathode") private var hasEntered = false
    @State private var selectedTab: TabSelection = .home

    var body: some Scene {
        #if os(macOS)
        macOSScene
        macOSPlayerScene
        #elseif os(tvOS)
        tvOSScene
        #else
        iOSScene
        #endif
    }

    private var sharedEnvironment: SharedEnvironment {
        SharedEnvironment(videoLoader: videoLoader, videoManager: videoManager, store: store, ytAuth: ytAuth)
    }

    private var showsWelcome: Bool { !hasEntered && !ytAuth.isSignedIn }

    @ViewBuilder
    private var mainWindow: some View {
        if showsWelcome {
            WelcomeView(continueAsGuest: enterAsGuest)
                .environment(ytAuth)
        } else {
            ContentView(selectedTab: $selectedTab)
                .modifier(sharedEnvironment)
                .onAppear { hasEntered = true }
                .onChange(of: ytAuth.sessionID) { videoManager.stopRadioIfAccountChanged() }
                .task { await coldLaunchLoad() }
        }
    }

    private func enterAsGuest() {
        ytAuth.cancelSignIn()
        selectedTab = .search
        hasEntered = true
    }

    #if !os(tvOS)
    @CommandsBuilder
    private var tabCommands: some Commands {
        if !showsWelcome {
            AppCommands(selectedTab: $selectedTab)
        }
    }
    #endif

    private func coldLaunchLoad() async {
        if ytAuth.isSignedIn {
            // Restore TV OAuth before loading Home shelves and library.
            if let token = try? await ytAuth.validAccessToken() {
                await InnerTubeAPI.shared.setAuthToken(token)
            }
            await store.refresh()
        }
        await videoLoader.loadRecommendationsIfNeeded()

        if videoManager.currentVideo == nil,
           let mostRecentVideo = videoLoader.getMostRecentHistoryVideo() {
            videoManager.stageVideo(mostRecentVideo)
        }
    }

    #if os(macOS)
    private var macOSScene: some Scene {
        Window("Cathode", id: "main") {
            mainWindow
                // macOS never suspends the app, but googlevideo URLs expire on
                // the server regardless (~6h) — a player left paused overnight
                // is just as dead as on iOS. scenePhase stays .active while any
                // window is visible, so app re-activation is the signal here.
                .onReceive(NotificationCenter.default.publisher(
                    for: NSApplication.didBecomeActiveNotification
                )) { _ in
                    videoManager.restorePlaybackAfterActivation()
                }
        }
        .commands { tabCommands }
    }

    private var macOSPlayerScene: some Scene {
        Window("Media Player", id: "media-player") {
            Group {
                if let radio = videoManager.radio {
                    MusicPlayerView(radio: radio)
                } else {
                    AVPlayerViewMac()
                }
            }
            .modifier(sharedEnvironment)
            .onDisappear { videoManager.playerDidDisappear() }
        }
        .restorationBehavior(.disabled)
    }
    #endif

    #if os(iOS)
    private var iOSScene: some Scene {
        WindowGroup {
            mainWindow
                .onChange(of: scenePhase) { _, phase in
                    if phase == .background {
                        videoManager.prepareForBackground()
                    } else if phase == .inactive {
                        videoManager.persistCurrentTime()
                    } else if phase == .active {
                        videoManager.restorePlaybackAfterActivation()
                    }
                }
        }
        .commands { tabCommands }
    }
    #endif

    #if os(tvOS)
    private var tvOSScene: some Scene {
        WindowGroup {
            mainWindow
                .onChange(of: scenePhase) { _, phase in
                    if phase == .background {
                        videoManager.prepareForBackground()
                    } else if phase == .active {
                        videoManager.restorePlaybackAfterActivation()
                    }
                }
                .onOpenURL { url in
                    handleTopShelfURL(url)
                }
        }
    }

    private func handleTopShelfURL(_ url: URL) {
        guard let deepLink = TopShelfDeepLink.parse(url) else { return }
        if showsWelcome { enterAsGuest() }
        videoManager.setVideo(Video(id: deepLink.itemID, title: "", channelTitle: ""),
                              autoPlay: deepLink.action == .play)
    }
    #endif

    init() {
        if hasEntered && !ytAuth.isSignedIn {
            _selectedTab = State(initialValue: .search)
        }
        TipStore.start()
        AVPlayer.isObservationEnabled = true

        #if !os(macOS)
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .moviePlayback)
        try? session.setActive(true)
        #endif
    }
}
