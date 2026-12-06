import Foundation
import AVFoundation

/// Text-to-speech: the system synthesizer (free, offline), OpenAI, or any
/// OpenAI-compatible /audio/speech endpoint. API keys are shared with
/// transcription.
enum TTSEngine {
    static let systemID = "system"
    static let providerIDs = [systemID, "openai", "custom"]

    /// A selectable voice: `id` is the API value, `label` what the picker shows
    struct Voice: Identifiable, Hashable {
        let id: String
        let label: String
    }

    /// Characters per request (OpenAI rejects more than 4096). Longer text is
    /// split at sentence boundaries, synthesized part by part and merged — the
    /// user never has to split anything.
    static let chunkLimit = 4000

    static func name(_ id: String) -> String {
        id == systemID ? L.t("System Voice (Apple)", "系统语音 (Apple)") : Providers.displayName(forID: id)
    }

    static func needsKey(_ id: String) -> Bool { id != systemID }

    static func models(_ id: String) -> [String] {
        id == "openai" ? ["gpt-4o-mini-tts", "tts-1-hd"] : []
    }

    static func voices(_ id: String) -> [Voice] {
        guard id == "openai" else { return [] }
        return ["alloy", "ash", "ballad", "coral", "echo", "fable", "nova", "onyx", "sage", "shimmer"]
            .map { Voice(id: $0, label: $0) }
    }

    static func defaultModel(_ id: String) -> String { models(id).first ?? "" }

    static func defaultVoice(_ id: String) -> String { voices(id).first?.id ?? "" }

    static func model(for id: String) -> String {
        let stored = UserDefaults.standard.string(forKey: "tts.model.\(id)") ?? ""
        if id != "custom", !models(id).isEmpty, !models(id).contains(stored) { return defaultModel(id) }
        return stored.isEmpty ? defaultModel(id) : stored
    }

    static func voice(for id: String) -> String {
        let stored = UserDefaults.standard.string(forKey: "tts.voice.\(id)") ?? ""
        if id != "custom", id != systemID, !voices(id).isEmpty, !voices(id).contains(where: { $0.id == stored }) {
            return defaultVoice(id)
        }
        return stored.isEmpty ? defaultVoice(id) : stored
    }

    /// System voices for the picker, current-UI-language ones first
    static func systemVoices() -> [AVSpeechSynthesisVoice] {
        let supported = ["zh", "en", "es", "fr", "ja"]
        let all = AVSpeechSynthesisVoice.speechVoices()
            .filter { voice in supported.contains(where: { voice.language.hasPrefix($0) }) }
            .sorted { ($0.language, $0.name) < ($1.language, $1.name) }
        let preferred = L.zh ? "zh" : "en"
        return all.sorted { ($0.language.hasPrefix(preferred) ? 0 : 1) < ($1.language.hasPrefix(preferred) ? 0 : 1) }
    }

    // MARK: Generation

    /// Synthesizes `text` into an audio file in `directory` and returns the
    /// ready-to-store item. Text over the provider's per-request cap is split at
    /// sentence boundaries, synthesized chunk by chunk (each retried once) and
    /// merged into a single file. `onProgress(done, total)` reports chunk
    /// progress on an arbitrary thread; it's only called when total > 1.
    static func generate(text: String, providerID: String, speed: Double, into directory: URL,
                         onProgress: (@Sendable (Int, Int) -> Void)? = nil) async throws -> SpeechItem {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw VoxError.message(L.t("Enter some text first", "请输入要朗读的文本"))
        }

        let model = model(for: providerID)
        let voice = voice(for: providerID)

        var duration: TimeInterval = 0
        let fileName: String
        if providerID == systemID {
            // The system synthesizer has no request cap — no splitting needed.
            fileName = "\(UUID().uuidString).caf"
            duration = try await synthesizeSystem(text: trimmed, voiceID: voice, speed: speed,
                                                  to: directory.appendingPathComponent(fileName))
        } else {
            let parts = TTSChunker.split(trimmed, limit: chunkLimit)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if parts.count <= 1 {
                fileName = "\(UUID().uuidString).mp3"
                let dest = directory.appendingPathComponent(fileName)
                let data = try await synthesizeCloudChunk(text: parts.first ?? trimmed, providerID: providerID,
                                                          model: model, voice: voice, speed: speed)
                try data.write(to: dest, options: .atomic)
                if let f = try? AVAudioFile(forReading: dest), f.processingFormat.sampleRate > 0 {
                    duration = Double(f.length) / f.processingFormat.sampleRate
                }
            } else {
                fileName = "\(UUID().uuidString).m4a"
                duration = try await synthesizeCloudMerged(parts: parts, providerID: providerID,
                                                           model: model, voice: voice, speed: speed,
                                                           to: directory.appendingPathComponent(fileName),
                                                           onProgress: onProgress)
            }
        }

