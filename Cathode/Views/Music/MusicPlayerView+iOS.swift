#if os(iOS)
import AVFoundation
import SwiftUI

struct MusicPlayerView: View {
    let radio: MusicRadio
    private var engine: MusicPlaybackEngine { radio.engine }
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showingQueue = false
    @State private var seeking: Double?

    var body: some View {
        GeometryReader { proxy in
            let wide = proxy.size.width > proxy.size.height && proxy.size.width >= 550
            let compact = proxy.size.height < 640
            VStack(spacing: 0) {
                Button { dismiss() } label: {
                    Capsule().fill(.white.opacity(0.32)).frame(width: 60, height: 4)
                        .frame(width: 100, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Minimize player")
                .gesture(DragGesture().onEnded { if $0.translation.height > 35 { dismiss() } })
                // Center 9 points below the safe area without moving the stage.
                .offset(y: -min(13, proxy.safeAreaInsets.top))

                if wide {
                    HStack(spacing: 30) {
                        stage(landscape: true)
                        playback(compact: true).frame(width: min(390, proxy.size.width * 0.4))
                    }
                } else {
                    stage(landscape: false)
                    playback(compact: compact)
                        .padding(.top, compact ? 8 : 22)
                        .padding(.bottom, compact ? 12 : min(68, proxy.size.height * 0.07))
                }
            }
            .padding(.horizontal, min(34, proxy.size.width * 0.08))
            .frame(maxWidth: wide ? 1050 : 570)
            .frame(maxWidth: .infinity)
            .background {
                MusicArtwork(item: radio.current, size: max(proxy.size.width, proxy.size.height) + 180)
                    .blur(radius: 105)
                    .overlay(LinearGradient(colors: [.black.opacity(0.37), .black.opacity(0.8)],
                                            startPoint: .top, endPoint: .bottom))
                    .ignoresSafeArea()
            }
        }
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .foregroundStyle(.white)
        .buttonStyle(.plain)
        .onChange(of: radio.current.id) { seeking = nil }
        .accessibilityAction(.escape) { dismiss() }
    }

    // Keep the same artwork, title and buttons alive in both positions. The
    // stage reserves its full height so the transport never moves with them.
    private func stage(landscape: Bool) -> some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let height = proxy.size.height
            let compactSide = min(70, width * 0.2)
            let headerHeight = max(60, compactSide)
            let artSpace = max(1, height - 82)
            let side = min(width, artSpace)
            let shrink = !engine.isPlaying && !engine.isSetting && !reduceMotion
            let coverSize = showingQueue ? compactSide : side * (shrink ? 0.76 : 1)
            let inset = showingQueue ? compactSide + 13 : 0

            ZStack(alignment: .topLeading) {
                ZStack {
                    if showingQueue {
                        queue
                            .padding(.top, headerHeight + (landscape ? 10 : 22))
                            .transition(.offset(y: height - headerHeight).combined(with: .opacity))
                    }
                }
                .frame(width: width, height: height)
                .clipped()
                MusicArtwork(item: radio.current, size: side, isPlayerCover: true)
                    .shadow(color: .black.opacity(0.28), radius: 15, y: 10)
                    .scaleEffect(coverSize / side)
                    .position(x: showingQueue ? compactSide / 2 : width / 2,
                              y: showingQueue ? headerHeight / 2 : artSpace / 2)
                    .animation(reduceMotion ? nil : .smooth(duration: 0.32), value: shrink)
                    .accessibilityHidden(true)
                    .allowsHitTesting(false)
                trackHeader
                    .frame(width: max(1, width - inset), height: headerHeight)
                    .offset(x: inset, y: showingQueue ? 0 : height - headerHeight)
            }
            .frame(width: width, height: height, alignment: .topLeading)
        }
    }

