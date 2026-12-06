import XCTest
import AVFoundation
import AudioToolbox
@testable import VoxKit

/// Pure-logic tests for the audio format / conversion utilities. No hardware needed.
final class AudioFormatUtilTests: XCTestCase {

    // MARK: converterOutputCapacity(...)

    func testDownsample48kTo16k() {
        // 1024 frames at 48k → ~341 at 16k, plus the 64-frame headroom.
        let cap = AudioFormatUtil.converterOutputCapacity(inputFrames: 1024, fromSampleRate: 48000, toSampleRate: 16000)
        XCTAssertEqual(cap, AVAudioFrameCount(ceil(1024.0/3.0)) + 64)  // 342 + 64 = 406
        XCTAssertEqual(cap, 406)
    }

    func testDownsample24kTo16k() {
        // The AirPods case: 24 kHz default → 16 kHz output.
        let cap = AudioFormatUtil.converterOutputCapacity(inputFrames: 1200, fromSampleRate: 24000, toSampleRate: 16000)
        XCTAssertEqual(cap, 800 + 64)
    }

    func testUpsampleAndEqualRate() {
        // Equal rate → 1:1 plus headroom.
        XCTAssertEqual(AudioFormatUtil.converterOutputCapacity(inputFrames: 512, fromSampleRate: 16000, toSampleRate: 16000), 512 + 64)
        // Upsample 8k → 16k → doubles.
        XCTAssertEqual(AudioFormatUtil.converterOutputCapacity(inputFrames: 500, fromSampleRate: 8000, toSampleRate: 16000), 1000 + 64)
    }

    func testDegenerateInputsReturnZero() {
        XCTAssertEqual(AudioFormatUtil.converterOutputCapacity(inputFrames: 0, fromSampleRate: 48000, toSampleRate: 16000), 0)
        XCTAssertEqual(AudioFormatUtil.converterOutputCapacity(inputFrames: 1024, fromSampleRate: 0, toSampleRate: 16000), 0)
        XCTAssertEqual(AudioFormatUtil.converterOutputCapacity(inputFrames: 1024, fromSampleRate: 48000, toSampleRate: 0), 0)
    }

    // MARK: canonical format

    func testCanonicalOutputIs16kMonoInt16() {
        let f = AudioFormatUtil.canonicalOutput
        XCTAssertEqual(f.sampleRate, 16000)
        XCTAssertEqual(f.channelCount, 1)
        XCTAssertEqual(f.commonFormat, .pcmFormatInt16)
    }

    func testLogDescriptionIsCompact() {
        let f = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 2, interleaved: false)!
        XCTAssertEqual(f.logDescription, "48000Hz 2ch float32 (non-inter)")
    }
}
