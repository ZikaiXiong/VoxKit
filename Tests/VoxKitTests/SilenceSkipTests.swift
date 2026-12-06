import XCTest
import AVFoundation
@testable import VoxKit

/// Silence-skip detection and end-to-end compaction. Mirrors the standalone
/// harness. Detection is conservative by design: whispers survive, short pauses
/// survive, and noisy rooms fail open (nothing cut).
final class SilenceSkipTests: XCTestCase {
    private func prof(_ pieces: [(Float, Int)]) -> [Float] {
        pieces.flatMap { Array(repeating: $0.0, count: $0.1) }
    }

    func testLongGapIsCutWithPads() {
        let p = prof([(0.05, 25), (0.0005, 150), (0.05, 25)])
        let kept = AudioChunker.speechKeptRanges(profile: p, probe: 0.2, minSilenceSeconds: 5)
        XCTAssertEqual(kept, [0..<29, 171..<200])
    }

    func testWhisperIsNotSilence() {
        let p = prof([(0.004, 50), (0.0005, 150), (0.004, 50)])
        let kept = AudioChunker.speechKeptRanges(profile: p, probe: 0.2, minSilenceSeconds: 5)
        XCTAssertEqual(kept.count, 2)
        XCTAssertTrue(kept[0].contains(10))
        XCTAssertTrue(kept[1].contains(240))
    }

    func testShortPauseSurvives() {
        let p = prof([(0.05, 25), (0.0005, 20), (0.05, 25)])
        XCTAssertEqual(AudioChunker.speechKeptRanges(profile: p, probe: 0.2, minSilenceSeconds: 5), [0..<70])
    }

    func testNoisyRoomFailsOpen() {
        let p = prof([(0.02, 40), (0.012, 150), (0.05, 40)])
        XCTAssertEqual(AudioChunker.speechKeptRanges(profile: p, probe: 0.2, minSilenceSeconds: 5), [0..<230])
    }

    func testContinuousSpeechUntouched() {
        let p = prof([(0.05, 300)])
        XCTAssertEqual(AudioChunker.speechKeptRanges(profile: p, probe: 0.2, minSilenceSeconds: 5), [0..<300])
    }

    func testEndToEndCompaction() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("voxkit-silence-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let wav = tmp.appendingPathComponent("in.wav")
        try Self.makeSpeechSilenceWav(wav)

        let (chunks, trimmed) = try AudioChunker.prepareChunks(
            source: wav, maxChunkSeconds: 600, boostQuiet: false, skipSilence: true)
        defer { AudioChunker.cleanup(chunks) }
        XCTAssertEqual(chunks.count, 1)
        XCTAssertEqual(trimmed, 10.4, accuracy: 0.45)
        let out = try AVAudioFile(forReading: chunks[0].url)
        XCTAssertEqual(Double(out.length) / out.processingFormat.sampleRate, 16.0 - trimmed, accuracy: 0.5)

        let (noSkip, trimmed0) = try AudioChunker.prepareChunks(
            source: wav, maxChunkSeconds: 600, boostQuiet: false, skipSilence: false)
        XCTAssertEqual(trimmed0, 0)
        XCTAssertEqual(noSkip.first?.url, wav)
    }

    private static func makeSpeechSilenceWav(_ url: URL) throws {
        let rate = 16000.0
        let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!
        let f = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false])
        for (seconds, amp) in [(2.0, Float(0.3)), (12.0, 0), (2.0, 0.3)] {
            let frames = AVAudioFrameCount(seconds * rate)
            let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frames)!
            b.frameLength = frames
            for i in 0..<Int(frames) { b.floatChannelData![0][i] = sinf(Float(i) * 0.12) * amp }
            try f.write(from: b)
        }
    }
}