    private var trackHeader: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                Text(radio.current.title)
                    .font(.system(size: showingQueue ? 17 : 20, weight: .semibold))
                Text(radio.current.artist)
                    .font(.system(size: showingQueue ? 15 : 19))
                    .foregroundStyle(.white.opacity(0.63))
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            Button {
                withAnimation(reduceMotion ? nil : .spring(duration: 0.47, bounce: 0.08)) {
                    showingQueue.toggle()
                }
            } label: {
                Image(systemName: "list.bullet")
                    .foregroundStyle(showingQueue ? .black.opacity(0.78) : .white)
                    .frame(width: 38, height: 38)
                    .background(.white.opacity(showingQueue ? 0.78 : 0), in: Circle())
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel(showingQueue ? "Hide queue" : "Show queue")
        }
        .font(.system(size: 21, weight: .medium))
    }

    private var queue: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 11) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Up Next").font(.headline)
                    Text(radio.title).font(.subheadline).foregroundStyle(.white.opacity(0.65))
                        .lineLimit(2)
                }
                .padding(.bottom, 5)
                ForEach(radio.upcoming) { item in
                    Button {
                        guard let index = radio.upcoming.firstIndex(where: { $0.id == item.id }) else { return }
                        radio.advance(to: index)
                    } label: {
                        HStack(spacing: 12) {
                            MusicArtwork(item: item, size: 48)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.title).font(.body)
                                Text(item.artist).font(.subheadline).foregroundStyle(.white.opacity(0.62))
                            }
                            .lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                    }
                }
                if radio.isLoading && radio.upcoming.isEmpty { MusicQueuePlaceholder() }
            }
            .padding(.bottom, 24)
        }
        .id(radio.current.id)
        .scrollIndicators(.hidden)
        .mask(LinearGradient(stops: [.init(color: .black, location: 0.91),
                                      .init(color: .clear, location: 1)], startPoint: .top, endPoint: .bottom))
    }

    private func playback(compact: Bool) -> some View {
        VStack(spacing: compact ? 10 : 22) {
            if let error = engine.playbackError {
                Text(error).font(.caption).lineLimit(2)
                Button("Retry Playback", action: engine.retryPlayback)
            } else {
                scrubber
            }
            HStack {
                TrackSkipButton(forward: false) { radio.previous() }
                    .disabled(radio.history.isEmpty)
                Spacer()
                Button(action: engine.togglePlayPause) {
                    PlaybackToggleLabel(isPlaying: !engine.isSetting && engine.isPlaying)
                        .font(.system(size: 40))
                        .frame(width: 54, height: 54)
                }
                .disabled(engine.isSetting || engine.playbackError != nil)
                Spacer()
                TrackSkipButton(forward: true) { radio.advance() }
                    .disabled(radio.upcoming.isEmpty)
            }
            .font(.system(size: 32))
            .labelStyle(.iconOnly)
            .frame(maxWidth: 262)
            if radio.failed { Button(radio.current.isPlaylist ? "Retry Mix" : "Retry Radio") { radio.refill() } }
        }
    }

    private var scrubber: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let duration = engine.duration
            let end = duration.isFinite && !engine.isSetting ? max(0, duration) : 0
            let now = engine.position
            let time = seeking ?? (now.isFinite ? min(end, max(0, now)) : 0)
            VStack(spacing: 0) {
                GeometryReader { proxy in
                    let width = max(1, proxy.size.width)
                    Capsule().fill(.white.opacity(0.23))
                        .overlay(alignment: .leading) {
                            Rectangle().fill(.white.opacity(0.53))
                                .frame(width: width * time / max(end, 1))
                        }
                        .clipShape(Capsule())
                        .modifier(PlaybackLoadingPulse(isLoading: engine.isSetting))
                        .frame(height: seeking == nil ? 7 : 12)
                        .frame(maxHeight: .infinity)
                        .contentShape(Rectangle())
                        .gesture(DragGesture(minimumDistance: 0)
                            .onChanged { seeking = end * min(1, max(0, $0.location.x / width)) }
                            .onEnded { _ in
                                if let seeking { seek(to: seeking) }
                                seeking = nil
                            })
                }
                .frame(height: 30)
                HStack {
                    Text(Duration.seconds(time).formatted(.time(pattern: .minuteSecond)))
                    Spacer()
                    Text("−" + Duration.seconds(max(0, end - time)).formatted(.time(pattern: .minuteSecond)))
                }
                .font(.caption.weight(.medium)).monospacedDigit()
                .redacted(reason: end == 0 ? .placeholder : [])
            }
            .foregroundStyle(.white.opacity(0.55))
            .disabled(end == 0)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Playback position")
            .accessibilityValue(Duration.seconds(time).formatted(.time(pattern: .minuteSecond)))
            .accessibilityAdjustableAction { direction in
                seek(to: min(end, max(0, time + (direction == .increment ? 10 : -10))))
            }
        }
    }

    private func seek(to seconds: Double) {
        engine.seek(to: seconds)
    }
}

private struct TrackSkipButton: View {
    let forward: Bool
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var trigger = 0

    var body: some View {
        Button {
            if !reduceMotion { trigger += 1 }
            action()
        } label: {
            Image(systemName: "play.fill")
                .resizable()
                .frame(width: 21, height: 24)
                .keyframeAnimator(initialValue: CGFloat.zero, trigger: trigger) { triangle, progress in
                    // One triangle exits as its replacement enters from the other side.
                    ZStack {
                        triangle.scaleEffect(progress, anchor: .leading)
                            .offset(x: -10.5)
                        triangle.offset(x: 21 * (progress - 0.5))
                        triangle.scaleEffect(1 - progress, anchor: .trailing)
                            .offset(x: 10.5)
                    }
                } keyframes: { _ in
                    MoveKeyframe(0)
                    CubicKeyframe(1, duration: 0.32)
                }
                .scaleEffect(x: forward ? 1 : -1, y: 1)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(forward ? "Next" : "Previous")
    }
}
#endif
