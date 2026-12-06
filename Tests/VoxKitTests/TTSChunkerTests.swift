import XCTest
import AVFoundation
@testable import VoxKit

/// Pure-logic tests for TTS text splitting, plus a hardware-free merge test
/// using synthesized WAV chunks. Mirrors the standalone harness.
final class TTSChunkerTests: XCTestCase {

    // MARK: split(_:limit:)

    func testShortTextIsSingleChunk() {
        XCTAssertEqual(TTSChunker.split("你好。", limit: 100), ["你好。"])
        XCTAssertEqual(TTSChunker.split("", limit: 100), [])
    }

    func testChineseSplitsAtSentenceBoundariesLosslessly() {
        let text = String(repeating: "这是一个中文句子。", count: 80)   // 720 chars
        let chunks = TTSChunker.split(text, limit: 100)
        XCTAssertTrue(chunks.allSatisfy { $0.count <= 100 })
        XCTAssertEqual(chunks.joined(), text)
        XCTAssertTrue(chunks.allSatisfy { $0.hasSuffix("。") })
    }

    func testEnglishSplitsLosslessly() {
        let text = String(repeating: "This is a sentence. ", count: 50)
        let chunks = TTSChunker.split(text, limit: 90)
        XCTAssertEqual(chunks.joined(), text)
        XCTAssertTrue(chunks.allSatisfy { $0.count <= 90 })
    }

    func testBoundarylessTextHardSplits() {
        let text = String(repeating: "字", count: 250)
        let chunks = TTSChunker.split(text, limit: 100)
        XCTAssertEqual(chunks.count, 3)
        XCTAssertEqual(chunks.joined(), text)
        XCTAssertTrue(chunks.allSatisfy { $0.count <= 100 })
    }

    func testOverlongSentenceFallsBackToClauses() {
        let text = String(repeating: "a", count: 80) + "，" + String(repeating: "b", count: 80) + "。"
        let chunks = TTSChunker.split(text, limit: 100)
        XCTAssertEqual(chunks.count, 2)
        XCTAssertTrue(chunks[0].hasSuffix("，"))
        XCTAssertEqual(chunks.joined(), text)
    }

    // MARK: sentences(in:)

    func testClosingQuoteAttachesToSentence() {
        let sents = TTSChunker.sentences(in: "他说：“你好吗？”然后走了。")
        XCTAssertEqual(sents.count, 2)
        XCTAssertTrue(sents[0].hasSuffix("？”"))
    }

    func testDecimalPointDoesNotTerminate() {
        XCTAssertEqual(TTSChunker.sentences(in: "Pi is 3.14159, fine. Next one.").count, 2)
    }

    func testNewlinesAttachToPrecedingSentence() {
        XCTAssertEqual(TTSChunker.sentences(in: "第一段。\n\n第二段。").count, 2)
    }

    // MARK: mergeToM4A

    func testMergeConcatenatesDurations() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("voxkit-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let a = tmp.appendingPathComponent("a.wav")
        let b = tmp.appendingPathComponent("b.wav")
        try Self.makeWav(a, seconds: 1.0)
        try Self.makeWav(b, seconds: 0.5)

        let merged = tmp.appendingPathComponent("out.m4a")
        let duration = try TTSChunker.mergeToM4A(chunkURLs: [a, b], into: merged)
        XCTAssertEqual(duration, 1.5, accuracy: 0.05)

        let readBack = try AVAudioFile(forReading: merged)
        let rbDur = Double(readBack.length) / readBack.processingFormat.sampleRate
        XCTAssertEqual(rbDur, 1.5, accuracy: 0.15)   // AAC priming adds a hair
    }

    private static func makeWav(_ url: URL, seconds: Double, rate: Double = 24000) throws {
        let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false])
        let frames = AVAudioFrameCount(seconds * rate)
        let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frames)!
        buf.frameLength = frames
        for i in 0..<Int(frames) { buf.floatChannelData![0][i] = sinf(Float(i) * 0.05) * 0.4 }
        try file.write(from: buf)
    }
}