        let voiceLabel: String
        if providerID == systemID {
            voiceLabel = systemVoiceName(voice)
        } else {
            voiceLabel = voices(providerID).first(where: { $0.id == voice })?.label ?? voice
        }
        return SpeechItem(text: trimmed, providerID: providerID, model: model,
                          voice: voiceLabel,
                          fileName: fileName, duration: duration)
    }

    private static func systemVoiceName(_ identifier: String) -> String {
        guard !identifier.isEmpty, let v = AVSpeechSynthesisVoice(identifier: identifier) else {
            return L.t("Default", "默认")
        }
        return v.name
    }

    // MARK: System synthesizer (writes a CAF file)

    private static func synthesizeSystem(text: String, voiceID: String, speed: Double, to url: URL) async throws -> TimeInterval {
        final class Holder: @unchecked Sendable {
            let synthesizer = AVSpeechSynthesizer()
            var file: AVAudioFile?
            var resumed = false
        }
        let holder = Holder()

        let utterance = AVSpeechUtterance(string: text)
        if !voiceID.isEmpty, let voice = AVSpeechSynthesisVoice(identifier: voiceID) {
            utterance.voice = voice
        } else {
            utterance.voice = AVSpeechSynthesisVoice(language: L.zh ? "zh-CN" : "en-US")
        }
        // AVSpeech rate: 0.5 is normal; map the 0.5×–2× UI slider into a usable band
        utterance.rate = Float(min(max(0.5 + (speed - 1.0) * 0.15, 0.2), 0.9))

        return try await withCheckedThrowingContinuation { continuation in
            holder.synthesizer.write(utterance) { buffer in
                guard let pcm = buffer as? AVAudioPCMBuffer else { return }
                if pcm.frameLength == 0 {
                    // Zero-length buffer marks the end of synthesis
                    guard !holder.resumed else { return }
                    holder.resumed = true
                    let duration = holder.file.map { Double($0.length) / $0.processingFormat.sampleRate } ?? 0
                    continuation.resume(returning: duration)
                    return
                }
                do {
                    if holder.file == nil {
                        holder.file = try AVAudioFile(forWriting: url, settings: pcm.format.settings)
                    }
                    try holder.file?.write(from: pcm)
                } catch {
                    guard !holder.resumed else { return }
                    holder.resumed = true
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    // MARK: Cloud chunk orchestration

    /// One cloud chunk with a single retry after a short pause (mirrors the
    /// transcription pipeline). Cancellation is never retried.
    private static func synthesizeCloudChunk(text: String, providerID: String, model: String,
                                             voice: String, speed: Double) async throws -> Data {
        do {
            return try await synthesizeCloud(text: text, providerID: providerID, model: model, voice: voice, speed: speed)
        } catch is CancellationError {
            throw CancellationError()
        } catch let e as URLError where e.code == .cancelled {
            throw CancellationError()
        } catch {
            try await Task.sleep(nanoseconds: 1_200_000_000)
            return try await synthesizeCloud(text: text, providerID: providerID, model: model, voice: voice, speed: speed)
        }
    }

    /// Multi-chunk path: synthesizes every part into a temp folder, then merges
    /// them into a single `.m4a` at `dest`. Returns the merged duration.
    private static func synthesizeCloudMerged(parts: [String], providerID: String, model: String,
                                              voice: String, speed: Double, to dest: URL,
                                              onProgress: (@Sendable (Int, Int) -> Void)?) async throws -> TimeInterval {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("voxkit-tts-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        var chunkURLs: [URL] = []
        for (index, part) in parts.enumerated() {
            onProgress?(index, parts.count)
            try Task.checkCancellation()
            do {
                let data = try await synthesizeCloudChunk(text: part, providerID: providerID, model: model,
                                                          voice: voice, speed: speed)
                let url = tmpDir.appendingPathComponent(String(format: "part-%03d.mp3", index))
                try data.write(to: url, options: .atomic)
                chunkURLs.append(url)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw VoxError.message(L.t("Part \(index + 1)/\(parts.count) failed: ",
                                           "第 \(index + 1)/\(parts.count) 段生成失败：")
                    + error.localizedDescription)
            }
        }
        onProgress?(parts.count, parts.count)   // all parts done — merging now

        do {
            return try await Task.detached(priority: .userInitiated) {
                try TTSChunker.mergeToM4A(chunkURLs: chunkURLs, into: dest)
            }.value
        } catch {
            try? FileManager.default.removeItem(at: dest)
            throw error
        }
    }

    // MARK: OpenAI-compatible /audio/speech

    private static func synthesizeCloud(text: String, providerID: String, model: String,
                                        voice: String, speed: Double) async throws -> Data {
        let provider = Providers.by(providerID)
        let base = ProviderConfig.baseURL(provider).trimmingCharacters(in: .whitespaces)
        guard !base.isEmpty,
              let url = URL(string: base.hasSuffix("/") ? base + "audio/speech" : base + "/audio/speech") else {
            throw VoxError.message(L.t("Invalid API URL for \(provider.displayName)", "\(provider.displayName) 的 API 地址无效"))
        }
        guard let key = Keychain.get(account: provider.id), !key.isEmpty else {
            throw VoxError.message(L.t("\(provider.displayName) has no API key (shared with transcription — add one in Settings)",
                                       "\(provider.displayName) 未配置 API Key（与转写共用，可在设置中填写）"))
        }
        guard !model.isEmpty else {
            throw VoxError.message(L.t("Enter a TTS model name", "请填写语音模型名"))
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 300
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var payload: [String: Any] = [
            "model": model,
            "input": text,
            "voice": voice,
            "response_format": "mp3",
        ]
        if abs(speed - 1.0) > 0.01 { payload["speed"] = speed }
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw VoxError.message(L.t("No response from \(provider.displayName)", "\(provider.displayName) 无响应"))
        }
        guard http.statusCode == 200 else {
            var message = String(data: data, encoding: .utf8) ?? ""
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let err = obj["error"] as? [String: Any], let msg = err["message"] as? String {
                message = msg
            }
            throw VoxError.message("\(provider.displayName) \(http.statusCode): \(String(message.prefix(300)))")
        }
        guard data.count > 200 else {
            throw VoxError.message(L.t("\(provider.displayName) returned empty audio", "\(provider.displayName) 返回的音频为空"))
        }
        return data
    }
}
