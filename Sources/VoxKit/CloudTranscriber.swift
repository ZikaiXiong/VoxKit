import Foundation

/// OpenAI-compatible /audio/transcriptions client (shared by OpenAI, Groq and custom services)
enum CloudTranscriber {
    /// Whether to request server-side VAD chunking (`chunking_strategy=auto`).
    /// Required for the diarize model. For OpenAI's other gpt-4o transcribe
    /// models it is the known fix for single-block decoding stopping early
    /// after a pause — silently dropping whatever was said next, very often the
    /// whole last sentence (widely reported; mini is affected too, less often).
    /// Official OpenAI only: compatible services may not know the field.
    static func wantsServerChunking(providerID: String, model: String) -> Bool {
        if model.contains("diarize") { return true }
        return providerID == "openai" && model.hasPrefix("gpt-4o") && model.contains("transcribe")
    }

    /// Multipart text fields for one request (pure, so the request shape is unit-tested).
    static func formFields(model: String, language: String?, prompt: String?,
                           chunking: Bool) -> [(name: String, value: String)] {
        let diarized = model.contains("diarize")
        var fields: [(name: String, value: String)] = [
            ("model", model),
            // Diarizing models return speaker-labeled segments
            ("response_format", diarized ? "diarized_json" : "json"),
        ]
        if chunking { fields.append(("chunking_strategy", "auto")) }
        if let language, !language.isEmpty { fields.append(("language", language)) }
        // The diarize model doesn't accept prompts
        if let prompt, !prompt.isEmpty, !diarized { fields.append(("prompt", prompt)) }
        return fields
    }

    /// `timeOffset` shifts diarized speaker timestamps by the chunk's position in
    /// the full recording, so multi-chunk meetings show one continuous timeline.
    static func transcribe(fileURL: URL, provider: Provider, model: String,
                           language: String?, prompt: String?,
                           timeOffset: TimeInterval = 0) async throws -> String {
        let base = ProviderConfig.baseURL(provider).trimmingCharacters(in: .whitespaces)
        guard !base.isEmpty else {
            throw VoxError.message(L.t("\(provider.displayName) has no API URL. Set it in Settings.",
                                       "\(provider.displayName) 没有配置 API 地址，请到「设置」填写"))
        }
        let endpoint = base.hasSuffix("/") ? base + "audio/transcriptions" : base + "/audio/transcriptions"
        guard let url = URL(string: endpoint) else {
            throw VoxError.message(L.t("Invalid API URL: \(endpoint)", "API 地址无效：\(endpoint)"))
        }
        guard let key = Keychain.get(account: provider.id), !key.isEmpty else {
            throw VoxError.message(L.t("\(provider.displayName) has no API key. Add one in Settings.",
                                       "\(provider.displayName) 还没有配置 API Key，请到「设置」填写"))
        }
        guard !model.isEmpty else {
            throw VoxError.message(L.t("\(provider.displayName) has no model selected", "\(provider.displayName) 没有选择模型"))
        }

        let audio = try Data(contentsOf: fileURL)
        let diarized = model.contains("diarize")
        let chunking = wantsServerChunking(providerID: provider.id, model: model)
        var (data, http) = try await post(url: url, key: key, audio: audio, fileURL: fileURL,
                                          fields: formFields(model: model, language: language,
                                                             prompt: prompt, chunking: chunking))
        // A proxy behind a custom OpenAI base URL may not know chunking_strategy:
        // retry once without it rather than fail (diarize can't do without it).
        if http.statusCode == 400, chunking, !diarized,
           errorMessage(from: data).lowercased().contains("chunking") {
            (data, http) = try await post(url: url, key: key, audio: audio, fileURL: fileURL,
                                          fields: formFields(model: model, language: language,
                                                             prompt: prompt, chunking: false))
        }
        guard http.statusCode == 200 else {
            throw VoxError.message("\(provider.displayName) \(http.statusCode): \(String(errorMessage(from: data).prefix(300)))")
        }
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            // diarized_json: format segments as "[mm:ss] Speaker A: …" paragraphs
            if diarized, let segments = obj["segments"] as? [[String: Any]], !segments.isEmpty {
                let lines = segments.compactMap { segment -> String? in
                    guard let text = (segment["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !text.isEmpty else { return nil }
                    let speaker = (segment["speaker"] as? String) ?? "?"
                    let start = ((segment["start"] as? Double) ?? 0) + timeOffset
                    return "[\(Format.mmss(start))] \(L.t("Speaker", "说话人")) \(speaker)\(L.t(": ", "："))\(text)"
                }
                if !lines.isEmpty { return lines.joined(separator: "\n\n") }
            }
            if let text = obj["text"] as? String {
                return text
            }
        }
        if let text = String(data: data, encoding: .utf8), !text.isEmpty {
            return text   // some services return plain text directly
        }
        throw VoxError.message(L.t("Could not parse response from \(provider.displayName)", "无法解析 \(provider.displayName) 的转写结果"))
    }

    private static func post(url: URL, key: String, audio: Data, fileURL: URL,
                             fields: [(name: String, value: String)]) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 900
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        let boundary = "voxkit-\(UUID().uuidString)"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        var body = Data()
        for field in fields {
            body.appendUTF8("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(field.name)\"\r\n\r\n\(field.value)\r\n")
        }
        let ext = fileURL.pathExtension.lowercased()
        let mime: String
        switch ext {
        case "wav": mime = "audio/wav"
        case "m4a", "mp4": mime = "audio/mp4"
        case "mp3": mime = "audio/mpeg"
        case "flac": mime = "audio/flac"
        case "ogg": mime = "audio/ogg"
        case "aiff", "aif": mime = "audio/aiff"
        default: mime = "application/octet-stream"
        }
        body.appendUTF8("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.\(ext.isEmpty ? "wav" : ext)\"\r\nContent-Type: \(mime)\r\n\r\n")
        body.append(audio)
        body.appendUTF8("\r\n--\(boundary)--\r\n")

        let (data, response) = try await URLSession.shared.upload(for: request, from: body)
        guard let http = response as? HTTPURLResponse else {
            throw VoxError.message(L.t("No response from the transcription service", "转写服务无响应"))
        }
        return (data, http)
    }

    private static func errorMessage(from data: Data) -> String {
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let err = obj["error"] as? [String: Any],
           let msg = err["message"] as? String {
            return msg
        }
        return String(data: data, encoding: .utf8) ?? ""
    }
}

extension Data {
    mutating func appendUTF8(_ string: String) {
        if let d = string.data(using: .utf8) { append(d) }
    }
}
