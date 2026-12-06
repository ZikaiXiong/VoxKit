import Foundation
import AVFoundation

/// Records several audio sources simultaneously, each to its own 16kHz mono WAV
/// track. Each lane uses a `LaneBackend` — a microphone (AVFoundation) or native
/// system audio (ScreenCaptureKit) — so both kinds are captured uniformly.
///
/// Time alignment is best-effort: lanes are started in sequence and treated as
/// t0-aligned (skew is typically well under a second — fine for transcription).
/// The per-lane `startOffset` field exists for a future precise implementation.
@MainActor
final class MeetingRecorder: ObservableObject {
    final class Lane: Identifiable, ObservableObject {
        let id = UUID()
        let source: AudioSource
        let backend: LaneBackend
        let fileName: String
        @Published var level: Float = 0
        var failed = false
        /// Capture died mid-recording but the partial file was kept — the track
        /// is still collected at stop, with a warning
        var interrupted = false
        var lastError: Error?
        init(source: AudioSource, backend: LaneBackend, fileName: String) {
            self.source = source
            self.backend = backend
            self.fileName = fileName
        }
    }

    @Published private(set) var lanes: [Lane] = []
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var recording = false
    @Published private(set) var paused = false

    private var timer: Timer?
    private var startWall: CFAbsoluteTime = 0
    private var pausedTotal: TimeInterval = 0
    private var pauseStart: CFAbsoluteTime?

    var isActive: Bool { recording }

    private static func makeBackend(for source: AudioSource) -> LaneBackend {
        source.kind == .systemAudioNative ? SystemAudioBackend() : MicBackend(deviceUID: source.deviceUID)
    }

    /// Opens every selected source. Throws only if not a single source could be
    /// opened; otherwise failed lanes are flagged and recording continues.
    func start(sources: [AudioSource], tracksDir: URL) async throws {
        teardown()
        try FileManager.default.createDirectory(at: tracksDir, withIntermediateDirectories: true)

        var newLanes: [Lane] = []
        for source in sources {
            let fileName = Self.safeFileName(for: source, existing: newLanes.map(\.fileName))
            let lane = Lane(source: source, backend: Self.makeBackend(for: source), fileName: fileName)
            // Flag async silent-start failures too (not just sync open errors)
            lane.backend.onStartupFailure = { [weak lane] in lane?.failed = true }
            // Mid-recording death keeps the partial track, with a warning
            lane.backend.onInterrupted = { [weak lane] in lane?.interrupted = true }
            let url = tracksDir.appendingPathComponent(fileName)
            do {
                try await lane.backend.start(to: url)
            } catch {
                lane.failed = true
                lane.lastError = error
            }
            newLanes.append(lane)
        }
        guard newLanes.contains(where: { !$0.failed }) else {
            for lane in newLanes { lane.backend.cancel() }
            let detail = newLanes.compactMap { $0.lastError?.localizedDescription }.first
            throw VoxError.message(detail ?? L.t("None of the selected sources could be opened.",
                                                 "选择的音频源都无法打开。"))
        }

        lanes = newLanes
        startWall = CFAbsoluteTimeGetCurrent()
        pausedTotal = 0
        pauseStart = nil
        recording = true
        paused = false
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    private func tick() {
        for lane in lanes { lane.level = (lane.failed || lane.interrupted) ? 0 : lane.backend.currentLevel }
        guard pauseStart == nil else { return }
        elapsed = CFAbsoluteTimeGetCurrent() - startWall - pausedTotal
    }

    func pause() {
        guard recording, pauseStart == nil else { return }
        pauseStart = CFAbsoluteTimeGetCurrent()
        paused = true
        for lane in lanes where !lane.failed { lane.backend.pause() }
    }

    func resume() {
        guard let started = pauseStart else { return }
        pausedTotal += CFAbsoluteTimeGetCurrent() - started
        pauseStart = nil
        paused = false
        for lane in lanes where !lane.failed { lane.backend.resume() }
    }

    /// Finalizes all lanes and returns the resulting track metadata + warnings.
    func stop() async -> (tracks: [Track], warnings: [String], duration: TimeInterval) {
        timer?.invalidate(); timer = nil
        let finalElapsed = elapsed
        let stoppedLanes = lanes
        recording = false
        paused = false

        var tracks: [Track] = []
        var warnings: [String] = []
        for lane in stoppedLanes {
            guard !lane.failed, let url = await lane.backend.stop() else {
                let reason = lane.lastError?.localizedDescription
                    ?? L.t("could not capture audio.", "无法采集音频。")
                warnings.append("\(lane.source.displayName): \(reason)")
                continue
            }
            let duration = (try? AVAudioFile(forReading: url)).map {
                $0.processingFormat.sampleRate > 0 ? Double($0.length) / $0.processingFormat.sampleRate : 0
            } ?? 0
            var warning: String?
            if lane.interrupted {
                warning = L.t("capture was interrupted — partial audio kept", "采集中断——已保留已录部分")
                warnings.append("\(lane.source.displayName): \(warning!)")
            } else if lane.backend.peakLevel < 0.02 {
                warning = L.t("no audio detected", "未检测到声音")
                warnings.append("\(lane.source.displayName): \(warning!)")
            }
            tracks.append(Track(sourceName: lane.source.displayName, kind: lane.source.kind,
                                deviceUID: lane.source.deviceUID, fileName: lane.fileName,
                                sampleRate: 16000, channels: 1, duration: duration,
                                startOffset: 0, warning: warning, backend: lane.backend.backendID))
        }
        teardown()
        let duration = tracks.map(\.duration).max() ?? finalElapsed
        return (tracks, warnings, duration)
    }

    func cancel() {
        timer?.invalidate(); timer = nil
        for lane in lanes { lane.backend.cancel() }
        teardown()
    }

    private func teardown() {
        timer?.invalidate(); timer = nil
        lanes = []
        recording = false
        paused = false
        elapsed = 0
        pauseStart = nil
        pausedTotal = 0
    }

    /// A filesystem-safe, unique track file name derived from the source label.
    static func safeFileName(for source: AudioSource, existing: [String]) -> String {
        var base = source.displayName.lowercased()
            .replacingOccurrences(of: " ", with: "_")
            .filter { $0.isLetter || $0.isNumber || $0 == "_" }
        if base.isEmpty { base = source.kind.rawValue }
        var name = "\(base).wav"
        var i = 2
        while existing.contains(name) { name = "\(base)_\(i).wav"; i += 1 }
        return name
    }
}
