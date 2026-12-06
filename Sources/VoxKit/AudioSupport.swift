import Foundation
import AVFoundation
import AudioToolbox
import os

/// Shared, dependency-free helpers for the audio capture pipeline.
///
/// Everything here is pure (no hardware, no global state) so it can be unit
/// tested without a microphone — the error/format math is exactly the part that
/// used to be impossible to reason about when it was inlined in the recorder.

/// One subsystem-wide logger. Categories keep the mic recorder, the meeting
/// lanes, and device enumeration separable in Console.app / `log stream`.
enum AudioLog {
    static let recorder = Logger(subsystem: "com.zikai.voxkit", category: "recorder")
    static let meeting  = Logger(subsystem: "com.zikai.voxkit", category: "meeting")
    static let devices  = Logger(subsystem: "com.zikai.voxkit", category: "devices")
}

enum AudioFormatUtil {
    /// The app's canonical on-disk / transcription format: 16 kHz mono 16-bit PCM.
    /// Every capture source converts to this so the mixer and transcribers treat
    /// all tracks identically. (Force-unwrap is safe: these parameters are valid.)
    static let canonicalOutput = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                               sampleRate: 16000, channels: 1, interleaved: true)!

    /// AVAudioFile settings matching `canonicalOutput`.
    static let canonicalFileSettings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVSampleRateKey: 16000.0,
        AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 16,
        AVLinearPCMIsFloatKey: false,
        AVLinearPCMIsBigEndianKey: false,
    ]

    /// Frame capacity needed to hold `inputFrames` after resampling
    /// `fromSampleRate` → `toSampleRate`, with headroom for the resampler's
    /// fractional boundary. Pure so the conversion path is testable.
    static func converterOutputCapacity(inputFrames: AVAudioFrameCount,
                                        fromSampleRate: Double,
                                        toSampleRate: Double) -> AVAudioFrameCount {
        guard inputFrames > 0, fromSampleRate > 0, toSampleRate > 0 else { return 0 }
        let ratio = toSampleRate / fromSampleRate
        let scaled = (Double(inputFrames) * ratio).rounded(.up)
        let capped = min(scaled, Double(AVAudioFrameCount.max - 64))
        return AVAudioFrameCount(max(0, capped)) + 64
    }
}

extension AVAudioFormat {
    /// Compact one-line description for logs: "48000Hz 2ch float32 (non-inter)".
    var logDescription: String {
        let common: String
        switch commonFormat {
        case .pcmFormatFloat32: common = "float32"
        case .pcmFormatFloat64: common = "float64"
        case .pcmFormatInt16:   common = "int16"
        case .pcmFormatInt32:   common = "int32"
        case .otherFormat:      common = "other"
        @unknown default:       common = "?"
        }
        return "\(Int(sampleRate))Hz \(channelCount)ch \(common)\(isInterleaved ? "" : " (non-inter)")"
    }
}
