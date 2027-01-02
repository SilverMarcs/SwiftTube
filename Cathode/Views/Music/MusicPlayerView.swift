import SwiftUI
import AVFoundation

#if !os(iOS)
struct MusicPlayerView: View {
    let radio: MusicRadio
    private var engine: MusicPlaybackEngine { radio.engine }
    @State private var showingQueue = false
    @State private var seeking: Double?

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let height = geometry.size.height
            let horizontal = width > height && width >= 550
            let side = max(90, min(horizontal ? width * 0.43 : width - 56,
                                   horizontal ? height - 92 : height * 0.45))
            VStack(spacing: 14) {
                HStack {
                    Text(radio.title).font(.subheadline.bold()).lineLimit(1)
                        .frame(maxWidth: .infinity)
                }
                let layout = horizontal ? AnyLayout(HStackLayout(spacing: 32)) : AnyLayout(VStackLayout(spacing: 22))
                layout {
                    MusicArtwork(item: radio.current, size: side, isPlayerCover: true)
                        .shadow(color: .black.opacity(0.35), radius: 16, y: 10)
                    controls.frame(maxWidth: 450)
                }
                .frame(maxHeight: .infinity)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 12)
            .frame(width: width, height: height)
            .background {
                MusicArtwork(item: radio.current, size: max(width, height) + 100)
                    .blur(radius: 70)
                    .overlay(LinearGradient(colors: [.black.opacity(0.4), .black.opacity(0.9)],
                                            startPoint: .top, endPoint: .bottom))
                    .ignoresSafeArea()
            }
        }
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .onChange(of: radio.current.id) { seeking = nil }
        .sheet(isPresented: $showingQueue) { queue }
        #if os(macOS)
        .frame(minWidth: 400, minHeight: 600)
        .navigationTitle(radio.current.title)
        #endif
    }

    private var controls: some View {
        VStack(spacing: 18) {
            HStack {
                VStack(alignment: .leading) {
                    Text(radio.current.title).font(.title2.bold()).lineLimit(1)
                    Text(radio.current.artist).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
            }
            if let error = engine.playbackError {
                Button("Retry Playback", action: engine.retryPlayback)
                Text(error).font(.caption).lineLimit(2)
            } else {
                #if !os(tvOS)
                scrubber
                #endif
            }
            HStack(spacing: 34) {
                Button("Previous", systemImage: "backward.fill") { radio.previous() }
                    .disabled(radio.history.isEmpty)
                Button(action: engine.togglePlayPause) {
                    PlaybackToggleLabel(isPlaying: !engine.isSetting && engine.isPlaying)
                        .font(.largeTitle)
                        .frame(width: 54, height: 54)
                }
                .disabled(engine.isSetting || engine.playbackError != nil)
                Button("Next", systemImage: "forward.fill") { radio.advance() }
                    .disabled(radio.upcoming.isEmpty)
            }
            .labelStyle(.iconOnly)
            .font(.title2)
            #if !os(tvOS)
            .buttonStyle(.plain)
            #endif
            if radio.failed {
                Button("Retry Radio") { radio.refill() }
            }
            Button("Up Next", systemImage: "list.bullet") { showingQueue = true }
                .buttonStyle(.bordered)
        }
    }

    #if !os(tvOS)
    private var scrubber: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let duration = engine.duration
            let end = duration.isFinite && !engine.isSetting ? max(0, duration) : 0
            let now = engine.position
            let time = seeking ?? (now.isFinite ? min(end, max(0, now)) : 0)
            VStack(spacing: 3) {
                Slider(value: Binding(get: { time }, set: { seeking = $0 }), in: 0...max(end, 1)) { editing in
                    if !editing, let seeking {
                        engine.seek(to: seeking)
                        self.seeking = nil
                    }
                }
                .disabled(end == 0)
                .tint(.white)
                .modifier(PlaybackLoadingPulse(isLoading: engine.isSetting))
                HStack {
                    Text(Duration.seconds(time).formatted(.time(pattern: .minuteSecond)))
                    Spacer()
                    Text(Duration.seconds(end).formatted(.time(pattern: .minuteSecond)))
                }
                .monospacedDigit().font(.caption).foregroundStyle(.secondary)
                .redacted(reason: end == 0 ? .placeholder : [])
            }
        }
    }
    #endif

    private var queue: some View {
        NavigationStack {
            List {
                Section("Now Playing") { MusicRow(item: radio.current) }
                Section(radio.title) {
                    ForEach(radio.upcoming) { item in
                        Button {
                            guard let index = radio.upcoming.firstIndex(where: { $0.id == item.id }) else { return }
                            radio.advance(to: index)
                            showingQueue = false
                        } label: { MusicRow(item: item) }
                    }
                    if radio.isLoading && radio.upcoming.isEmpty { MusicQueuePlaceholder() }
                    if radio.failed { Button(radio.current.isPlaylist ? "Retry Mix" : "Retry Radio") { radio.refill() } }
                }
            }
            .platformTopBar("Up Next") {
                Button("Done") { showingQueue = false }
            }
        }
        #if os(macOS)
        .frame(minWidth: 380, minHeight: 450)
        #endif
    }
}
#endif
