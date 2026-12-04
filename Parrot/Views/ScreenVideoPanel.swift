import SwiftUI
import AVKit

/// Parrot Screen: the call's screen recording on the meeting page, driven by
/// the audio player bar. It has no controls of its own: play, pause, the
/// scrubber, speed and clicking a transcript line all move it, because they
/// all move `time`.
struct ScreenVideoPanel: View {
    let url: URL
    /// Seconds into the audio where the video starts.
    let offset: TimeInterval
    /// The audio player's position.
    let time: TimeInterval
    let isPlaying: Bool
    let rate: Float

    @State private var player = AVPlayer()
    @State private var expanded = true

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                expanded.toggle()
            } label: {
                Label(expanded ? "Hide screen" : "Show screen",
                      systemImage: expanded ? "chevron.down" : "chevron.right")
                    .font(.appCaption)
                    .foregroundStyle(Theme.Colors.ink2)
            }
            .buttonStyle(.plain)

            if expanded {
                PlayerSurface(player: player)
                    .aspectRatio(16 / 10, contentMode: .fit)
                    .frame(maxWidth: .infinity, maxHeight: 320)
                    .background(Theme.Colors.chip)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Metrics.radius))
                    .overlay(alignment: .center) {
                        // Only for a video that started mid-call (camera on later).
                        if offset >= 1, time < offset {
                            Text("Screen recording starts at \(Int(offset)) s")
                                .font(.appCaption)
                                .foregroundStyle(Theme.Colors.ink3)
                        }
                    }
            }
        }
        .padding(.horizontal, Theme.Metrics.pad)
        .padding(.vertical, 8)
        .onAppear {
            player.isMuted = true
            player.actionAtItemEnd = .pause
            player.replaceCurrentItem(with: AVPlayerItem(url: url))
            sync(force: true)
        }
        .onDisappear { player.pause() }
        .onChange(of: url) { _, newURL in
            player.replaceCurrentItem(with: AVPlayerItem(url: newURL))
            sync(force: true)
        }
        // Paused: every change is a seek (scrubbing, a clicked line). Playing:
        // the video runs on its own clock and is pulled back only on drift.
        .onChange(of: time) { _, _ in sync(force: !isPlaying) }
        .onChange(of: isPlaying) { _, _ in sync(force: true) }
        .onChange(of: rate) { _, _ in sync(force: false) }
    }

    private func sync(force: Bool) {
        let target = max(0, time - offset)
        let current = player.currentTime().seconds
        if force || !current.isFinite || abs(current - target) > Self.maxDrift {
            let tolerance = isPlaying ? CMTime(seconds: 0.1, preferredTimescale: 600) : .zero
            player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                        toleranceBefore: tolerance, toleranceAfter: tolerance)
        }
        if isPlaying, time >= offset {
            if player.rate != rate { player.rate = rate }
        } else if player.rate != 0 {
            player.pause()
        }
    }

    /// How far the video may wander from the audio before it's pulled back.
    static let maxDrift: Double = 0.4
}

/// AVPlayerView without its own controls: the audio bar is the one control.
private struct PlayerSurface: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .none
        view.videoGravity = .resizeAspect
        // No Live Text / subject-lifting button over the call.
        view.allowsVideoFrameAnalysis = false
        view.player = player
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player { view.player = player }
    }
}
