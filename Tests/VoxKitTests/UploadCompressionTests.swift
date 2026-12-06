import XCTest
import AVFoundation
@testable import VoxKit

/// Upload compression (WAV → AAC m4a) and transient-error classification —
/// the two fixes for long-chunk uploads dying on flaky networks with TLS
/// resets / dropped connections. Mirrors the standalone harness.
final class UploadCompressionTests: XCTestCase {

    func testCompressesTemporaryChunkAndCleansUp() throws {
        let chunkDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("voxkit-chunks-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: chunkDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: chunkDir) }
        let wav = chunkDir.appendingPathComponent("chunk-000.wav")
        try Self.makeWav(wav, seconds: 16)

        let compressed = AudioChunker.compressForUpload(
            [AudioChunk(url: wav, start: 0, duration: 16, isTemporary: true)])
        defer { AudioChunker.cleanup(compressed) }

        XCTAssertEqual(compressed.count, 1)
        XCTAssertEqual(compressed[0].url.pathExtension, "m4a")
        XCTAssertTrue(compressed[0].isTemporary)
        let size = try FileManager.default.attributesOfItem(atPath: compressed[0].url.path)[.size] as? Int ?? 0
        XCTAssertLessThan(Double(size), 16.0 * 32000 * 0.5, "m4a must be far smaller than the WAV")
        let readBack = try AVAudioFile(forReading: compressed[0].url)
        XCTAssertEqual(Double(readBack.length) / readBack.processingFormat.sampleRate, 16.0, accuracy: 0.3)
        XCTAssertFalse(FileManager.default.fileExists(atPath: wav.path), "temporary WAV cleaned up")
    }

    func testLibraryOriginalSurvivesCompression() throws {
        let libDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("voxkit-lib-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: libDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: libDir) }
        let wav = libDir.appendingPathComponent("original.wav")
        try Self.makeWav(wav, seconds: 4)

        let compressed = AudioChunker.compressForUpload(
            [AudioChunk(url: wav, start: 0, duration: 4, isTemporary: false)])
        defer { AudioChunker.cleanup(compressed) }
        XCTAssertEqual(compressed.first?.url.pathExtension, "m4a")
        XCTAssertTrue(FileManager.default.fileExists(atPath: wav.path), "library original must never be deleted")
    }

    func testTransientErrorClassification() {
        XCTAssertTrue(VoxError.isTransient(URLError(.secureConnectionFailed)))
        XCTAssertTrue(VoxError.isTransient(URLError(.networkConnectionLost)))
        XCTAssertTrue(VoxError.isTransient(URLError(.timedOut)))
        XCTAssertFalse(VoxError.isTransient(URLError(.userAuthenticationRequired)))
        XCTAssertTrue(VoxError.isTransient(VoxError.message("OpenAI 500: server had an error")))
        XCTAssertTrue(VoxError.isTransient(VoxError.message("OpenAI 429: rate limited")))
        XCTAssertFalse(VoxError.isTransient(VoxError.message("OpenAI 401: invalid api key")))
    }

    private static func makeWav(_ url: URL, seconds: Double) throws {
        let rate = 16000.0
        let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!
        let f = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false])
        let frames = AVAudioFrameCount(seconds * rate)
        let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frames)!
        b.frameLength = frames
        for i in 0..<Int(frames) { b.floatChannelData![0][i] = sinf(Float(i) * 0.12) * 0.3 }
        try f.write(from: b)
    }
}
