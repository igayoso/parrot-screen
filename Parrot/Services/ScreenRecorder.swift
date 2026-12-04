import Foundation
import AppKit
import AVFoundation
import ScreenCaptureKit
import os

/// Parrot Screen: records the screen beside a call's two audio tracks.
///
/// Video only (the audio is already on disk as the "Them" and "Me" .caf files),
/// HEVC at a few frames a second, written as a fragmented .mov so a crash
/// mid-call still leaves a playable file. By default it records only the call
/// app's windows (Zoom, Teams, the browser running Meet), so other windows and
/// notifications stay out; Parrot's own windows are never in it.
///
/// Timing: ScreenCaptureKit stamps frames on the host clock, the same clock as
/// `systemUptime`, which is what the audio files start from
/// (`AudioCaptureManager.captureOrigin`). `startOffset` is how far into the
/// audio the first frame lands; playback shows video time = audio time − offset.
final class ScreenRecorder: NSObject, SCStreamOutput, SCStreamDelegate {

    static let enabledKey = "screenRecordingEnabled"
    static let scopeKey = "screenRecordingScope"
    static let whenKey = "screenRecordingWhen"
    static let cameraPollSeconds: Double = 3

    enum When: String, CaseIterable {
        /// Default: only once a camera is on (a video call), so audio-only
        /// calls (WhatsApp, phone) get no video.
        case camera
        case always
    }

    enum Scope: String, CaseIterable {
        /// Only the windows of the app holding the mic; the whole screen when
        /// no call app is found (an in-person meeting, a manual start).
        case callApp
        case display
    }

    /// Smooth enough for faces and screen shares, still small on disk
    /// (roughly 0.3–0.7 GB an hour at 1080p).
    static let framesPerSecond: Int32 = 10
    static let maxWidth = 1920

    private static let log = Logger(subsystem: "com.lt3.parrotscreen", category: "screen")

    private(set) var outputURL: URL?
    /// Seconds from the audio's start to the first video frame.
    private(set) var startOffset: TimeInterval = 0
    /// What was captured, for the log and the meeting page.
    private(set) var capturedDescription = ""

    private var stream: SCStream?
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var origin: TimeInterval = 0
    private var sessionStarted = false
    private var lastPTS: CMTime = .invalid
    private var droppedFrames = 0
    private var framesWritten = 0
    /// Every writer touch happens here: frames arrive on it, stop() hops onto it.
    private let queue = DispatchQueue(label: "com.lt3.parrotscreen.screen", qos: .userInitiated)

    // MARK: - Permission

    static var hasPermission: Bool { CGPreflightScreenCaptureAccess() }

    /// Shows macOS's Screen Recording prompt (once; after that, System Settings).
    @discardableResult
    static func requestPermission() -> Bool { CGRequestScreenCaptureAccess() }

    // MARK: - Start

    /// - Parameters:
    ///   - origin: `systemUptime` at which the audio tracks start.
    ///   - callApps: bundle ids holding the mic, from `CallDetector`.
    func start(origin: TimeInterval, callApps: [String], scope: Scope, in directory: URL, timestamp: String) async throws {
        self.origin = origin
        sessionStarted = false
        lastPTS = .invalid
        droppedFrames = 0
        framesWritten = 0
        startOffset = 0

        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            throw ScreenRecorderError.permissionDenied
        }

        let callAppsFound = scope == .callApp
            ? content.applications.filter { app in callApps.contains { Self.matches(callID: $0, appID: app.bundleIdentifier) } }
            : []
        let display = Self.display(for: callAppsFound, in: content) ?? content.displays.first
        guard let display else { throw ScreenRecorderError.noDisplay }

        // Best: the call window alone, cropped to its size, even when other
        // windows cover it. Then the call app's windows on the full screen,
        // then the whole screen.
        let pids = Set(callAppsFound.map(\.processID))
        let candidates = content.windows.filter {
            $0.isOnScreen && $0.windowLayer == 0
                && $0.frame.width >= Self.minWindowSide && $0.frame.height >= Self.minWindowSide
                && ($0.owningApplication.map { pids.contains($0.processID) } ?? false)
        }
        let best = Self.bestWindow(candidates.map { (title: $0.title ?? "", area: $0.frame.width * $0.frame.height) })
            .map { candidates[$0] }

