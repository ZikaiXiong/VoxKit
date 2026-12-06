import Foundation
import AVFoundation

/// Splits long text into cloud-TTS-sized chunks and merges the per-chunk audio
/// back into a single file — so callers never have to care about per-request
/// character limits.
///
/// `split` is pure string logic (unit-tested without hardware/network):
/// sentence-boundary aware, so chunk joints fall between sentences and the
/// concatenated audio sounds natural. `merge` is plain AVFoundation file IO.
enum TTSChunker {

    // MARK: Text splitting

    /// Splits `text` into pieces of at most `limit` characters, cutting at
    /// sentence boundaries whenever possible (then clause boundaries, then as a
    /// last resort mid-word). Lossless: `split(t, limit: n).joined() == t`.
    static func split(_ text: String, limit: Int) -> [String] {
        guard limit > 0 else { return text.isEmpty ? [] : [text] }
        guard text.count > limit else { return text.isEmpty ? [] : [text] }
        return pack(sentences(in: text), limit: limit) { longSentence in
            // A single sentence over the limit: retry at clause boundaries,
            // then cut by character count.
            pack(clauses(in: longSentence), limit: limit) { longClause in
                hardSplit(longClause, limit: limit)
            }
        }
    }

    /// Greedily packs `pieces` in order into chunks of at most `limit` characters.
    /// A piece longer than `limit` is broken up by `splitOversized` first.
    private static func pack(_ pieces: [String], limit: Int,
                             splitOversized: (String) -> [String]) -> [String] {
        var chunks: [String] = []
        var current = ""
        func flush() {
            if !current.isEmpty { chunks.append(current); current = "" }
        }
        for piece in pieces {
            if piece.count > limit {
                flush()
                chunks.append(contentsOf: splitOversized(piece))
            } else if current.count + piece.count <= limit {
                current += piece
            } else {
                flush()
                current = piece
            }
        }
        flush()
        return chunks
    }

    /// Splits after sentence terminators (CJK and Latin full stops, question and
    /// exclamation marks, ellipses, semicolons, newlines), keeping the
    /// terminator — plus any run of closing quotes/brackets — attached to its
    /// sentence. A "." only terminates when followed by whitespace, so "3.14",
    /// "Dr. Smith" (no — that one does break, acceptably) and "e.g.x" stay intact.
    static func sentences(in text: String) -> [String] {
        splitKeepingDelimiters(text, hard: "。！？!?…;；\n")
    }

    /// Clause-level fallback boundaries for a sentence that exceeds the limit.
    static func clauses(in text: String) -> [String] {
        splitKeepingDelimiters(text, hard: "，,、：:")
    }

    private static func splitKeepingDelimiters(_ text: String, hard: String) -> [String] {
        let hardSet = Set(hard)
        let closers = Set("”’」』）)\"'】]〉》")
        var out: [String] = []
        var current = ""
        var readyToBreak = false
        var previous: Character?
        for ch in text {
            if readyToBreak, !closers.contains(ch), !hardSet.contains(ch) {
                out.append(current)
                current = ""
                readyToBreak = false
            }
            current.append(ch)
            if hardSet.contains(ch) {
                readyToBreak = true
            } else if ch.isWhitespace, previous == "." {
                readyToBreak = true
            }
            previous = ch
        }
        if !current.isEmpty { out.append(current) }
        return out
    }

    /// Last resort: cut every `limit` characters.
    private static func hardSplit(_ text: String, limit: Int) -> [String] {
        var out: [String] = []
        var rest = Substring(text)
        while rest.count > limit {
            out.append(String(rest.prefix(limit)))
            rest = rest.dropFirst(limit)
        }
        if !rest.isEmpty { out.append(String(rest)) }
        return out
    }

    // MARK: Audio merging

