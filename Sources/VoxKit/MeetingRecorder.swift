import Foundation
import AVFoundation

/// Records several audio sources simultaneously, each to its own 16kHz mono WAV
/// track. Built on top of the proven, watchdog-protected `AudioRecorder` — one
/// instance per source — so each lane independently recovers from silent starts.
///
/// Time alignment is best-effort: all lanes are started in a tight loop and
/// treated as t0-aligned (typical skew < ~100 ms, fine for transcription). A
/// per-lane `startOffset` field exists in the data model for a future precise
/// implementation; for now it is 0.
@MainActor
final class MeetingRecorder: ObservableObject {
    final class Lane: Identifiable, ObservableObject {
        let id = UUID()
        let source: AudioSource
        let recorder = AudioRecorder()
        let fileName: String
        var failed = false
        init(source: AudioSource, fileName: String) {
            self.source = source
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

    /// Opens every selected source. Throws only if not a single source could be
    /// opened; otherwise failed lanes are flagged and recording continues.
    func start(sources: [AudioSource], tracksDir: URL) throws {
        teardown()
        try FileManager.default.createDirectory(at: tracksDir, withIntermediateDirectories: true)

        var newLanes: [Lane] = []
        for source in sources {
            let fileName = Self.safeFileName(for: source, existing: newLanes.map(\.fileName))
            let lane = Lane(source: source, fileName: fileName)
            // Catch the async silent-start failure (watchdog gave up) too, not just
            // synchronous open errors — otherwise a dead source is saved as a silent track.
            lane.recorder.onStartupFailure = { [weak lane] in lane?.failed = true }
            let url = tracksDir.appendingPathComponent(fileName)
            do {
                let device = source.deviceUID.isEmpty ? nil : AudioDeviceManager.shared.resolve(uid: source.deviceUID)
                try lane.recorder.start(to: url, device: device)
            } catch {
                lane.failed = true
            }
            newLanes.append(lane)
        }
        guard newLanes.contains(where: { !$0.failed }) else {
            for lane in newLanes { lane.recorder.cancel() }
            throw VoxError.message(L.t("None of the selected sources could be opened.",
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
        guard pauseStart == nil else { return }
        elapsed = CFAbsoluteTimeGetCurrent() - startWall - pausedTotal
    }

    func pause() {
        guard recording, pauseStart == nil else { return }
        pauseStart = CFAbsoluteTimeGetCurrent()
        paused = true
        for lane in lanes where !lane.failed { lane.recorder.pause() }
    }

    func resume() {
        guard let started = pauseStart else { return }
        pausedTotal += CFAbsoluteTimeGetCurrent() - started
        pauseStart = nil
        paused = false
        for lane in lanes where !lane.failed { lane.recorder.resume() }
    }

    /// Finalizes all lanes and returns the resulting track metadata + warnings.
    func stop() -> (tracks: [Track], warnings: [String], duration: TimeInterval) {
        timer?.invalidate(); timer = nil
        let finalElapsed = elapsed
        recording = false
        paused = false

        var tracks: [Track] = []
        var warnings: [String] = []
        for lane in lanes {
            guard !lane.failed, let url = lane.recorder.stop() else {
                warnings.append(L.t("\(lane.source.displayName): could not open the audio device.",
                                    "\(lane.source.displayName)：无法打开音频设备。"))
                continue
            }
            let duration = (try? AVAudioFile(forReading: url)).map {
                $0.processingFormat.sampleRate > 0 ? Double($0.length) / $0.processingFormat.sampleRate : 0
            } ?? 0
            var warning: String?
            if lane.recorder.peakLevel < 0.02 {
                warning = L.t("no audio detected", "未检测到声音")
                warnings.append("\(lane.source.displayName): \(warning!)")
            }
            tracks.append(Track(sourceName: lane.source.displayName, kind: lane.source.kind,
                                deviceUID: lane.source.deviceUID, fileName: lane.fileName,
                                sampleRate: 16000, channels: 1, duration: duration,
                                startOffset: 0, warning: warning))
        }
        teardown()
        let duration = tracks.map(\.duration).max() ?? finalElapsed
        return (tracks, warnings, duration)
    }

    func cancel() {
        timer?.invalidate(); timer = nil
        for lane in lanes { lane.recorder.cancel() }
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
