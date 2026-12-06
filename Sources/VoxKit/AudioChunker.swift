import Foundation
import AVFoundation

struct AudioChunk {
    let url: URL
    let start: TimeInterval
    let duration: TimeInterval
    let isTemporary: Bool
}

/// Automatic splitting of long audio: cuts at the quietest spot near each target boundary to avoid slicing mid-sentence.
/// Optionally compacts long silences away first (smaller uploads → lower cost).
/// Chunks are normalized to 16kHz mono WAV, which any model accepts.
enum AudioChunker {
    private static let probe: Double = 0.2   // RMS sampling window (seconds)

    /// Splits `source` into transcription-ready chunks. With `skipSilence`, runs
    /// of silence of at least `minSilenceSeconds` are cut out first (0.75 s of
    /// breathing room is kept at each edge) and `trimmedSeconds` reports how much
    /// was removed. Chunk `start` values are positions in the (possibly
    /// compacted) audio that is actually transcribed.
    static func prepareChunks(source: URL, maxChunkSeconds: Double, boostQuiet: Bool = false,
                              skipSilence: Bool = false,
                              minSilenceSeconds: Double = 5) throws -> (chunks: [AudioChunk], trimmedSeconds: Double) {
        var src = try AVAudioFile(forReading: source)
        let sr = src.processingFormat.sampleRate
        guard sr > 0, src.length > 0 else { throw VoxError.message(L.t("Audio file is unreadable or empty", "音频文件无法读取或为空")) }
        var total = Double(src.length) / sr

        // Quiet-audio boost: scan the peak once and amplify low-level recordings so
        // soft/breathy speech reaches the model with usable dynamic range.
        var gain = boostQuiet ? quietBoostGain(of: src) : 1.0

        // One temp folder for everything this call writes; cleanup(_:) removes it.
        var tmpDir: URL?
        func ensureTmpDir() throws -> URL {
            if let tmpDir { return tmpDir }
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("voxkit-chunks-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            tmpDir = dir
            return dir
        }

        // 0. Optional silence compaction: detect speech via the loudness profile
        //    and rewrite the audio without the long gaps (gain applied in the same
        //    pass). The profile of the compacted audio is derived, not re-scanned.
        var trimmedSeconds: Double = 0
        var profile: [Float]?
        var compacted = false
        if skipSilence, total >= minSilenceSeconds * 2 {
            let full = try loudnessProfile(of: src)
            let kept = speechKeptRanges(profile: full, probe: probe, minSilenceSeconds: minSilenceSeconds)
            let keptWindows = kept.reduce(0) { $0 + $1.count }
            if keptWindows < full.count {
                let url = try ensureTmpDir().appendingPathComponent("compacted.wav")
                let ranges = kept.map { (start: Double($0.lowerBound) * probe,
                                         end: min(Double($0.upperBound) * probe, total)) }
                try writeRanges(of: src, ranges: ranges, into: url, gain: gain)
                trimmedSeconds = Double(full.count - keptWindows) * probe
                src = try AVAudioFile(forReading: url)
                total = Double(src.length) / src.processingFormat.sampleRate
                profile = kept.flatMap { Array(full[$0]) }
                gain = 1.0            // already baked into the compacted file
                compacted = true
            } else {
                profile = full        // reuse the scan for cut-point selection below
            }
        }

        // Short enough: one chunk. Reuse the compacted/original file directly when
        // no further gain pass is needed.
        if total <= maxChunkSeconds * 1.15 {
            if compacted {
                return ([AudioChunk(url: src.url, start: 0, duration: total, isTemporary: true)], trimmedSeconds)
            }
            if gain <= 1.01 {
                return ([AudioChunk(url: source, start: 0, duration: total, isTemporary: false)], trimmedSeconds)
            }
            let url = try ensureTmpDir().appendingPathComponent("boosted.wav")
            try writeRanges(of: src, ranges: [(0, total)], into: url, gain: gain)
            return ([AudioChunk(url: url, start: 0, duration: total, isTemporary: true)], trimmedSeconds)
        }

        // 1. Loudness profile of the audio being chunked (may be carried over)
        let workProfile = try profile ?? loudnessProfile(of: src)

        // 2. Pick cut points: the quietest spot within ±10s of each target
        var cuts: [Double] = [0]
        var target = maxChunkSeconds
        while target < total - 5 {
            let lastCut = cuts.last ?? 0
            let lo = max(Int((target - 10) / probe), Int((lastCut + 10) / probe))
            let hi = min(Int((target + 10) / probe), workProfile.count - 1)
            var best = min(max(lo, 0), workProfile.count - 1)
            if lo <= hi && lo >= 0 {
                for i in lo...hi where workProfile[i] < workProfile[best] { best = i }
            }
            let cut = Double(best) * probe
            guard cut > lastCut + 1 else { break }
            cuts.append(cut)
            target = cut + maxChunkSeconds
        }
        cuts.append(total)

        // 3. Write out the chunk files
        let dir = try ensureTmpDir()
        var chunks: [AudioChunk] = []
        for k in 0..<(cuts.count - 1) {
            let s = cuts[k], e = cuts[k + 1]
            guard e - s > 0.3 else { continue }
            let url = dir.appendingPathComponent(String(format: "chunk-%03d.wav", k))
            try writeRanges(of: src, ranges: [(s, e)], into: url, gain: gain)
            chunks.append(AudioChunk(url: url, start: s, duration: e - s, isTemporary: true))
        }
        guard !chunks.isEmpty else { throw VoxError.message(L.t("Audio splitting failed", "音频切割失败")) }
        return (chunks, trimmedSeconds)
    }

    // MARK: - Silence detection (conservative, whisper-friendly)

    /// Window ranges to KEEP after cutting long silences. Level-based but
    /// deliberately conservative:
    /// - the silence threshold hugs the measured noise floor (10th percentile
    ///   × 2) so quiet/whispered speech stays above it;
    /// - the threshold is capped at an absolute −44 dBFS: in noisy rooms the
    ///   floor itself exceeds the cap and nothing is ever cut (fails open);
    /// - only runs of at least `minSilenceSeconds` are cut, so word gaps and
    ///   sentence pauses are untouchable;
    /// - 0.75 s of each cut run's head and tail is kept as breathing room.
    static func speechKeptRanges(profile: [Float], probe: Double, minSilenceSeconds: Double) -> [Range<Int>] {
        let n = profile.count
        guard n > 0 else { return [] }
        let minRun = max(1, Int(minSilenceSeconds / probe))
        let pad = max(1, Int((0.75 / probe).rounded()))
        let noiseFloor = profile.sorted()[min(n - 1, n / 10)]
        let threshold = min(max(noiseFloor * 2, 0.0012), 0.006)

        var cutRanges: [Range<Int>] = []
        var runStart: Int?
        for i in 0...n {   // i == n acts as a sentinel that closes a trailing run
            let silent = i < n && profile[i] < threshold
            if silent {
                if runStart == nil { runStart = i }
            } else if let s = runStart {
                if i - s >= minRun {
                    let cut = (s + pad)..<(i - pad)
                    if !cut.isEmpty { cutRanges.append(cut) }
                }
                runStart = nil
            }
        }
        guard !cutRanges.isEmpty else { return [0..<n] }

        var kept: [Range<Int>] = []
        var pos = 0
        for cut in cutRanges {
            if cut.lowerBound > pos { kept.append(pos..<cut.lowerBound) }
            pos = cut.upperBound
        }
        if pos < n { kept.append(pos..<n) }
        return kept
    }

    static func cleanup(_ chunks: [AudioChunk]) {
        guard let first = chunks.first(where: { $0.isTemporary }) else { return }
        try? FileManager.default.removeItem(at: first.url.deletingLastPathComponent())
    }

    /// Transcodes chunk WAVs to AAC `.m4a` (~4× smaller) for providers that
    /// accept it — a 20-minute chunk drops from ~38 MB to ~9 MB, which is the
    /// difference between an upload that survives a flaky network and one that
    /// dies mid-transfer with a TLS reset. All-or-nothing: any conversion
    /// failure returns the original chunks untouched, so transcription never
    /// breaks over compression. The replaced temporary WAVs are cleaned up.
    static func compressForUpload(_ chunks: [AudioChunk]) -> [AudioChunk] {
        guard !chunks.isEmpty else { return chunks }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("voxkit-upload-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var out: [AudioChunk] = []
            for (index, chunk) in chunks.enumerated() {
                let url = dir.appendingPathComponent(String(format: "chunk-%03d.m4a", index))
                _ = try TTSChunker.mergeToM4A(chunkURLs: [chunk.url], into: url)
                out.append(AudioChunk(url: url, start: chunk.start, duration: chunk.duration, isTemporary: true))
            }
            cleanup(chunks)   // the WAVs are no longer needed (library originals are never temporary)
            return out
        } catch {
            AudioLog.recorder.error("upload compression failed, sending WAV: \(error.localizedDescription, privacy: .public)")
            try? FileManager.default.removeItem(at: dir)
            return chunks
        }
    }

    /// Transcodes any AVFoundation-readable audio (mp3/m4a/flac/aiff/...) into the
    /// library's standard 16kHz mono 16-bit WAV. Returns the duration in seconds.
    /// File extensions the importer accepts — the single source of truth for
    /// drag & drop, the open panel and the "unsupported format" message.
    /// `qta` is QuickTime Audio (Voice Memos / QuickTime Player recordings);
    /// AVAudioFile decodes its primary audio track like any other container.
    static let importableExtensions = ["wav", "mp3", "m4a", "aac", "flac", "aif", "aiff", "caf", "mp4", "qta"]

    static func transcodeToStandardWAV(from source: URL, to dest: URL) throws -> TimeInterval {
        let src = try AVAudioFile(forReading: source)
        let sampleRate = src.processingFormat.sampleRate
        guard sampleRate > 0, src.length > 0 else {
            throw VoxError.message(L.t("Audio file is unreadable or empty", "音频文件无法读取或为空"))
        }
        let total = Double(src.length) / sampleRate
        try writeRanges(of: src, ranges: [(0, total)], into: dest)
        return total
    }

    // MARK: - Internals

    /// Gain that lifts a quiet recording toward -1 dBFS. Returns 1.0 (no change)
    /// for recordings that are already loud enough, and is capped so near-silent
    /// noise floors aren't blown up into garbage.
    private static func quietBoostGain(of file: AVAudioFile) -> Float {
        let peak = peakAmplitude(of: file)
        guard peak > 0.0008 else { return 1.0 }   // essentially silent — don't amplify noise
        guard peak < 0.5 else { return 1.0 }       // already loud enough
        let target: Float = 0.89                    // ~ -1 dBFS
        return min(16, target / peak)               // cap at ~24 dB
    }

    private static func peakAmplitude(of file: AVAudioFile) -> Float {
        let block = AVAudioFrameCount(file.processingFormat.sampleRate * probe)
        guard let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: block) else { return 0 }
        var peak: Float = 0
        file.framePosition = 0
        while file.framePosition < file.length {
            buf.frameLength = 0
            guard (try? file.read(into: buf, frameCount: block)) != nil, buf.frameLength > 0 else { break }
            if let ch = buf.floatChannelData?[0] {
                for i in 0..<Int(buf.frameLength) { peak = max(peak, abs(ch[i])) }
            }
        }
        file.framePosition = 0
        return peak
    }