        let filter: SCContentFilter
        let captureSize: CGSize
        if let window = best {
            filter = SCContentFilter(desktopIndependentWindow: window)
            captureSize = window.frame.size
            capturedDescription = "window \"\(window.title ?? "")\" of \(window.owningApplication?.applicationName ?? "?")"
        } else if !callAppsFound.isEmpty {
            filter = SCContentFilter(display: display, including: callAppsFound, exceptingWindows: [])
            captureSize = CGSize(width: display.width, height: display.height)
            capturedDescription = callAppsFound.map(\.applicationName).joined(separator: ", ")
        } else {
            let own = content.applications.filter { $0.bundleIdentifier == Bundle.main.bundleIdentifier }
            filter = SCContentFilter(display: display, excludingApplications: own, exceptingWindows: [])
            captureSize = CGSize(width: display.width, height: display.height)
            capturedDescription = "whole screen"
        }

        let size = Self.pixelSize(points: captureSize, scale: Self.backingScale(of: display.displayID))
        let config = SCStreamConfiguration()
        config.width = size.width
        config.height = size.height
        config.minimumFrameInterval = CMTime(value: 1, timescale: Self.framesPerSecond)
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.showsCursor = true
        config.queueDepth = 6
        config.capturesAudio = false

        let url = directory.appendingPathComponent("screen_\(timestamp).mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        // Fragments: what was written before a crash stays playable.
        writer.movieFragmentInterval = CMTime(seconds: 10, preferredTimescale: 600)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: size.width,
            AVVideoHeightKey: size.height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: Self.bitRate(width: size.width, height: size.height),
                AVVideoExpectedSourceFrameRateKey: Self.framesPerSecond,
                AVVideoMaxKeyFrameIntervalDurationKey: 10,
            ],
        ])
        input.expectsMediaDataInRealTime = true
        guard writer.canAdd(input) else { throw ScreenRecorderError.writerFailed("can't add video input") }
        writer.add(input)
        guard writer.startWriting() else {
            throw ScreenRecorderError.writerFailed(writer.error?.localizedDescription ?? "startWriting failed")
        }

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        queue.sync {
            self.writer = writer
            self.input = input
        }
        do {
            try await stream.startCapture()
        } catch {
            queue.sync { writer.cancelWriting(); self.writer = nil; self.input = nil }
            try? FileManager.default.removeItem(at: url)
            throw error
        }
        self.stream = stream
        outputURL = url
        Self.log.log("screen recording: \(self.capturedDescription, privacy: .public) at \(size.width, privacy: .public)×\(size.height, privacy: .public), \(Self.framesPerSecond, privacy: .public) fps")
    }

    // MARK: - Stop

    /// Finishes the file. Returns its URL, or nil when no frame was written.
    /// A recording is under way. Cleared the moment stop() begins, so two
    /// callers can't both finish the same file.
    var isRunning: Bool { stream != nil }

    func stop() async -> URL? {
        if let stream {
            self.stream = nil
            try? await stream.stopCapture()
        }
        let url = outputURL
        outputURL = nil
        let result: URL? = await withCheckedContinuation { cont in
            queue.async {
                guard let writer = self.writer, let input = self.input else { cont.resume(returning: nil); return }
                self.writer = nil
                self.input = nil
                guard self.sessionStarted, writer.status == .writing else {
                    writer.cancelWriting()
                    if let url { try? FileManager.default.removeItem(at: url) }
                    cont.resume(returning: nil)
                    return
                }
                input.markAsFinished()
                // A still screen sends no frames: end at "now" so the video runs
                // as long as the call, holding its last frame.
                let now = CMClockGetTime(CMClockGetHostTimeClock())
                writer.endSession(atSourceTime: CMTimeMaximum(now, self.lastPTS))
                writer.finishWriting {
                    if writer.status != .completed {
                        Self.log.error("screen recording didn't finish: \(writer.error?.localizedDescription ?? "?", privacy: .public)")
                    }
                    cont.resume(returning: writer.status == .completed ? url : nil)
                }
            }
        }
        Self.log.log("screen recording stopped: \(self.framesWritten, privacy: .public) frames written, \(self.droppedFrames, privacy: .public) dropped, file \(result == nil ? "discarded" : "saved", privacy: .public)")
        return result
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid, Self.isCompleteFrame(sampleBuffer),
              let writer, let input, writer.status == .writing else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        if !sessionStarted {
            writer.startSession(atSourceTime: pts)
            sessionStarted = true
            startOffset = max(0, pts.seconds - origin)
        }
        if input.isReadyForMoreMediaData {
            input.append(sampleBuffer)
            lastPTS = pts
            framesWritten += 1
        } else {
            droppedFrames += 1
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Self.log.error("screen stream stopped: \(error.localizedDescription, privacy: .public)")
    }

    // MARK: - Pure helpers (checked by --profile-test)

    /// Smaller windows are toolbars, pickers and popovers, not the call.
    static let minWindowSide: CGFloat = 240

    /// Words in a call window's title ("Meet - abc-defg-hij", "Zoom Meeting").
    static let callTitleWords = ["meet", "zoom", "teams", "webex", "facetime", "huddle", "whereby", "jitsi", "call", "meeting"]

    /// Which window is the call: a title with a call word wins (so Meet's
    /// window beats your other Chrome windows), then the biggest.
    static func bestWindow(_ windows: [(title: String, area: CGFloat)]) -> Int? {
        func titled(_ title: String) -> Bool {
            let t = title.lowercased()
            return callTitleWords.contains { word in
                t.range(of: "\\b\(word)\\b", options: .regularExpression) != nil
            }
        }
        return windows.indices.max { a, b in
            let ta = titled(windows[a].title), tb = titled(windows[b].title)
            if ta != tb { return !ta }
            return windows[a].area < windows[b].area
        }
    }

    /// Whether a mic-holding process belongs to an app: the same id, or a
    /// helper of it ("com.google.Chrome.helper" → "com.google.Chrome").
    static func matches(callID: String, appID: String) -> Bool {
        guard !callID.isEmpty, !appID.isEmpty else { return false }
        return callID == appID || callID.hasPrefix(appID + ".") || appID.hasPrefix(callID + ".")
    }

    /// Pixels to capture: the display at its backing scale, capped at
    /// `maxWidth`, even numbers (the encoder wants them).
    static func pixelSize(points: CGSize, scale: CGFloat) -> (width: Int, height: Int) {
        guard points.width > 0, points.height > 0 else { return (2, 2) }
        var w = points.width * max(scale, 1)
        var h = points.height * max(scale, 1)
        if w > CGFloat(maxWidth) {
            h *= CGFloat(maxWidth) / w
            w = CGFloat(maxWidth)
        }
        let even = { (v: CGFloat) in max(2, Int(v.rounded()) & ~1) }
        return (even(w), even(h))
    }

    /// ~1 Mbit/s at 1080p and 10 fps (HEVC): text on shared slides stays sharp.
    static func bitRate(width: Int, height: Int) -> Int {
        max(300_000, Int(Double(width * height) * 0.5))
    }

    // MARK: - Private

    private static func isCompleteFrame(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int,
              let status = SCFrameStatus(rawValue: raw) else { return false }
        return status == .complete
    }

    /// The display showing most of the call app's windows.
    private static func display(for apps: [SCRunningApplication], in content: SCShareableContent) -> SCDisplay? {
        guard !apps.isEmpty else { return nil }
        let pids = Set(apps.map(\.processID))
        let windows = content.windows.filter {
            $0.isOnScreen && ($0.owningApplication.map { pids.contains($0.processID) } ?? false)
        }
        return content.displays.max { a, b in
            overlap(windows, a.frame) < overlap(windows, b.frame)
        }
    }

    private static func overlap(_ windows: [SCWindow], _ frame: CGRect) -> CGFloat {
        windows.reduce(0) { sum, w in
            let r = w.frame.intersection(frame)
            return sum + (r.isNull ? 0 : r.width * r.height)
        }
    }

    private static func backingScale(of displayID: CGDirectDisplayID) -> CGFloat {
        NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == displayID
        }?.backingScaleFactor ?? 2
    }
}

enum ScreenRecorderError: LocalizedError {
    case permissionDenied, noDisplay, writerFailed(String)

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            "Screen Recording permission is needed to record the screen. Allow Parrot Screen in System Settings > Privacy & Security > Screen & System Audio Recording, then reopen it."
        case .noDisplay:
            "No display to record."
        case .writerFailed(let why):
            "Couldn't write the screen recording: \(why)"
        }
    }
}
