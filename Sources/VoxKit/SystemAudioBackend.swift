import Foundation
import AVFoundation
import ScreenCaptureKit
import CoreMedia

/// Native system-audio capture via ScreenCaptureKit (macOS 13+, the deployment
/// target — so the APIs are available unconditionally). Captures the whole
/// desktop's audio, excludes VoxKit's own output, and writes a 16kHz mono WAV
/// track identical in format to microphone tracks. No BlackHole/loopback needed.
///
/// A minimal video stream is required by ScreenCaptureKit even for audio-only
/// capture, so the configuration uses a 2×2 frame at 1 fps and no screen output
/// handler is added — video frames are produced cheaply and discarded.
///
/// Threading: audio buffers arrive on a private serial queue. All shared state
/// (file/converter/level/stopping) is guarded by `ioLock`, and the whole sample
/// write runs while holding the lock so teardown can't race a partial write.
final class SystemAudioBackend: NSObject, LaneBackend, SCStreamOutput, SCStreamDelegate {
    /// Benign "the user pressed the system Stop-Sharing button" error on macOS 13
    private static let userStoppedCode = -3817

    private var stream: SCStream?
    private let queue = DispatchQueue(label: "com.zikai.voxkit.systemaudio")
    private let ioLock = NSLock()
    private var file: AVAudioFile?
    private var converter: AVAudioConverter?
    private var lastInputFormat: AVAudioFormat?
    private var url: URL?
    private var paused = false
    private var stopping = false
    private var gotAudio = false
    private var _level: Float = 0
    private var _peak: Float = 0

    var currentLevel: Float { ioLock.lock(); defer { ioLock.unlock() }; return _level }
    var peakLevel: Float { ioLock.lock(); defer { ioLock.unlock() }; return _peak }
    var onStartupFailure: (() -> Void)?
    var onInterrupted: (() -> Void)?
    var backendID: String { "screen_capture_kit" }