    private static func loudnessProfile(of file: AVAudioFile) throws -> [Float] {
        let sr = file.processingFormat.sampleRate
        let block = AVAudioFrameCount(sr * probe)
        guard let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: block) else {
            throw VoxError.message(L.t("Audio buffer allocation failed", "音频缓冲分配失败"))
        }
        var profile: [Float] = []
        file.framePosition = 0
        while file.framePosition < file.length {
            buf.frameLength = 0
            try file.read(into: buf, frameCount: block)
            if buf.frameLength == 0 { break }
            profile.append(rms(of: buf))
        }
        return profile
    }

    private static func rms(of buffer: AVAudioPCMBuffer) -> Float {
        guard let ch = buffer.floatChannelData?[0] else { return 0 }
        let n = Int(buffer.frameLength)
        guard n > 0 else { return 0 }
        var sum: Float = 0
        var count = 0
        var i = 0
        while i < n { sum += ch[i] * ch[i]; count += 1; i += 4 }
        return sqrtf(sum / Float(max(1, count)))
    }

    /// Streams one or more (start, end) second-ranges of `src` into a single
    /// 16 kHz mono 16-bit WAV at `url`, resampling and applying `gain` on the
    /// fly. Multiple ranges concatenate seamlessly (used for silence compaction).
    private static func writeRanges(of src: AVAudioFile, ranges: [(start: Double, end: Double)],
                                    into url: URL, gain: Float = 1.0) throws {
        let sr = src.processingFormat.sampleRate
        let outFormat = AudioFormatUtil.canonicalOutput
        let outFile = try AVAudioFile(forWriting: url, settings: AudioFormatUtil.canonicalFileSettings,
                                      commonFormat: .pcmFormatInt16, interleaved: true)
        guard let converter = AVAudioConverter(from: src.processingFormat, to: outFormat) else {
            throw VoxError.message(L.t("Could not create the audio converter", "音频格式转换器创建失败"))
        }
        let blockFrames: AVAudioFrameCount = 32768
        guard let inBuf = AVAudioPCMBuffer(pcmFormat: src.processingFormat, frameCapacity: blockFrames) else {
            throw VoxError.message(L.t("Audio buffer allocation failed", "音频缓冲分配失败"))
        }
        let ratio = outFormat.sampleRate / sr

        for range in ranges {
            guard range.end > range.start else { continue }
            src.framePosition = AVAudioFramePosition(range.start * sr)
            var remaining = AVAudioFrameCount(max(0, (range.end - range.start) * sr))
            while remaining > 0 {
                let toRead = min(blockFrames, remaining)
                inBuf.frameLength = 0
                try src.read(into: inBuf, frameCount: toRead)
                if inBuf.frameLength == 0 { break }
                remaining -= inBuf.frameLength

                let capacity = AVAudioFrameCount(Double(inBuf.frameLength) * ratio) + 64
                guard let outBuf = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: capacity) else { break }
                var fed = false
                var convError: NSError?
                let status = converter.convert(to: outBuf, error: &convError) { _, inputStatus in
                    if fed { inputStatus.pointee = .noDataNow; return nil }
                    fed = true
                    inputStatus.pointee = .haveData
                    return inBuf
                }
                if status == .error { throw convError ?? VoxError.message(L.t("Audio conversion failed", "音频转换失败")) }
                if gain > 1.01, let samples = outBuf.int16ChannelData?[0] {
                    let n = Int(outBuf.frameLength)
                    for i in 0..<n {
                        let amplified = Float(samples[i]) * gain
                        samples[i] = Int16(max(-32768, min(32767, amplified)))
                    }
                }
                if outBuf.frameLength > 0 { try outFile.write(from: outBuf) }
            }
        }
    }
}
