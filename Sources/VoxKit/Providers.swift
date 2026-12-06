import Foundation

/// A transcription service: Apple's recognizer, Whisper running locally, or an
/// OpenAI-compatible cloud API.
struct Provider: Identifiable, Hashable {
    let id: String
    /// English name; the UI shows the localized `displayName`
    let name: String
    let needsKey: Bool
    /// Base URL of the OpenAI-compatible API, e.g. https://api.openai.com/v1
    var baseURL = ""
    var models: [String] = []
    /// Whether the service takes a prompt (which is how the lexicon reaches it)
    var supportsPrompt = true
    /// Upload chunks as AAC rather than WAV — about a fifth of the size, which is
    /// what lets long uploads survive a flaky network. Only for services known
    /// to accept m4a.
    var compressesUploads = false
}

enum Providers {
    static let apple = Provider(id: "apple", name: "On-Device (Apple)", needsKey: false,
                                models: ["on-device"], supportsPrompt: false)

    static let whisperLocal = Provider(id: LocalWhisper.providerID, name: "Local Whisper (MLX)", needsKey: false,
                                       models: ["whisper-large-v3-turbo"])

    static let openai = Provider(id: "openai", name: "OpenAI", needsKey: true,
                                 baseURL: "https://api.openai.com/v1",
                                 models: ["gpt-4o-mini-transcribe", "gpt-4o-transcribe", "gpt-4o-transcribe-diarize"],
                                 compressesUploads: true)

    static let groq = Provider(id: "groq", name: "Groq", needsKey: true,
                               baseURL: "https://api.groq.com/openai/v1",
                               models: ["whisper-large-v3-turbo", "whisper-large-v3"],
                               compressesUploads: true)

    /// Any OpenAI-compatible endpoint; URL and model names come from Settings.
    static let custom = Provider(id: "custom", name: "Custom (OpenAI-compatible)", needsKey: true)

    static let all = [apple, whisperLocal, openai, groq, custom]
    static let cloud = [openai, groq, custom]

    static func by(_ id: String) -> Provider {
        all.first { $0.id == id } ?? apple
    }

    /// Name to show for a stored provider id. Old transcripts may carry the id
    /// of a service this version no longer offers; those show the id itself.
    static func displayName(forID id: String) -> String {
        all.first { $0.id == id }?.displayName ?? id
    }
}

/// The user-configured parts of the custom endpoint (stored in UserDefaults).
enum ProviderConfig {
    static func baseURL(_ p: Provider) -> String {
        p.id == "custom" ? (UserDefaults.standard.string(forKey: "base.custom") ?? "") : p.baseURL
    }

    static func models(_ p: Provider) -> [String] {
        guard p.id == "custom" else { return p.models }
        return (UserDefaults.standard.string(forKey: "models.custom") ?? "")
            .split(whereSeparator: { $0 == "," || $0 == "，" || $0 == "\n" })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }
}