    private let outFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)!

    func start(to url: URL) async throws {
        // Requires Screen Recording permission; throws if not granted.
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            // A switch that is already on can belong to an earlier build: macOS
            // ties the grant to the exact signature, so say how to renew it.
            throw VoxError.message(L.t(
                "System audio needs the Screen Recording permission. Open System Settings → Privacy & Security → Screen & System Audio Recording and turn VoxKit on. If it is already on, remove it with “–”, then quit and reopen VoxKit.",
                "录制系统声音需要「屏幕录制」权限。请到「系统设置 → 隐私与安全性 → 录屏与系统录音」打开「声记」。如果已经是打开的，先用「–」把它移除，再退出并重新打开声记。"))
        }
        guard let display = content.displays.first else {
            throw VoxError.message(L.t("No display available for system audio capture.", "没有可用于系统声音采集的显示器。"))
        }

        let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
        let config = SCStreamConfiguration()
        config.capturesAudio = true
        config.excludesCurrentProcessAudio = true   // don't capture VoxKit's own playback
        config.sampleRate = 48000
        config.channelCount = 2
        // Minimize the mandatory video path
        config.width = 2
        config.height = 2
        config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        config.queueDepth = 6

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16000.0,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        ioLock.lock()
        file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatInt16, interleaved: true)
        converter = nil
        lastInputFormat = nil
        stopping = false
        gotAudio = false
        _level = 0
        _peak = 0
        paused = false
        ioLock.unlock()
        self.url = url

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        do {
            // Both calls can throw — keep them in one do so either failure releases
            // the open file and removes the empty WAV instead of leaking them.
            try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
            try await stream.startCapture()
        } catch {
            ioLock.lock(); file = nil; ioLock.unlock()
            try? FileManager.default.removeItem(at: url)
            throw VoxError.message(L.t("Could not start system-audio capture: ", "无法启动系统声音采集：") + error.localizedDescription)
        }
        self.stream = stream
    }

    func stop() async -> URL? {
        ioLock.lock(); stopping = true; ioLock.unlock()   // make late buffers bail before teardown
        if let stream { try? await stream.stopCapture() }
        stream = nil
        ioLock.lock()
        file = nil                 // releasing finalizes the WAV header
        converter = nil
        lastInputFormat = nil
        ioLock.unlock()
        return url
    }

    func cancel() {
        ioLock.lock(); stopping = true; ioLock.unlock()
        let s = stream
        stream = nil
        let target = url
        url = nil
        // Order the teardown: stop the stream, then release the file, then delete.
        Task { [weak self] in
            if let s { try? await s.stopCapture() }
            guard let self else { return }
            self.ioLock.lock()
            self.file = nil
            self.converter = nil
            self.ioLock.unlock()
            if let target { try? FileManager.default.removeItem(at: target) }
        }
    }

    func pause() { ioLock.lock(); paused = true; ioLock.unlock() }
    func resume() { ioLock.lock(); paused = false; ioLock.unlock() }

    // MARK: SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        ioLock.lock(); let isStopping = stopping; let hadAudio = gotAudio; ioLock.unlock()
        if isStopping { return }                                   // our own teardown
        if (error as NSError).code == Self.userStoppedCode { return }  // user pressed Stop Sharing
        if hadAudio {
            // Mid-recording death: finalize the WAV so the audio captured so far
            // stays playable, and report an interruption (partial track kept)
            // instead of a startup failure (track dropped).
            ioLock.lock()
            stopping = true
            file = nil
            converter = nil
            ioLock.unlock()
            DispatchQueue.main.async { (self.onInterrupted ?? self.onStartupFailure)?() }
        } else {
            DispatchQueue.main.async { self.onStartupFailure?() }
        }
    }

    // MARK: SCStreamOutput (audio samples on `queue`)

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, sampleBuffer.isValid, CMSampleBufferDataIsReady(sampleBuffer) else { return }
        guard let fmtDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(fmtDesc) else { return }
        var asbd = asbdPtr.pointee
        guard let inFormat = AVAudioFormat(streamDescription: &asbd) else { return }
        let frames = AVAudioFrameCount(CMSampleBufferGetNumSamples(sampleBuffer))
        guard frames > 0, let inBuf = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: frames) else { return }
        inBuf.frameLength = frames
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sampleBuffer, at: 0, frameCount: Int32(frames),
                                                           into: inBuf.mutableAudioBufferList) == noErr else { return }
        write(inBuf)
    }

    /// Holds `ioLock` for the entire body so a concurrent stop()/cancel() can't
    /// release the file mid-write (AVAudioFile is not thread-safe).
    private func write(_ inBuf: AVAudioPCMBuffer) {
        ioLock.lock()
        defer { ioLock.unlock() }
        guard !stopping, file != nil else { return }
        gotAudio = true      // audio is flowing (even while paused) — an unexpected stop is now an interruption, not a startup failure
        guard !paused else { return }

        // Level meter (RMS → dB → 0…1), same mapping as the mic recorder
        if let ch = inBuf.floatChannelData?[0] {
            let n = Int(inBuf.frameLength)
            if n > 0 {
                var sum: Float = 0, count = 0, i = 0
                while i < n { sum += ch[i] * ch[i]; count += 1; i += 8 }
                let rms = sqrtf(sum / Float(max(1, count)))
                let db = 20 * log10(max(rms, 1e-6))
                let lv = min(1, max(0, (db + 50) / 40))
                _level = lv
                _peak = max(_peak, lv)
            }
        }

        if converter == nil || lastInputFormat != inBuf.format {
            converter = AVAudioConverter(from: inBuf.format, to: outFormat)
            lastInputFormat = inBuf.format
        }
        guard let converter, let file else { return }

        let ratio = outFormat.sampleRate / inBuf.format.sampleRate
        let capacity = AVAudioFrameCount(Double(inBuf.frameLength) * ratio) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: capacity) else { return }
        var fed = false
        var convError: NSError?
        let status = converter.convert(to: out, error: &convError) { _, inputStatus in
            if fed { inputStatus.pointee = .noDataNow; return nil }
            fed = true
            inputStatus.pointee = .haveData
            return inBuf
        }
        if status != .error, out.frameLength > 0 {
            try? file.write(from: out)
        }
    }
}
