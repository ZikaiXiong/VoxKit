import Foundation
import AVFoundation

/// Offline mixing of meeting tracks. All tracks are 16kHz mono WAV (the format
/// the recorder always produces), so mixing is a streaming sample-sum — no
/// resampling, no external tools. Output length = the longest input; per-track
/// gain is applied and the sum is soft-clipped to [-1, 1].
enum AudioMixer {
    static let sampleRate: Double = 16000

    @discardableResult
    static func mix(trackURLs: [URL], gains: [Float]? = nil, into dest: URL) throws -> TimeInterval {
        guard !trackURLs.isEmpty else {
            throw VoxError.message(L.t("No tracks to mix.", "没有可混合的音轨。"))
        }
        let files = try trackURLs.map { try AVAudioFile(forReading: $0) }
        let gain = gains ?? Array(repeating: Float(1), count: files.count)
        let maxFrames = files.map(\.length).max() ?? 0
        guard maxFrames > 0 else {
            throw VoxError.message(L.t("Tracks are empty.", "音轨为空。"))
        }

        let outFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: sampleRate, channels: 1, interleaved: true)!
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        let out = try AVAudioFile(forWriting: dest, settings: settings, commonFormat: .pcmFormatInt16, interleaved: true)

        let block: AVAudioFrameCount = 16384
        for f in files { f.framePosition = 0 }
        // AVAudioFile.processingFormat is float32 regardless of the on-disk int16
        let inBufs = files.map { AVAudioPCMBuffer(pcmFormat: $0.processingFormat, frameCapacity: block)! }
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: block) else {
            throw VoxError.message(L.t("Audio buffer allocation failed", "音频缓冲分配失败"))
        }
        var acc = [Float](repeating: 0, count: Int(block))

        var remaining = maxFrames
        while remaining > 0 {
            let n = AVAudioFrameCount(min(Int64(block), remaining))
            for i in 0..<Int(n) { acc[i] = 0 }
            for (idx, f) in files.enumerated() {
                let buf = inBufs[idx]
                buf.frameLength = 0
                try? f.read(into: buf, frameCount: n)
                let got = Int(buf.frameLength)
                guard got > 0, let ch = buf.floatChannelData?[0] else { continue }
                let g = gain[idx]
                for j in 0..<got { acc[j] += ch[j] * g }
            }
            outBuf.frameLength = n
            if let outCh = outBuf.int16ChannelData?[0] {
                for j in 0..<Int(n) {
                    let v = max(-1, min(1, acc[j]))          // soft clip
                    outCh[j] = Int16(v * 32767)
                }
            }
            try out.write(from: outBuf)
            remaining -= Int64(n)
        }
        return Double(maxFrames) / sampleRate
    }
}
