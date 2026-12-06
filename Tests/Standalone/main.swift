import Foundation
import AVFoundation
import AudioToolbox
import CoreAudio

// Standalone, dependency-free test harness for the audio support utilities.
//
// Why this exists alongside the XCTest target: this machine (and the project's
// own build.sh) uses the Command Line Tools `swiftc` directly — there's no full
// Xcode, so SwiftPM/`swift test` can't compile a package manifest. This harness
// compiles the SAME pure source files (AudioSupport.swift, AudioDeviceManager.swift)
// with swiftc and asserts the same things, so the logic is verifiable here.
//
// Run with: ./scripts/run-tests.sh
// (The XCTest files under Tests/VoxKitTests mirror these for CI with full Xcode.)

var failures = 0
func check(_ cond: Bool, _ msg: String) {
    if cond { print("  ✓ \(msg)") } else { print("  ✗ FAIL: \(msg)"); failures += 1 }
}
func eq<T: Equatable>(_ a: T, _ b: T, _ msg: String) {
    check(a == b, "\(msg)  (got \(a), expected \(b))")
}

print("AudioFormatUtil.converterOutputCapacity")
eq(AudioFormatUtil.converterOutputCapacity(inputFrames: 1024, fromSampleRate: 48000, toSampleRate: 16000), 406, "48k→16k, 1024 frames")
eq(AudioFormatUtil.converterOutputCapacity(inputFrames: 1200, fromSampleRate: 24000, toSampleRate: 16000), 864, "24k→16k (AirPods case), 1200 frames")
eq(AudioFormatUtil.converterOutputCapacity(inputFrames: 512, fromSampleRate: 16000, toSampleRate: 16000), 576, "equal rate, 512 frames")
eq(AudioFormatUtil.converterOutputCapacity(inputFrames: 500, fromSampleRate: 8000, toSampleRate: 16000), 1064, "8k→16k upsample, 500 frames")
eq(AudioFormatUtil.converterOutputCapacity(inputFrames: 0, fromSampleRate: 48000, toSampleRate: 16000), 0, "zero input frames → 0")
eq(AudioFormatUtil.converterOutputCapacity(inputFrames: 1024, fromSampleRate: 0, toSampleRate: 16000), 0, "zero in-rate → 0")
eq(AudioFormatUtil.converterOutputCapacity(inputFrames: 1024, fromSampleRate: 48000, toSampleRate: 0), 0, "zero out-rate → 0")

print("AudioFormatUtil canonical format")
eq(AudioFormatUtil.canonicalOutput.sampleRate, 16000, "canonical sample rate")
eq(AudioFormatUtil.canonicalOutput.channelCount, 1, "canonical channel count")
check(AudioFormatUtil.canonicalOutput.commonFormat == .pcmFormatInt16, "canonical is int16")
let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 2, interleaved: false)!
eq(fmt.logDescription, "48000Hz 2ch float32 (non-inter)", "logDescription is compact")

print("AudioDeviceManager.resolution (device fallback)")
func dev(_ uid: String, _ id: AudioDeviceID) -> AudioDeviceManager.Device { .init(id: uid, name: uid, audioID: id) }
eq(AudioDeviceManager.resolution(uid: "", in: [dev("a", 1)]), .systemDefault, "empty UID → systemDefault")
eq(AudioDeviceManager.resolution(uid: "WirelessMicRx", in: [dev("BuiltInMic", 11), dev("WirelessMicRx", 77)]),
   .resolved(77), "known UID → resolved(audioID)")
eq(AudioDeviceManager.resolution(uid: "WirelessMicRx", in: [dev("BuiltInMic", 11)]),
   .unavailable, "missing UID (mic vanished) → unavailable")
eq(AudioDeviceManager.resolution(uid: "x", in: []), .unavailable, "empty device list → unavailable")
eq(AudioDeviceManager.resolution(uid: "Mic", in: [dev("Mic", 1), dev("Mic2", 2)]), .resolved(1), "exact match, not prefix")

print("TTSChunker.split")
eq(TTSChunker.split("你好。", limit: 100), ["你好。"], "short text → single chunk")
eq(TTSChunker.split("", limit: 100), [], "empty text → no chunks")
let zh = String(repeating: "这是一个中文句子。", count: 80)          // 720 chars
let zhChunks = TTSChunker.split(zh, limit: 100)
check(zhChunks.allSatisfy { $0.count <= 100 }, "zh chunks within limit (max \(zhChunks.map(\.count).max() ?? 0))")
eq(zhChunks.joined(), zh, "zh split is lossless")
check(zhChunks.allSatisfy { $0.hasSuffix("。") }, "zh chunks end at sentence boundaries")
let en = String(repeating: "This is a sentence. ", count: 50)     // 1000 chars
let enChunks = TTSChunker.split(en, limit: 90)
eq(enChunks.joined(), en, "en split is lossless")
check(enChunks.allSatisfy { $0.count <= 90 }, "en chunks within limit")
let longSentence = String(repeating: "字", count: 250)            // no boundaries at all
let hs = TTSChunker.split(longSentence, limit: 100)
eq(hs.count, 3, "250 boundary-less chars → 3 hard chunks")
eq(hs.joined(), longSentence, "hard split is lossless")
check(hs.allSatisfy { $0.count <= 100 }, "hard chunks within limit")
let clause = String(repeating: "a", count: 80) + "，" + String(repeating: "b", count: 80) + "。"
let cc = TTSChunker.split(clause, limit: 100)
eq(cc.count, 2, "over-long sentence falls back to clause split")
check(cc[0].hasSuffix("，"), "clause keeps its comma")
eq(cc.joined(), clause, "clause split is lossless")

