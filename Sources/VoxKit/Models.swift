import Foundation

// MARK: - Core types

enum VoxError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        if case .message(let m) = self { return m }
        return nil
    }

    /// Errors worth extra retries: transient server trouble (5xx / rate limits)
    /// or flaky-network transport failures (TLS resets, dropped connections,
    /// timeouts) — the exact failures long uploads hit on unstable networks.
    static func isTransient(_ error: Error) -> Bool {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut, .networkConnectionLost, .secureConnectionFailed,
                 .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed,
                 .notConnectedToInternet, .requestBodyStreamExhausted:
                return true
            default:
                return false
            }
        }
        let detail = error.localizedDescription
        return detail.contains(" 500") || detail.contains(" 502") || detail.contains(" 503")
            || detail.contains(" 429") || detail.lowercased().contains("timed out")
    }
}

enum TranscriptionMode: String, Codable, CaseIterable, Identifiable {
    case quick
    case meeting

    var id: String { rawValue }
    var label: String { self == .quick ? L.t("Quick Dictation", "快速听写") : L.t("Meeting", "会议记录") }
    var icon: String { self == .quick ? "bolt.fill" : "person.2.wave.2.fill" }
}

enum LanguageChoice: String, Codable, CaseIterable, Identifiable {
    case auto
    case zh
    case en
    case es
    case fr
    case ja

    var id: String { rawValue }
    var label: String {
        switch self {
        case .auto: return L.t("Auto Detect", "自动检测")
        case .zh: return "中文"
        case .en: return "English"
        case .es: return "Español"
        case .fr: return "Français"
        case .ja: return "日本語"
        }
    }
    /// `language` parameter sent to cloud APIs; omitted when auto-detecting
    var apiCode: String? { self == .auto ? nil : rawValue }
}

// MARK: - Transcript versions and sessions

struct TranscriptVersion: Codable, Identifiable, Hashable {
    var id = UUID()
    var date = Date()
    var providerID: String
    var model: String
    var language: String
    var originalText: String
    var correctedText: String?
    var chunkCount: Int = 1
    /// Something went wrong that the reader should know (failed chunks, failed cleanup)
    var note: String?
    /// For meeting transcripts: which track or mix this came from (Optional → migration-safe)
    var source: String?
    /// Stable id (UUID string) of the track/mix this transcript came from, so the
    /// meeting view can show each source's transcript individually even if labels
    /// collide or change. Optional → migration-safe (legacy rows match by `source`).
    var sourceID: String?

    /// Prefers the corrected text when available
    var displayText: String {
        if let c = correctedText, !c.isEmpty { return c }
        return originalText
    }
    var hasCorrection: Bool { (correctedText ?? "").isEmpty == false && correctedText != originalText }
}

struct Session: Codable, Identifiable, Hashable {
    /// How the title was set, so auto-renaming never overwrites a user's choice
    enum TitleState: String, Codable { case auto, aiNamed, userEdited }

    var id = UUID()
    var title: String
    var date = Date()
    var mode: TranscriptionMode
    var duration: TimeInterval
    var audioFileName: String
    var language: String = "auto"
    var transcripts: [TranscriptVersion] = []
    var currentTranscriptID: UUID?
    /// Pinned recordings are never auto-deleted
    var pinned: Bool = false
    var titleState: TitleState = .auto
    /// Multi-track meeting payload; nil for classic single-file recordings
    var meeting: MeetingData?

    var current: TranscriptVersion? {
        if let id = currentTranscriptID, let v = transcripts.first(where: { $0.id == id }) { return v }
        return transcripts.last
    }

    static func autoTitle(mode: TranscriptionMode, date: Date = Date()) -> String {
        "\(mode.label) \(Format.shortDate(date))"
    }
}

extension Session {
    /// Migration-safe decoding: Swift's synthesized decoder throws on missing keys,
    /// so existing sessions.json (without `pinned`/`titleState`) is read here with
    /// defaults. Encoding stays synthesized.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        date = try c.decodeIfPresent(Date.self, forKey: .date) ?? Date()
        mode = try c.decodeIfPresent(TranscriptionMode.self, forKey: .mode) ?? .quick
        duration = try c.decodeIfPresent(TimeInterval.self, forKey: .duration) ?? 0
        audioFileName = try c.decodeIfPresent(String.self, forKey: .audioFileName) ?? ""
        language = try c.decodeIfPresent(String.self, forKey: .language) ?? "auto"
        transcripts = try c.decodeIfPresent([TranscriptVersion].self, forKey: .transcripts) ?? []
        currentTranscriptID = try c.decodeIfPresent(UUID.self, forKey: .currentTranscriptID)
        pinned = try c.decodeIfPresent(Bool.self, forKey: .pinned) ?? false
        titleState = try c.decodeIfPresent(TitleState.self, forKey: .titleState) ?? .auto
        meeting = try c.decodeIfPresent(MeetingData.self, forKey: .meeting)
    }
}

// MARK: - Lexicon (user vocabulary)

/// The user's vocabulary: proper nouns, technical terms, frequent words.
/// Injected into transcription prompts and AI correction so these terms come out
/// spelled right. Learned from saved corrections and manual additions.
struct LexiconData: Codable {
    var hotwords: [String] = []
}

// MARK: - Generated speech (text-to-speech)

struct SpeechItem: Codable, Identifiable, Hashable {
    var id = UUID()
    var date = Date()
    var text: String
    var providerID: String
    var model: String
    var voice: String
    var fileName: String
    var duration: TimeInterval

    var preview: String {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.count > 80 ? String(t.prefix(80)) + "…" : t
    }
}

// MARK: - Formatting helpers

enum Format {
    static func mmss(_ t: TimeInterval) -> String {
        let s = Int(t.rounded())
        if s >= 3600 {
            return String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
        }
        return String(format: "%02d:%02d", s / 60, s % 60)
    }

    static func shortDate(_ d: Date) -> String {
        let f = DateFormatter()
        if L.zh {
            f.dateFormat = "M月d日 HH:mm"
        } else if L.lang == "en" {
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = "MMM d, HH:mm"
        } else {
            // Spanish / French / Japanese: month names and order in that language
            f.locale = Locale(identifier: L.lang)
            f.setLocalizedDateFormatFromTemplate("MMMdHHmm")
        }
        return f.string(from: d)
    }
}
