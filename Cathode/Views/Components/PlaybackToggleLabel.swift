import SwiftUI

struct PlaybackToggleLabel: View {
    let isPlaying: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Image(systemName: isPlaying ? "pause.fill" : "play.fill")
            .scaleEffect(1.05)
            .contentTransition(.symbolEffect(.replace.magic(fallback: .replace)))
            .animation(reduceMotion ? nil : .default, value: isPlaying)
            .accessibilityLabel(isPlaying ? "Pause" : "Play")
    }
}

struct PlaybackLoadingPulse: ViewModifier {
    let isLoading: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        if isLoading && !reduceMotion {
            content.phaseAnimator([false, true]) { bar, dim in
                bar.opacity(dim ? 0.45 : 1)
            } animation: { _ in
                .easeInOut(duration: 0.85)
            }
        } else {
            content
        }
    }
}