print("TTSChunker.sentences")
let sents = TTSChunker.sentences(in: "他说：“你好吗？”然后走了。")
eq(sents.count, 2, "closing quote attaches to its sentence")
check(sents[0].hasSuffix("？”"), "quote stays with the terminator")
eq(TTSChunker.sentences(in: "Pi is 3.14159, fine. Next one.").count, 2, "decimal point does not terminate")
eq(TTSChunker.sentences(in: "第一段。\n\n第二段。").count, 2, "newlines attach to the preceding sentence")

print("AudioChunker.speechKeptRanges (silence detection, probe 0.2s)")
func prof(_ pieces: [(Float, Int)]) -> [Float] { pieces.flatMap { Array(repeating: $0.0, count: $0.1) } }
// 5s speech + 30s silence + 5s speech → cut the middle, keep 0.75s pads
let p1 = prof([(0.05, 25), (0.0005, 150), (0.05, 25)])
let k1 = AudioChunker.speechKeptRanges(profile: p1, probe: 0.2, minSilenceSeconds: 5)
eq(k1.count, 2, "long gap → two kept ranges")
eq(k1[0], 0..<29, "head keeps speech + 0.75s pad")
eq(k1[1], 171..<200, "tail keeps 0.75s pad + speech")
// Whispered speech (0.004 RMS) stays above the noise-floor-tracking threshold
let p2 = prof([(0.004, 50), (0.0005, 150), (0.004, 50)])
let k2 = AudioChunker.speechKeptRanges(profile: p2, probe: 0.2, minSilenceSeconds: 5)
eq(k2.count, 2, "whisper is speech, not silence (only the true gap is cut)")
check(k2[0].contains(10) && k2[1].contains(240), "whisper windows kept on both sides")
// A 4s pause is under the 5s minimum → untouchable
let p3 = prof([(0.05, 25), (0.0005, 20), (0.05, 25)])
eq(AudioChunker.speechKeptRanges(profile: p3, probe: 0.2, minSilenceSeconds: 5), [0..<70], "4s pause is never cut")
// Noisy room: floor above the absolute cap → fail open, cut nothing
let p4 = prof([(0.02, 40), (0.012, 150), (0.05, 40)])
eq(AudioChunker.speechKeptRanges(profile: p4, probe: 0.2, minSilenceSeconds: 5), [0..<230], "noisy room fails open (nothing cut)")
// Continuous speech → untouched
eq(AudioChunker.speechKeptRanges(profile: prof([(0.05, 300)]), probe: 0.2, minSilenceSeconds: 5), [0..<300], "continuous speech untouched")

