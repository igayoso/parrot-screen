import SwiftUI
import AVKit
import os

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

    @State private var driver = VideoDriver()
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
                PlayerSurface(player: driver.player)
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
                // TEMP debug: what the player is doing (remove once playback works).
                Text(driver.status(audioTime: time, offset: offset, isPlaying: isPlaying))
                    .font(Theme.Typography.mono(10))
                    .foregroundStyle(Theme.Colors.ink3)
                    .textSelection(.enabled)
            }
        }
        .padding(.horizontal, Theme.Metrics.pad)
        .padding(.vertical, 8)
        .onAppear {
            driver.load(url)
            driver.update(target: time - offset, playing: isPlaying, rate: rate, force: true)
        }
        .onDisappear { driver.player.pause() }
        .onChange(of: url) { _, newURL in
            driver.load(newURL)
            driver.update(target: time - offset, playing: isPlaying, rate: rate, force: true)
        }
        // Paused: every move is a seek (scrubbing, a clicked line). Playing:
        // the video runs on its own clock, corrected only on real drift.
        .onChange(of: time) { _, newTime in
            driver.update(target: newTime - offset, playing: isPlaying, rate: rate, force: !isPlaying)
        }
        .onChange(of: isPlaying) { _, playing in
            driver.update(target: time - offset, playing: playing, rate: rate, force: true)
        }
        .onChange(of: rate) { _, newRate in
            driver.update(target: time - offset, playing: isPlaying, rate: newRate, force: false)
        }
    }
}

/// Keeps an AVPlayer in step with the audio. One seek at a time: while a seek
/// is in flight the newest wish waits, and playback starts only once the seek
/// lands. (Re-seeking on every audio tick kept the video parked: each seek
/// restarts the player, so it never got to play.)
@MainActor
final class VideoDriver {
    let player = AVPlayer()
    private static let log = Logger(subsystem: "com.lt3.parrotscreen", category: "screen-player")
    private var statusObservation: NSKeyValueObservation?
    private var seeking = false
    private var lastSeek = Date.distantPast
    /// The newest wish that came in while a seek was in flight.
    private var pending: (target: Double, playing: Bool, rate: Float)?

    /// Drift tolerated while playing before the video is pulled back.
    static let maxDrift: Double = 1.0
    /// After a seek, give playback this long before judging drift again.
    static let settle: TimeInterval = 1.5

    init() {
        player.isMuted = true
        player.actionAtItemEnd = .pause
        player.automaticallyWaitsToMinimizeStalling = false
    }

    func load(_ url: URL) {
        let item = AVPlayerItem(url: url)
        statusObservation = item.observe(\.status) { item, _ in
            Self.log.log("item status \(item.status.rawValue, privacy: .public) duration \(item.duration.seconds, privacy: .public) error \(item.error?.localizedDescription ?? "none", privacy: .public)")
        }
        player.replaceCurrentItem(with: item)
        Self.log.log("load \(url.lastPathComponent, privacy: .public)")
        seeking = false
        pending = nil
        lastSeek = .distantPast
    }

    func update(target rawTarget: Double, playing: Bool, rate: Float, force: Bool) {
        updates += 1
        let target = max(0, rawTarget)
        if seeking {
            pending = (target, playing, rate)
            return
        }
        let current = player.currentTime().seconds
        let drift = current.isFinite ? abs(current - target) : .infinity
        let settled = Date().timeIntervalSince(lastSeek) > Self.settle
        if force || (settled && drift > Self.maxDrift) {
            seek(to: target, playing: playing, rate: rate)
        } else {
            apply(playing: playing && rawTarget >= 0, rate: rate)
        }
    }

    private func seek(to target: Double, playing: Bool, rate: Float) {
        Self.log.log("seek to \(target, privacy: .public) playing \(playing, privacy: .public)")
        seeking = true
        lastSeek = Date()
        lastEvent = String(format: "seek→%.1f", target)
        player.pause()
        let tolerance = playing ? CMTime(seconds: 0.1, preferredTimescale: 600) : .zero
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                    toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] finished in
            Self.log.log("seek landed finished=\(finished, privacy: .public)")
            Task { @MainActor in self?.seekLanded(target: target, playing: playing, rate: rate) }
        }
    }

    private func seekLanded(target: Double, playing: Bool, rate: Float) {
        seeking = false
        lastEvent = String(format: "landed %.1f", target)
        guard let next = pending else {
            apply(playing: playing, rate: rate)
            return
        }
        pending = nil
        // A newer position came in mid-seek. Paused, go to it exactly;
        // playing, only if it's really elsewhere.
        if !next.playing || abs(next.target - target) > Self.maxDrift {
            seek(to: next.target, playing: next.playing, rate: next.rate)
        } else {
            apply(playing: next.playing, rate: next.rate)
        }
    }

    private(set) var lastEvent = "none"
    private var updates = 0

    func status(audioTime: TimeInterval, offset: TimeInterval, isPlaying: Bool) -> String {
        let item = player.currentItem
        let itemStatus = ["unknown", "ready", "failed"][min(2, item?.status.rawValue ?? 0)]
        let control = ["paused", "waiting", "playing"][min(2, player.timeControlStatus.rawValue)]
        let waiting = player.reasonForWaitingToPlay?.rawValue ?? "-"
        return String(format: "audio %.1f playing=%@ | video %.1f/%.1f item=%@ ctl=%@ rate=%.1f wait=%@ seeking=%@ pending=%@ upd=%ld | %@%@",
                      audioTime, isPlaying ? "y" : "n",
                      player.currentTime().seconds, item?.duration.seconds ?? -1,
                      itemStatus, control, player.rate, waiting,
                      seeking ? "y" : "n", pending == nil ? "n" : "y", updates, lastEvent,
                      item?.error.map { " ERR " + $0.localizedDescription } ?? "")
    }

    private func apply(playing: Bool, rate: Float) {
        lastEvent = "apply(\(playing ? "play" : "pause") x\(rate))"
        Self.log.log("apply playing \(playing, privacy: .public) rate \(rate, privacy: .public) player rate \(self.player.rate, privacy: .public) control \(self.player.timeControlStatus.rawValue, privacy: .public) at \(self.player.currentTime().seconds, privacy: .public)")
        if playing, rate > 0 {
            if player.rate != rate { player.playImmediately(atRate: rate) }
        } else if player.rate != 0 {
            player.pause()
        }
    }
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
