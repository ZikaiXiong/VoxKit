import Foundation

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
    /// Invoked (main queue) if the backend stops delivering audio unexpectedly
    var onStartupFailure: (() -> Void)? { get set }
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

    func start(to url: URL) async throws {
        let device = deviceUID.isEmpty ? nil : AudioDeviceManager.shared.resolve(uid: deviceUID)
        try recorder.start(to: url, device: device)
    }

    func stop() async -> URL? { recorder.stop() }
    func cancel() { recorder.cancel() }
    func pause() { recorder.pause() }
    func resume() { recorder.resume() }
    var currentLevel: Float { recorder.level }
    var peakLevel: Float { recorder.peakLevel }
}