print("AudioChunker.prepareChunks silence compaction (end-to-end on a synthesized WAV)")
func makeSpeechSilenceWav(_ url: URL) -> Bool {
    let rate = 16000.0
    guard let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false) else { return false }
    do {
        let f = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false])
        func write(seconds: Double, amp: Float) throws {
            let frames = AVAudioFrameCount(seconds * rate)
            guard let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frames) else { return }
            b.frameLength = frames
            for i in 0..<Int(frames) { b.floatChannelData![0][i] = sinf(Float(i) * 0.12) * amp }
            try f.write(from: b)
        }
        try write(seconds: 2, amp: 0.3)     // "speech"
        try write(seconds: 12, amp: 0.0)    // dead silence
        try write(seconds: 2, amp: 0.3)     // "speech"
        return true
    } catch { return false }
}
do {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("voxkit-silence-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }
    let wav = tmp.appendingPathComponent("in.wav")
    check(makeSpeechSilenceWav(wav), "synthesized 2s speech + 12s silence + 2s speech")
    let (chunks, trimmed) = try AudioChunker.prepareChunks(source: wav, maxChunkSeconds: 600,
                                                           boostQuiet: false, skipSilence: true)
    eq(chunks.count, 1, "still a single chunk")
    check(abs(trimmed - 10.4) < 0.45, "trimmed ≈ 10.4s of the 12s gap (got \(trimmed))")
    let out = try AVAudioFile(forReading: chunks[0].url)
    let outDur = Double(out.length) / out.processingFormat.sampleRate
    check(abs(outDur - (16.0 - trimmed)) < 0.5, "compacted audio ≈ \(16.0 - trimmed)s (got \(outDur))")
    let (noSkip, trimmed0) = try AudioChunker.prepareChunks(source: wav, maxChunkSeconds: 600,
                                                            boostQuiet: false, skipSilence: false)
    check(trimmed0 == 0 && noSkip.count == 1 && noSkip[0].url == wav, "toggle off → original audio untouched")
    AudioChunker.cleanup(chunks)
} catch {
    check(false, "silence compaction threw: \(error)")
}

print("AudioChunker.compressForUpload (WAV → m4a for flaky-network uploads)")
do {
    // Simulate a real chunk dir (temporary) + a library original (non-temporary)
    let chunkDir = FileManager.default.temporaryDirectory.appendingPathComponent("voxkit-chunks-test-\(UUID().uuidString)")
    let libDir = FileManager.default.temporaryDirectory.appendingPathComponent("voxkit-lib-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: chunkDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: libDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: chunkDir); try? FileManager.default.removeItem(at: libDir) }
    let tempWav = chunkDir.appendingPathComponent("chunk-000.wav")
    let libWav = libDir.appendingPathComponent("original.wav")
    check(makeSpeechSilenceWav(tempWav) && makeSpeechSilenceWav(libWav), "synthesized test WAVs")

    // Temporary chunk: converted, and its WAV dir cleaned up
    let compressed = AudioChunker.compressForUpload(
        [AudioChunk(url: tempWav, start: 0, duration: 16, isTemporary: true)])
    eq(compressed.count, 1, "one compressed chunk")
    eq(compressed[0].url.pathExtension, "m4a", "compressed to m4a")
    check(compressed[0].isTemporary, "compressed chunk is temporary")
    let wavSize = 16.0 * 32000
    let m4aSize = (try? FileManager.default.attributesOfItem(atPath: compressed[0].url.path)[.size] as? Int) ?? 0
    check(Double(m4aSize) < wavSize * 0.5, "m4a is much smaller than WAV (got \(m4aSize) bytes)")
    let readBack = try AVAudioFile(forReading: compressed[0].url)
    let dur = Double(readBack.length) / readBack.processingFormat.sampleRate
    check(abs(dur - 16.0) < 0.3, "m4a duration ≈ 16s (got \(dur))")
    check(!FileManager.default.fileExists(atPath: tempWav.path), "temporary WAV chunk dir cleaned up")
    AudioChunker.cleanup(compressed)

    // Library original: converted for upload, but the original file must survive
    let fromLib = AudioChunker.compressForUpload(
        [AudioChunk(url: libWav, start: 0, duration: 16, isTemporary: false)])
    eq(fromLib.first?.url.pathExtension, "m4a", "library file also compressed")
    check(FileManager.default.fileExists(atPath: libWav.path), "library original NEVER deleted")
    AudioChunker.cleanup(fromLib)
} catch {
    check(false, "compressForUpload threw: \(error)")
}

print("compressForUpload fidelity (AAC round-trip must preserve the waveform)")
do {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("voxkit-fid-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let wav = dir.appendingPathComponent("in.wav")
    check(makeSpeechSilenceWav(wav), "synthesized fidelity source")
    func rmsProfile(_ url: URL) throws -> [Float] {
        let f = try AVAudioFile(forReading: url)
        let sr = f.processingFormat.sampleRate
        let block = AVAudioFrameCount(sr)          // 1-second windows
        guard let buf = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: block) else { return [] }
        var out: [Float] = []
        while f.framePosition < f.length {
            buf.frameLength = 0
            try f.read(into: buf, frameCount: block)
            let n = Int(buf.frameLength)
            guard n > 0, let ch = buf.floatChannelData?[0] else { break }
            var sum: Float = 0
            for i in 0..<n { sum += ch[i] * ch[i] }
            out.append(sqrtf(sum / Float(n)))
        }
        return out
    }
    let original = try rmsProfile(wav)
    let compressed = AudioChunker.compressForUpload(
        [AudioChunk(url: wav, start: 0, duration: 16, isTemporary: false)])
    defer { AudioChunker.cleanup(compressed) }
    let roundTrip = try rmsProfile(compressed[0].url)
    eq(original.count, roundTrip.count, "same number of 1s windows")
    var worst: Float = 0
    for (a, b) in zip(original, roundTrip) where a > 0.01 {   // compare speech windows
        worst = max(worst, abs(a - b) / a)
    }
    check(worst < 0.15, "speech-window RMS within 15% after AAC round-trip (worst \(Int(worst * 100))%)")
    let silentOK = zip(original, roundTrip).allSatisfy { a, b in a > 0.01 || b < 0.02 }
    check(silentOK, "silent windows stay silent after AAC round-trip")
} catch {
    check(false, "fidelity check threw: \(error)")
}

print("QuickTime Audio (.qta) import")
/// Writes a real QuickTime-audio file (AAC stereo 48 kHz): 2 s tone, 12 s silence, 6 s tone.
func makeQTA(_ url: URL) -> Bool {
    guard let writer = try? AVAssetWriter(outputURL: url, fileType: AVFileType(rawValue: "com.apple.quicktime-audio")) else { return false }
    let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
        AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 128000])
    writer.add(input)
    guard writer.startWriting() else { return false }
    writer.startSession(atSourceTime: .zero)
    var asbd = AudioStreamBasicDescription(mSampleRate: 48000, mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, mBytesPerPacket: 4, mFramesPerPacket: 1,
        mBytesPerFrame: 4, mChannelsPerFrame: 2, mBitsPerChannel: 16, mReserved: 0)
    var fmt: CMAudioFormatDescription?
    CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0,
                                   magicCookie: nil, extensions: nil, formatDescriptionOut: &fmt)
    let total = 48000 * 20, block = 4800
    var pos = 0
    while pos < total {
        while !input.isReadyForMoreMediaData { usleep(1000) }
        var data = [Int16](repeating: 0, count: block * 2)
        for i in 0..<block {
            let sec = Double(pos + i) / 48000
            let v = (sec < 2 || sec >= 14) ? Int16(sin(Double(pos + i) * 0.06) * 9000) : 0
            data[2 * i] = v; data[2 * i + 1] = v
        }
        var bb: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: block * 4, blockAllocator: nil,
                                           customBlockSource: nil, offsetToData: 0, dataLength: block * 4, flags: 0, blockBufferOut: &bb)
        guard let bb, let fmt else { return false }
        data.withUnsafeBytes { _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: bb, offsetIntoDestination: 0, dataLength: block * 4) }
        var sb: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: bb, formatDescription: fmt, sampleCount: block,
            presentationTimeStamp: CMTime(value: CMTimeValue(pos), timescale: 48000), packetDescriptions: nil, sampleBufferOut: &sb)
        guard let sb, input.append(sb) else { return false }
        pos += block
    }
    input.markAsFinished()
    let done = DispatchSemaphore(value: 0)
    writer.finishWriting { done.signal() }
    done.wait()
    return writer.status == .completed
}
check(AudioChunker.importableExtensions.contains("qta"), "qta is on the import whitelist")
do {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("voxkit-qta-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let qta = dir.appendingPathComponent("memo.qta")
    check(makeQTA(qta), "synthesized a QuickTime-audio file (AAC stereo 48 kHz)")
    let wav = dir.appendingPathComponent("imported.wav")
    let dur = try AudioChunker.transcodeToStandardWAV(from: qta, to: wav)
    check(abs(dur - 20) < 0.2, "import decodes the full 20 s (got \(dur))")
    let imported = try AVAudioFile(forReading: wav)
    eq(imported.fileFormat.sampleRate, 16000, "imported as 16 kHz")
    eq(imported.fileFormat.channelCount, 1, "stereo downmixed to mono")
    let (qChunks, qTrim) = try AudioChunker.prepareChunks(source: wav, maxChunkSeconds: 600, skipSilence: true)
    check(abs(qTrim - 10.4) < 0.6, "silence skip works on imported qta audio (trimmed \(qTrim))")
    eq(AudioChunker.compressForUpload(qChunks).first?.url.pathExtension, "m4a", "uploads as AAC like any recording")
    check(FileManager.default.fileExists(atPath: qta.path), "the user's original .qta is untouched")
} catch {
    check(false, "qta import threw: \(error)")
}

print("Localization (every language resolves; nothing leaks from another language)")
do {
    defer { L.apply("system") }
    L.apply("en")
    eq(L.t("Tracks", "音轨"), "Tracks", "en → English")
    eq(L.t("Closes after \(6) s", "\(6) 秒后关闭"), "Closes after 6 s", "en sentence with a value")
    L.apply("zh")
    eq(L.t("Tracks", "音轨"), "音轨", "zh → Chinese")
    for (lang, tracks, closes, part) in [("es", "Pistas", "Se cierra tras 6 s", "Parte 2/7…"),
                                         ("fr", "Pistes", "Se ferme après 6 s", "Partie 2/7…"),
                                         ("ja", "トラック", "6 秒後に閉じる", "パート 2/7…")] {
        L.apply(lang)
        eq(L.t("Tracks", "音轨"), tracks, "\(lang): plain string")
        eq(L.t("Closes after \(6) s", "\(6) 秒后关闭"), closes,
           "\(lang): sentence with a value (and the longer template beats the bare '%@ s')")
        eq(L.t("Part \(2)/\(7)…", "第 \(2)/\(7) 段…"), part, "\(lang): two values in order")
        eq(L.t("Local Whisper (MLX)", "本地 Whisper (MLX)").contains("本地"), false, "\(lang): no Chinese in a service name")
        eq(L.t("zzz not a real string \(1)", "中文"), "zzz not a real string 1",
           "\(lang): unknown string falls back to English, never Chinese")
    }
    L.apply("es")
    eq(L.t("\(5) min", "\(5) 分钟"), "5 min", "es: '%@ min'")
    eq(L.t("\(1200) chars", "\(1200) 字"), "1200 caracteres", "es: '%@ chars'")
}

print("Parallel (bounded chunk concurrency)")
eq(Parallel.limit(for: Providers.openai), 4, "cloud services: 4 chunks in flight")
eq(Parallel.limit(for: Providers.custom), 4, "custom endpoint: 4 chunks in flight")
eq(Parallel.limit(for: Providers.apple), 1, "Apple's recognizer: one at a time")
eq(Parallel.limit(for: Providers.whisperLocal), 1, "local Whisper: one at a time")
final class PeakCounter: @unchecked Sendable {
    private let lock = NSLock(); private var now = 0; private(set) var peak = 0
    func enter() { lock.lock(); now += 1; peak = max(peak, now); lock.unlock() }
    func leave() { lock.lock(); now -= 1; lock.unlock() }
}
final class ResultBox<T>: @unchecked Sendable { var value: T? }
func blocking<T>(_ body: @escaping @Sendable () async -> T) -> T {
    let done = DispatchSemaphore(value: 0)
    let box = ResultBox<T>()
    Task.detached { box.value = await body(); done.signal() }
    done.wait()
    return box.value!
}
let counter = PeakCounter()
let t0 = Date()
let mapped: [String] = blocking {
    await Parallel.map(count: 10, limit: 4) { index in
        counter.enter()
        // later chunks finish FIRST within a batch, to prove order never depends on completion
        try? await Task.sleep(nanoseconds: UInt64(200_000_000 - (index % 4) * 40_000_000))
        counter.leave()
        return "piece\(index)"
    }
}
let elapsed = Date().timeIntervalSince(t0)
eq(mapped, (0..<10).map { "piece\($0)" }, "results come back in chunk order, whatever order they finished in")
eq(counter.peak, 4, "never more than 4 in flight, and it does reach 4")
check(elapsed < 1.0, "10 chunks take ~3 rounds, not 10 (\(String(format: "%.2f", elapsed))s vs ~1.4s one by one)")
eq(blocking { await Parallel.map(count: 0, limit: 4) { $0 } }, [], "no chunks → no work")
eq(blocking { await Parallel.map(count: 3, limit: 1) { $0 * 2 } }, [0, 2, 4], "limit 1 is plain sequential")

print("Local Whisper (MLX) — real end-to-end run, only when it is installed on this Mac")
check(Providers.all.contains { $0.id == LocalWhisper.providerID }, "local Whisper is a selectable service")
eq(LocalWhisper.repo(for: "whisper-large-v3-turbo"), "mlx-community/whisper-large-v3-turbo", "model name maps to its MLX repo")
/// Speaks `text` into a 16 kHz mono WAV with the system synthesizer.
func speak(_ text: String, voice: String?, to url: URL) -> Bool {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
    p.arguments = (voice.map { ["-v", $0] } ?? []) + ["-o", url.path, "--data-format=LEI16@16000", text]
    do { try p.run() } catch { return false }
    p.waitUntilExit()
    return p.terminationStatus == 0 && FileManager.default.fileExists(atPath: url.path)
}
let localModel = Providers.whisperLocal.models[0]
if let reason = LocalWhisper.unavailableReason(model: localModel) {
    print("  (skipped: \(reason))")
} else {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("voxkit-lw-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let enWav = dir.appendingPathComponent("en.wav"), zhWav = dir.appendingPathComponent("zh.wav")
    let tw = Date()
    blocking { await LocalWhisper.shared.warmUp(model: localModel) }
    let coldWarm = Date().timeIntervalSince(tw)
    let tw2 = Date()
    blocking { await LocalWhisper.shared.warmUp(model: localModel) }
    check(Date().timeIntervalSince(tw2) < 0.3, "warm-up is a no-op once warm (first one took \(String(format: "%.1f", coldWarm))s)")
    if speak("The quick brown fox jumps over the lazy dog. Linear programming is fun.", voice: "Samantha", to: enWav) {
        let t0 = Date()
        let en: Result<String, Error> = blocking {
            do { return .success(try await LocalWhisper.shared.transcribe(audio: enWav, model: localModel, language: nil, prompt: nil)) }
            catch { return .failure(error) }
        }
        let cold = Date().timeIntervalSince(t0)
        let enText = (try? en.get()) ?? "ERROR: \(en)"
        check(enText.lowercased().contains("quick brown fox") && enText.lowercased().contains("linear programming"),
              "English speech transcribed (\(String(format: "%.1f", cold))s after warm-up): \(enText)")
        check(!enText.contains("以下内容"), "no Chinese lead-in leaks into English audio")
    } else { print("  (English voice unavailable — skipped)") }
    if speak("今天天气很好，我们下午去公园散步，然后讨论一下线性规划的问题。", voice: "Tingting", to: zhWav) {
        let t1 = Date()
        let zh: Result<String, Error> = blocking {
            do { return .success(try await LocalWhisper.shared.transcribe(audio: zhWav, model: localModel, language: nil, prompt: "Glossary: PDHG, conic program")) }
            catch { return .failure(error) }
        }
        let warm = Date().timeIntervalSince(t1)
        let zhText = (try? zh.get()) ?? "ERROR: \(zh)"
        check(zhText.contains("公园") && zhText.contains("线性规划"), "Chinese speech transcribed, auto-detected (\(String(format: "%.1f", warm))s warm): \(zhText)")
        check(zhText.contains("，") || zhText.contains(",") || zhText.contains("。"), "Chinese output is punctuated (lead-in applied)")
        check(!Learner.isPromptEcho(zhText) && !zhText.contains("Glossary"), "prompt is not echoed back")
        check(warm < 1.6, "a warm auto-language dictation takes about a second — one encoder pass, not two (\(String(format: "%.2f", warm))s)")
        // Two requests at once must both resolve to their own text
        let pair: [String] = blocking {
            async let a = try? LocalWhisper.shared.transcribe(audio: enWav, model: localModel, language: "en", prompt: nil)
            async let b = try? LocalWhisper.shared.transcribe(audio: zhWav, model: localModel, language: "zh", prompt: nil)
            return [await a ?? "", await b ?? ""]
        }
        check(pair[0].lowercased().contains("fox") && pair[1].contains("公园"), "overlapping requests each get their own reply")
    } else { print("  (Chinese voice unavailable — skipped)") }
    let missing: Result<String, Error> = blocking {
        do { return .success(try await LocalWhisper.shared.transcribe(audio: dir.appendingPathComponent("nope.wav"), model: localModel, language: nil, prompt: nil)) }
        catch { return .failure(error) }
    }
    if case .failure(let e) = missing {
        check(e.localizedDescription.count < 400, "a bad file fails cleanly and the helper survives: \(e.localizedDescription.prefix(90))")
    } else { check(false, "missing file should fail") }
    let after: String = blocking { (try? await LocalWhisper.shared.transcribe(audio: enWav, model: localModel, language: "en", prompt: nil)) ?? "" }
    check(after.lowercased().contains("fox"), "helper still answers after an error")
    blocking { await LocalWhisper.shared.shutdown() }
}

print("VoxError.isTransient (retry-worthy failures)")
check(VoxError.isTransient(URLError(.secureConnectionFailed)), "TLS reset is transient")
check(VoxError.isTransient(URLError(.networkConnectionLost)), "dropped connection is transient")
check(VoxError.isTransient(URLError(.timedOut)), "timeout is transient")
check(!VoxError.isTransient(URLError(.userAuthenticationRequired)), "auth failure is not transient")
check(VoxError.isTransient(VoxError.message("OpenAI 500: server had an error")), "HTTP 500 is transient")
check(VoxError.isTransient(VoxError.message("OpenAI 429: rate limited")), "HTTP 429 is transient")
check(!VoxError.isTransient(VoxError.message("OpenAI 401: invalid api key")), "HTTP 401 is not transient")

print("Keychain.has is prompt-free (existence check only — safe to run always)")
check(!Keychain.has(account: "voxkit-no-such-account-\(UUID().uuidString)"), "unknown account → not configured")
let hasStart = Date()
for account in ["openai", "groq", "custom"] {
    _ = Keychain.has(account: account)
}
check(Date().timeIntervalSince(hasStart) < 1.0,
      "status checks for every service return instantly — none waits on a permission prompt (\(String(format: "%.3f", Date().timeIntervalSince(hasStart)))s)")

// The Keychain self-test talks to the REAL login keychain. A freshly compiled
// test binary has a new code signature, so macOS may put up an access prompt
// for the test item — which blocks the whole run until someone clicks. Opt-in:
//   VOXKIT_KEYCHAIN_TEST=1 ./scripts/run-tests.sh
if ProcessInfo.processInfo.environment["VOXKIT_KEYCHAIN_TEST"] == "1" {
    print("Keychain (self-test on a dedicated test account; real keys untouched; NOTHING is ever deleted)")
    let acct = "voxkit-selftest"   // fixed name → repeated runs reuse ONE item, no keychain growth
    check(Keychain.set("k-123", account: acct), "set succeeds")
    eq(Keychain.get(account: acct), "k-123", "roundtrip read")
    check(Keychain.set("k-456", account: acct), "update-in-place succeeds")
    eq(Keychain.get(account: acct), "k-456", "updated value read back")
    check(Keychain.has(account: acct), "has() sees the item")
    Keychain.deactivate(account: acct)
    check(Keychain.get(account: acct) == nil, "deactivated account reads as no key")
    check(!Keychain.has(account: acct), "has() reports not configured")
    check(Keychain.itemExists(account: acct), "…but the Keychain item itself is STILL there (never deleted)")
    check(Keychain.set("k-789", account: acct), "saving again re-enables the account")
    eq(Keychain.get(account: acct), "k-789", "re-enabled value read back")
    UserDefaults.standard.removeObject(forKey: "keychain.disabled.\(acct)")   // tidy the local flag only
} else {
    print("Keychain self-test skipped (set VOXKIT_KEYCHAIN_TEST=1 to run; it may show a macOS keychain prompt)")
}

print("Learner vocabulary hygiene (the junk-lexicon fix)")
eq(Learner.sanitizeTerm("证据，"), "证据", "trailing CJK punctuation peeled")
eq(Learner.sanitizeTerm(" Ada Lovelace"), "Ada Lovelace", "leading space trimmed")
eq(Learner.sanitizeTerm("al-"), "al", "trailing hyphen peeled")
eq(Learner.sanitizeTerm("\u{8}deep"), "deep", "control characters stripped")
for junk in ["to", "or", "le", "tz", "al", "st", "out", "over", "man", "以及", "找"] {
    check(!Learner.isVocabularyWord(junk), "junk rejected: \(junk)")
}
for good in ["PDHG", "QS", "LP", "conic program", "Ada Lovelace", "polyhedral", "次梯度", "阈值"] {
    check(Learner.isVocabularyWord(good), "kept: \(good)")
}
let dirty = ["PDHG", "conic program", " to", "\u{8}deep", "al-", " Ada Lovelace", "or",
             "le", "man", "证据，", "找。", "tz", "里头", "over", "st", "ma", "nu", "证据"]
let washed = Learner.cleanedHotwords(dirty)
check(washed.contains("PDHG") && washed.contains("conic program") && washed.contains("Ada Lovelace")
      && washed.contains("deep") && washed.contains("证据"), "cleanup keeps real terms")
check(!washed.contains(where: { ["to", "or", "le", "man", "tz", "里头", "over", "st", "ma", "nu", "al", "找"].contains($0) }),
      "cleanup drops stopwords and fragments")
eq(washed.filter { $0 == "证据" }.count, 1, "cleanup dedupes ('证据，' folds into '证据')")

print("Learner: Chinese clauses are not terms (v2)")
for clause in ["然后我们那个算法的时候", "因为它总之有一个上界", "也在清单上",
               "下标h", "optimization文章", "但是和我们不是同一个问题", "s j"] {
    check(!Learner.isVocabularyWord(clause), "rejected: \(clause)")
}
for term in ["锥约束", "次梯度", "单纯形法", "对偶间隙", "error bound", "Ada Lovelace"] {
    check(Learner.isVocabularyWord(term), "kept: \(term)")
}
eq(Learner.vocabularyFromCorrection(original: "我们在分析追约束的问题", corrected: "我们在分析锥约束的问题"),
   [], "single-char CJK fix is too short to learn alone (add such terms by hand)")
eq(Learner.vocabularyFromCorrection(original: "这是一个Arrow bound", corrected: "这是一个error bound"),
   ["error"], "Latin fix learns the whole corrected word")

print("Learner.hotwordPrompt (order + budget)")
let lexOrder = LexiconData(hotwords: ["锥约束", "error bound", "PDHG", "conic program"])
eq(Learner.hotwordPrompt(lexOrder, chinese: true), "常用词汇：锥约束、error bound、PDHG、conic program", "newest-first order preserved")
let many = LexiconData(hotwords: (1...100).map { "term\($0)" })
let budgeted = Learner.hotwordPrompt(many, chinese: false) ?? ""
check(budgeted.hasPrefix("Glossary: term1, term2"), "budget keeps the HEAD (most recent) terms")
check(budgeted.count <= 240, "prompt stays within budget (\(budgeted.count) chars)")
check(!budgeted.contains("term100"), "tail terms dropped, not head")

print("Learner.vocabularyFromCorrection (whole-token expansion)")
let vocab1 = Learner.vocabularyFromCorrection(original: "the polyhedal cone", corrected: "the polyhedral cone")
eq(vocab1, ["polyhedral"], "partial-word diff expands to the full word")
let vocab2 = Learner.vocabularyFromCorrection(original: "我们用赛百味方法", corrected: "我们用次梯度方法")
eq(vocab2, ["次梯度"], "CJK replacement learned as the term itself")
let vocab3 = Learner.vocabularyFromCorrection(original: "hello world", corrected: "hello, world")
eq(vocab3, [], "punctuation-only edits learn nothing")

print("Learner.isPromptEcho")
check(Learner.isPromptEcho("Glossary: PDHG, conic program, 默认, to"), "English glossary echo caught")
check(Learner.isPromptEcho("常用词汇：PDHG、模型"), "Chinese glossary echo caught")
check(Learner.isPromptEcho("  以下是普通话的句子，请使用简体中文转写。"), "steering-hint echo caught")
check(!Learner.isPromptEcho("今天我们讨论 conic program 的对偶。"), "real speech is not an echo")

print("CloudTranscriber request shape (gpt-4o pause-truncation fix)")
func fieldNames(_ f: [(name: String, value: String)]) -> [String] { f.map(\.name) }
func value(_ f: [(name: String, value: String)], _ n: String) -> String? { f.first { $0.name == n }?.value }
check(CloudTranscriber.wantsServerChunking(providerID: "openai", model: "gpt-4o-transcribe"), "openai gpt-4o-transcribe → server chunking")
check(CloudTranscriber.wantsServerChunking(providerID: "openai", model: "gpt-4o-mini-transcribe"), "openai gpt-4o-mini-transcribe → server chunking")
check(CloudTranscriber.wantsServerChunking(providerID: "openai", model: "gpt-4o-transcribe-diarize"), "diarize → server chunking (required)")
check(!CloudTranscriber.wantsServerChunking(providerID: "openai", model: "whisper-1"), "whisper-1 → no chunking")
check(!CloudTranscriber.wantsServerChunking(providerID: "groq", model: "whisper-large-v3"), "groq → no chunking")
check(!CloudTranscriber.wantsServerChunking(providerID: "custom", model: "gpt-4o-transcribe"), "custom endpoint → no chunking (unknown support)")
let f4o = CloudTranscriber.formFields(model: "gpt-4o-transcribe", language: nil, prompt: "Glossary: PDHG", chunking: true)
eq(value(f4o, "chunking_strategy"), "auto", "4o request carries chunking_strategy=auto")
eq(value(f4o, "prompt"), "Glossary: PDHG", "4o request keeps the glossary prompt")
eq(value(f4o, "response_format"), "json", "4o uses json")
check(!fieldNames(f4o).contains("language"), "auto language → no language field")
let fDia = CloudTranscriber.formFields(model: "gpt-4o-transcribe-diarize", language: "zh", prompt: "x", chunking: true)
eq(value(fDia, "response_format"), "diarized_json", "diarize uses diarized_json")
check(!fieldNames(fDia).contains("prompt"), "diarize never sends a prompt")
eq(value(fDia, "language"), "zh", "explicit language passed through")
let fW = CloudTranscriber.formFields(model: "whisper-1", language: nil, prompt: nil, chunking: false)
check(!fieldNames(fW).contains("chunking_strategy"), "no-chunking request has no chunking field")

print("Learner.strippingCaptionHallucinations")
eq(Learner.strippingCaptionHallucinations("我觉得优先级一可以进行调整。字幕由Amara.org社区提供"),
   "我觉得优先级一可以进行调整。", "trailing caption credit removed")
eq(Learner.strippingCaptionHallucinations("[00:00] 请不吝点赞 订阅 转发 打赏支持明镜与点点栏目\n\n[00:05] 正文内容。"),
   "[00:05] 正文内容。", "hallucination-only line dropped with its timestamp")
eq(Learner.strippingCaptionHallucinations("[01:02] 说话人 A：字幕由Amara.org社区提供\n\n[01:05] 说话人 B：好的。"),
   "[01:05] 说话人 B：好的。", "speaker-labelled hallucination line dropped")
let clean = "Thank you for watching, everyone. 谢谢大家。"
eq(Learner.strippingCaptionHallucinations(clean), clean, "genuine speech untouched (no markers)")

print("LanguageDetect.simplified (ICU Hant→Hans)")
eq(LanguageDetect.simplified("這個東西我們還要拆到最後"), "这个东西我们还要拆到最后", "Traditional converts to Simplified")
eq(LanguageDetect.simplified("已经是简体的文本保持不变"), "已经是简体的文本保持不变", "Simplified passes through")
eq(LanguageDetect.simplified("Mixed 距離 and English"), "Mixed 距离 and English", "mixed text converts only the Han part")
check(LanguageDetect.shouldConvertToSimplified("Hello 我們去开会"), "Han anywhere → convert")
check(!LanguageDetect.shouldConvertToSimplified("こんにちは漢字テスト"), "kana present → never convert (Japanese)")
check(!LanguageDetect.shouldConvertToSimplified("Pure English text."), "no Han → no conversion")

print("TTSChunker.mergeToM4A")
func makeWav(_ url: URL, seconds: Double, rate: Double = 24000) -> Bool {
    guard let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false) else { return false }
    do {
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false])
        let frames = AVAudioFrameCount(seconds * rate)
        guard let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frames) else { return false }
        buf.frameLength = frames
        for i in 0..<Int(frames) { buf.floatChannelData![0][i] = sinf(Float(i) * 0.05) * 0.4 }
        try file.write(from: buf)
        return true
    } catch { return false }
}
do {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("voxkit-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }
    let a = tmp.appendingPathComponent("a.wav"), b = tmp.appendingPathComponent("b.wav")
    check(makeWav(a, seconds: 1.0) && makeWav(b, seconds: 0.5), "synthesized two source WAVs")
    let merged = tmp.appendingPathComponent("out.m4a")
    let dur = try TTSChunker.mergeToM4A(chunkURLs: [a, b], into: merged)
    check(abs(dur - 1.5) < 0.05, "merged duration ≈ 1.5s (got \(dur))")
    let readBack = try AVAudioFile(forReading: merged)
    let rbDur = Double(readBack.length) / readBack.processingFormat.sampleRate
    check(abs(rbDur - 1.5) < 0.15, "read-back .m4a duration ≈ 1.5s (got \(rbDur))")
} catch {
    check(false, "merge threw: \(error)")
}

print("")
if failures == 0 {
    print("✅ All checks passed")
} else {
    print("❌ \(failures) check(s) failed")
    exit(1)
}
