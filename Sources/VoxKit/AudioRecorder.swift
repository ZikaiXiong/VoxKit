import Foundation
import AVFoundation
import CoreMedia
import os

/// Microphone recorder. Captures from a **specific** input device via
/// `AVCaptureSession` and writes the app's canonical 16 kHz / mono / 16-bit WAV.
///
/// Why AVCaptureSession instead of AVAudioEngine:
///   `AVAudioEngine.inputNode` is permanently coupled to whatever device was the
///   *system default* when the node was created. Pointing it at any other device
///   (via `kAudioOutputUnitProperty_CurrentDevice` or `AUAudioUnit.setDeviceID`)
///   leaves the node's format stale — `engine.start()` either throws
///   `kAudioUnitErr_FormatNotSupported (-10868)` or "succeeds" but delivers zero
///   buffers. This was verified on-device: pinning a 48 kHz mic while AirPods
///   (24 kHz) was the default gave 0 buffers from AVAudioEngine but 90+ buffers
///   from AVAudioEngine's replacement here. `AVCaptureSession` opens a device by
///   `uniqueID` (== the CoreAudio device UID) with no default-coupling, delivers
///   the device's real format, and runs many devices simultaneously — exactly
///   what the meeting multi-track path needs.
///
/// Threading: session lifecycle runs on `sessionQueue` (serial, off-main → no UI
/// freezes). Sample buffers arrive on `sampleQueue`. Shared file/converter/flags
/// are guarded by `ioLock`. @Published values are published on the main queue.
final class AudioRecorder: NSObject, ObservableObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    @Published private(set) var level: Float = 0
    @Published private(set) var elapsed: TimeInterval = 0
    /// True once the first buffer actually arrived — drives the "starting mic…" UI state
    @Published private(set) var isReceivingAudio = false
    /// Highest level seen — near-zero means the mic captured no sound
    private(set) var peakLevel: Float = 0

    private let sessionQueue = DispatchQueue(label: "com.zikai.voxkit.recorder.session", qos: .userInitiated)
    private let sampleQueue  = DispatchQueue(label: "com.zikai.voxkit.recorder.samples", qos: .userInitiated)

    private var session: AVCaptureSession?
    private let ioLock = NSLock()
    private var file: AVAudioFile?
    private var converter: AVAudioConverter?
    private var lastInputFormat: AVAudioFormat?
    private(set) var fileURL: URL?
    private var writtenFrames: Int64 = 0
    private var gotAudio = false
    private var paused = false
    private var lastUIUpdate: CFAbsoluteTime = 0
    private var watchdog: DispatchWorkItem?

    /// Raw-format buffer callback (feeds Apple live recognition)
    var bufferHandler: ((AVAudioPCMBuffer) -> Void)?
    /// Called on the main queue when capture failed to deliver audio
    var onStartupFailure: (() -> Void)?
    /// Called on the main queue when capture dies mid-recording (device unplugged,
    /// HAL error) AFTER audio was already delivered. The file is finalized and
    /// kept — callers should salvage it, not delete it. Falls back to
    /// `onStartupFailure` when unset.
    var onInterrupted: (() -> Void)?

    private let outFormat = AudioFormatUtil.canonicalOutput

    /// Forces a uniform float32 delivery format so the level meter (which reads
    /// `floatChannelData`) works for every device; rate/channels stay native and
    /// the converter normalizes to the canonical output.
    private static let captureSettings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVLinearPCMIsFloatKey: true,
        AVLinearPCMBitDepthKey: 32,
        AVLinearPCMIsBigEndianKey: false,
        AVLinearPCMIsNonInterleaved: false,
    ]

    static func ensurePermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }

    /// Starts recording to `url` from the device with `deviceUID` (nil/"" = system
    /// default). Async: the capture setup runs off the main thread. Throws a clear,
    /// user-facing error if the device can't be opened.
    func start(to url: URL, deviceUID: String? = nil) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            sessionQueue.async {
                do {
                    try self.startSessionLocked(to: url, deviceUID: deviceUID)
                    cont.resume()
                } catch {
                    self.teardownLocked()
                    cont.resume(throwing: error)
                }
            }
        }
        armWatchdog(deviceUID: deviceUID, url: url, retriesLeft: 1)
    }

    // MARK: Session lifecycle (all on sessionQueue)

    private func startSessionLocked(to url: URL, deviceUID: String?) throws {
        teardownLocked()

        let device: AVCaptureDevice
        if let uid = deviceUID, !uid.isEmpty {
            guard let d = AVCaptureDevice(uniqueID: uid) else {
                AudioLog.recorder.error("device uid=\(uid, privacy: .public) not openable")
                throw VoxError.message(L.t("Couldn't open the selected microphone (it may be disconnected). Pick another mic and try again.",
                                           "无法打开所选麦克风（可能已断开）。请换一个麦克风后重试。"))
            }
            device = d
        } else {
            guard let d = AVCaptureDevice.default(for: .audio) else {
                throw VoxError.message(L.t("No usable microphone input found.", "没有检测到可用的麦克风输入设备。"))
            }
            device = d
        }

        let input: AVCaptureDeviceInput
        do {
            input = try AVCaptureDeviceInput(device: device)
        } catch {
            AudioLog.recorder.error("AVCaptureDeviceInput failed for \(device.uniqueID, privacy: .public): \((error as NSError).localizedDescription, privacy: .public)")
            throw VoxError.message(L.t("Couldn't open the selected microphone (it may be in use or unsupported). Pick another mic and try again.",
                                       "无法打开所选麦克风（可能正被占用或不受支持）。请换一个麦克风后重试。"))
        }

        let session = AVCaptureSession()
        let output = AVCaptureAudioDataOutput()
        output.audioSettings = Self.captureSettings
        output.setSampleBufferDelegate(self, queue: sampleQueue)
        guard session.canAddInput(input), session.canAddOutput(output) else {
            throw VoxError.message(L.t("This microphone can't be captured.", "无法采集该麦克风。"))
        }
        session.beginConfiguration()
        session.addInput(input)
        session.addOutput(output)
        session.commitConfiguration()

        let newFile = try AVAudioFile(forWriting: url,
                                      settings: AudioFormatUtil.canonicalFileSettings,
                                      commonFormat: .pcmFormatInt16, interleaved: true)
        ioLock.lock()
        file = newFile
        converter = nil
        lastInputFormat = nil
        writtenFrames = 0
        gotAudio = false
        paused = false
        ioLock.unlock()
        fileURL = url

        // Assign BEFORE adding the observer / starting: if startRunning() fails, the
        // throw unwinds through teardownLocked(), which removes the observer and
        // stops the session via self.session. Registering the observer while
        // self.session is still nil would leak it (and retain self) on that session.
        self.session = session
        NotificationCenter.default.addObserver(self, selector: #selector(sessionRuntimeError(_:)),
                                               name: .AVCaptureSessionRuntimeError, object: session)
        AudioLog.recorder.log("start: device=\(device.localizedName, privacy: .public) uid=\(device.uniqueID, privacy: .public)")
        session.startRunning()
        guard session.isRunning else {
            throw VoxError.message(L.t("Recording session couldn't start.", "录音会话无法启动。"))
        }

        DispatchQueue.main.async {
            self.peakLevel = 0
            self.level = 0
            self.elapsed = 0
            self.isReceivingAudio = false
        }
    }

    /// AVCaptureSession reliably delivers buffers within ~tens of ms; if NOTHING
    /// arrives in 1.5 s the device is genuinely not producing audio (gone/busy) —
    /// rebuild once, then surface a clear failure. (A working-but-silent mic still
    /// delivers near-zero-level buffers, so it won't trip this.)
    private func armWatchdog(deviceUID: String?, url: URL, retriesLeft: Int) {
        sessionQueue.async {
            self.watchdog?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.session != nil, !self.didGetAudio() else { return }
                AudioLog.recorder.log("watchdog: no audio after start; retriesLeft=\(retriesLeft)")
                if retriesLeft > 0 {
                    do {
                        try self.startSessionLocked(to: url, deviceUID: deviceUID)
                        self.armWatchdog(deviceUID: deviceUID, url: url, retriesLeft: retriesLeft - 1)
                    } catch {
                        AudioLog.recorder.error("watchdog rebuild failed: \(error.localizedDescription, privacy: .public)")
                        self.failStartup()
                    }
                } else {
                    self.failStartup()
                }
            }
            self.watchdog = work
            self.sessionQueue.asyncAfter(deadline: .now() + 1.5, execute: work)
        }
    }

    @objc private func sessionRuntimeError(_ note: Notification) {
        let err = note.userInfo?[AVCaptureSessionErrorKey] as? NSError
        AudioLog.recorder.error("session runtime error: \(err?.localizedDescription ?? "?", privacy: .public)")
        sessionQueue.async {
            if self.didGetAudio() {
                // Mid-recording death (device unplugged, HAL reset): finalize and
                // KEEP the audio captured so far — this must never delete a
                // recording that was running fine for minutes.
                AudioLog.recorder.error("capture interrupted mid-recording; keeping the partial file")
                self.teardownLocked()
                DispatchQueue.main.async { (self.onInterrupted ?? self.onStartupFailure)?() }
            } else {
                self.failStartup()
            }
        }
    }

    private func failStartup() {     // sessionQueue
        AudioLog.recorder.error("startup failed: capture delivered no audio")
        teardownLocked()
        DispatchQueue.main.async { self.onStartupFailure?() }
    }

    func pause() { ioLock.lock(); paused = true; ioLock.unlock() }

    func resume() { ioLock.lock(); paused = false; ioLock.unlock() }

    /// Stops recording and finalizes the file; returns the audio URL.
    @discardableResult
    func stop() async -> URL? {
        await withCheckedContinuation { (cont: CheckedContinuation<URL?, Never>) in
            sessionQueue.async {
                let url = self.fileURL
                self.teardownLocked()
                cont.resume(returning: url)
            }
        }
    }

    /// Cancels and deletes the file.
    func cancel() {
        sessionQueue.async {
            let url = self.fileURL
            self.teardownLocked()
            self.fileURL = nil
            if let url { try? FileManager.default.removeItem(at: url) }
        }
    }

    private func teardownLocked() {     // sessionQueue
        watchdog?.cancel()
        watchdog = nil
        if let session {
            NotificationCenter.default.removeObserver(self, name: .AVCaptureSessionRuntimeError, object: session)
            if session.isRunning { session.stopRunning() }
        }
        session = nil
        ioLock.lock()
        file = nil       // releasing finalizes the WAV header
        converter = nil
        lastInputFormat = nil
        ioLock.unlock()
    }

    private func didGetAudio() -> Bool {
        ioLock.lock(); defer { ioLock.unlock() }; return gotAudio
    }

    // MARK: Sample delivery (sampleQueue)

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard sampleBuffer.isValid, CMSampleBufferDataIsReady(sampleBuffer) else { return }
        guard let fmtDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(fmtDesc) else { return }
        var asbd = asbdPtr.pointee
        guard let inFormat = AVAudioFormat(streamDescription: &asbd) else { return }
        let frames = AVAudioFrameCount(CMSampleBufferGetNumSamples(sampleBuffer))
        guard frames > 0, let inBuf = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: frames) else { return }
        inBuf.frameLength = frames
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sampleBuffer, at: 0, frameCount: Int32(frames),
                                                           into: inBuf.mutableAudioBufferList) == noErr else { return }
        handle(inBuf, inFormat: inFormat)
    }

    private func handle(_ buffer: AVAudioPCMBuffer, inFormat: AVAudioFormat) {
        ioLock.lock()
        let firstBuffer = !gotAudio
        if firstBuffer { gotAudio = true }
        let isPaused = paused
        ioLock.unlock()
        if firstBuffer {
            AudioLog.recorder.log("first buffer: \(inFormat.logDescription, privacy: .public) frames=\(buffer.frameLength)")
            DispatchQueue.main.async { self.isReceivingAudio = true }
        }
        if isPaused { return }

        bufferHandler?(buffer)

        var rms: Float = 0
        if let ch = buffer.floatChannelData?[0] {
            let n = Int(buffer.frameLength)
            if n > 0 {
                var sum: Float = 0
                var count = 0
                var i = 0
                while i < n { sum += ch[i] * ch[i]; count += 1; i += 8 }
                rms = sqrtf(sum / Float(max(1, count)))
            }
        }

        ioLock.lock()
        if converter == nil || lastInputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: outFormat)
            lastInputFormat = buffer.format
        }
        let converter = self.converter
        ioLock.unlock()

        if let converter {
            let capacity = AudioFormatUtil.converterOutputCapacity(
                inputFrames: buffer.frameLength,
                fromSampleRate: buffer.format.sampleRate,
                toSampleRate: outFormat.sampleRate)
            if capacity > 0, let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: capacity) {
                var fed = false
                var convError: NSError?
                let status = converter.convert(to: out, error: &convError) { _, inputStatus in
                    if fed { inputStatus.pointee = .noDataNow; return nil }
                    fed = true
                    inputStatus.pointee = .haveData
                    return buffer
                }
                if status != .error, out.frameLength > 0 {
                    // Write under the lock so a concurrent teardown can't release the
                    // file mid-write (AVAudioFile is not thread-safe).
                    ioLock.lock()
                    if let file = self.file {
                        try? file.write(from: out)
                        writtenFrames += Int64(out.frameLength)
                    }
                    ioLock.unlock()
                } else if status == .error, let convError {
                    AudioLog.recorder.error("convert error: \(convError.localizedDescription, privacy: .public)")
                }
            }
        }

        ioLock.lock()
        let totalFrames = writtenFrames
        ioLock.unlock()
        let seconds = Double(totalFrames) / outFormat.sampleRate
        let now = CFAbsoluteTimeGetCurrent()
        if now - lastUIUpdate > 0.06 {
            lastUIUpdate = now
            // Perceptual (dB) scale: quiet speech still moves the meter visibly.
            // Maps -50 dB (whisper) … -10 dB (loud) onto 0…1.
            let db = 20 * log10(max(rms, 1e-6))
            let lv = min(1, max(0, (db + 50) / 40))
            DispatchQueue.main.async {
                self.level = lv
                self.peakLevel = max(self.peakLevel, lv)
                self.elapsed = seconds
            }
        }
    }
}