    /// Decodes each chunk file (any AVFoundation-readable format — the cloud
    /// providers return MP3) and re-encodes the lot into one AAC `.m4a` at `dest`.
    /// Returns the merged duration in seconds. Chunks are concatenated as-is:
    /// they were split at sentence boundaries, so the synthesized audio already
    /// carries natural inter-sentence pauses.
    static func mergeToM4A(chunkURLs: [URL], into dest: URL) throws -> TimeInterval {
        guard !chunkURLs.isEmpty else {
            throw VoxError.message(L.t("No audio chunks to merge", "没有可合并的音频分段"))
        }
        try? FileManager.default.removeItem(at: dest)

        var outFile: AVAudioFile?
        var writtenFrames: Int64 = 0
        var outRate: Double = 0

        for url in chunkURLs {
            let inFile = try AVAudioFile(forReading: url)
            let inFormat = inFile.processingFormat
            guard inFormat.sampleRate > 0, inFormat.channelCount > 0 else {
                throw VoxError.message(L.t("A generated audio chunk is unreadable", "生成的音频分段无法读取"))
            }
            if outFile == nil {
                // First chunk fixes the output rate/channels. The AAC encoder
                // rejects bitrates outside the valid range for a given sample
                // rate (64 kb/s is INVALID at 16 kHz mono — the recorder's
                // canonical rate), so scale per channel: ~3 bits/sample capped
                // at 64 kb/s is always legal and transparent for speech.
                let perChannel = min(64_000, Int(inFormat.sampleRate) * 3)
                let settings: [String: Any] = [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: inFormat.sampleRate,
                    AVNumberOfChannelsKey: inFormat.channelCount,
                    AVEncoderBitRateKey: perChannel * Int(inFormat.channelCount),
                ]
                outFile = try AVAudioFile(forWriting: dest, settings: settings)
                outRate = outFile!.processingFormat.sampleRate
            }
            guard let outFile else { continue }
            writtenFrames += try append(inFile, to: outFile)
        }
        return outRate > 0 ? Double(writtenFrames) / outRate : 0
    }

    /// Streams `inFile` into `outFile`, converting when the formats differ
    /// (e.g. a provider switched sample rate between chunks). Returns the number
    /// of frames written in the output format.
    private static func append(_ inFile: AVAudioFile, to outFile: AVAudioFile) throws -> Int64 {
        let inFormat = inFile.processingFormat
        let outFormat = outFile.processingFormat
        let blockFrames: AVAudioFrameCount = 32768
        guard let inBuf = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: blockFrames) else {
            throw VoxError.message(L.t("Audio buffer allocation failed", "音频缓冲分配失败"))
        }
        let needsConversion = inFormat != outFormat
        let converter = needsConversion ? AVAudioConverter(from: inFormat, to: outFormat) : nil
        if needsConversion && converter == nil {
            throw VoxError.message(L.t("Could not create the audio converter", "音频格式转换器创建失败"))
        }

        var written: Int64 = 0
        while inFile.framePosition < inFile.length {
            inBuf.frameLength = 0
            try inFile.read(into: inBuf, frameCount: blockFrames)
            if inBuf.frameLength == 0 { break }

            if let converter {
                let capacity = AudioFormatUtil.converterOutputCapacity(
                    inputFrames: inBuf.frameLength,
                    fromSampleRate: inFormat.sampleRate,
                    toSampleRate: outFormat.sampleRate)
                guard capacity > 0,
                      let outBuf = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: capacity) else { break }
                var fed = false
                var convError: NSError?
                let status = converter.convert(to: outBuf, error: &convError) { _, inputStatus in
                    if fed { inputStatus.pointee = .noDataNow; return nil }
                    fed = true
                    inputStatus.pointee = .haveData
                    return inBuf
                }
                if status == .error {
                    throw convError ?? VoxError.message(L.t("Audio conversion failed", "音频转换失败"))
                }
                if outBuf.frameLength > 0 {
                    try outFile.write(from: outBuf)
                    written += Int64(outBuf.frameLength)
                }
            } else {
                try outFile.write(from: inBuf)
                written += Int64(inBuf.frameLength)
            }
        }
        return written
    }
}
