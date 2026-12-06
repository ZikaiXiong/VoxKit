import Foundation
import AVFoundation
import os

/// A capture backend for one meeting track. Two implementations:
/// - `MicBackend` — an AVFoundation microphone/input device (wraps the proven,
///   watchdog-protected `AudioRecorder`).
/// - `SystemAudioBackend` — native system audio via ScreenCaptureKit (no loopback
///   device required).
/// Both write a 16kHz mono WAV so the offline mixer and transcription pipeline
/// treat every track identically.
protocol LaneBackend: AnyObject {
    func start(to url: URL) async throws
    func stop() async -> URL?
    func cancel()
    func pause()
    func resume()
    /// 0…1 perceptual level for the live meter
    var currentLevel: Float { get }
    /// Highest level seen — near-zero means no audio was captured
    var peakLevel: Float { get }
    /// Invoked (main queue) if the backend never delivered audio — the lane
    /// produced nothing and its track is dropped
    var onStartupFailure: (() -> Void)? { get set }
    /// Invoked (main queue) if capture dies mid-recording after audio WAS
    /// delivered — the partial file is finalized and kept
    var onInterrupted: (() -> Void)? { get set }
    /// Manifest tag: "avfoundation" / "screen_capture_kit"
    var backendID: String { get }
}

/// Microphone/input-device track backend — a thin adapter over `AudioRecorder`,
/// so the existing single-source recording behaviour (watchdog, silent-start
/// recovery, dB metering) is reused unchanged.
final class MicBackend: LaneBackend {
    private let recorder = AudioRecorder()
    private let deviceUID: String

    init(deviceUID: String) { self.deviceUID = deviceUID }

    var backendID: String { "avfoundation" }

    var onStartupFailure: (() -> Void)? {
        get { recorder.onStartupFailure }
        set { recorder.onStartupFailure = newValue }
    }

    var onInterrupted: (() -> Void)? {
        get { recorder.onInterrupted }
        set { recorder.onInterrupted = newValue }
    }

    func start(to url: URL) async throws {
        let resolvedUID: String?
        switch AudioDeviceManager.shared.resolutionForRecording(uid: deviceUID) {
        case .systemDefault:
            resolvedUID = nil
        case .resolved:
            resolvedUID = deviceUID
        case .unavailable:
            // A picked meeting mic that's gone is a hard failure for THIS lane — we
            // must not silently swap in the default (that would capture the wrong
            // source). MeetingRecorder flags the lane and keeps the others going.
            throw VoxError.message(L.t("This microphone is no longer available.", "该麦克风已不可用。"))
        }
        AudioLog.meeting.log("lane start uid=\(self.deviceUID, privacy: .public)")
        try await recorder.start(to: url, deviceUID: resolvedUID)
    }

    func stop() async -> URL? { await recorder.stop() }
    func cancel() { recorder.cancel() }
    func pause() { recorder.pause() }
    func resume() { recorder.resume() }
    var currentLevel: Float { recorder.level }
    var peakLevel: Float { recorder.peakLevel }
}
