import Foundation

/// UI localization. English is the source language: every string is written inline
/// as `L.t(english, chinese)`, and Spanish/French/Japanese resolve through the
/// `Translations` tables keyed by the English string (falling back to English).
/// Sentences with runtime values ("Part 2/7…") resolve through per-language
/// templates in which each interpolation is `%@`. `scripts/check-translations.py`
/// (run by the test script) fails when any UI string lacks a translation, so a
/// new string can't ship half-localized. The UI is rebuilt from scratch when the
/// language changes (see `LanguageScoped`).
enum L {
    static let supported = ["en", "zh", "es", "fr", "ja"]

    /// Effective language code; defaults to English when the system language is unsupported
    static var lang: String = resolve(UserDefaults.standard.string(forKey: "uiLang") ?? "system")

    static var zh: Bool { lang == "zh" }

    /// App display name follows the interface language — never mixed.
    static var appName: String { zh ? "声记" : "VoxKit" }

    static func t(_ english: String, _ chinese: String) -> String {
        switch lang {
        case "en": return english
        case "zh": return chinese
        case "es": return translate(english, lang: "es", table: Translations.es, templates: Translations.esTemplates)
        case "fr": return translate(english, lang: "fr", table: Translations.fr, templates: Translations.frTemplates)
        case "ja": return translate(english, lang: "ja", table: Translations.ja, templates: Translations.jaTemplates)
        default: return english
        }
    }

    // MARK: Template lookup (sentences with interpolated values)

    private static let lock = NSLock()
    private static var compiled: [String: [(pattern: NSRegularExpression, translation: String)]] = [:]
    /// Resolved template lookups per language ("" = known miss), so a label that
    /// re-renders many times a second costs one dictionary hit, not a regex scan.
    private static var resolved: [String: [String: String]] = [:]

    private static func translate(_ english: String, lang: String,
                                  table: [String: String], templates: [String: String]) -> String {
        if let exact = table[english] { return exact }
        lock.lock(); defer { lock.unlock() }
        if let cached = resolved[lang]?[english] { return cached.isEmpty ? english : cached }
        if compiled[lang] == nil {
            // Most specific template first, so "%@ min/chunk" wins over "%@ min"
            compiled[lang] = templates
                .sorted { $0.key.replacingOccurrences(of: "%@", with: "").count > $1.key.replacingOccurrences(of: "%@", with: "").count }
                .compactMap { template, translation in
                    let pattern = "^" + NSRegularExpression.escapedPattern(for: template)
                        .replacingOccurrences(of: "%@", with: "(.+?)") + "$"
                    return (try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]))
                        .map { ($0, translation) }
                }
        }
        var result = ""
        let range = NSRange(english.startIndex..., in: english)
        for (pattern, translation) in compiled[lang] ?? [] {
            guard let match = pattern.firstMatch(in: english, range: range) else { continue }
            let values = (1..<match.numberOfRanges).map { i in
                Range(match.range(at: i), in: english).map { String(english[$0]) } ?? ""
            }
            result = fill(translation, with: values)
            break
        }
        if (resolved[lang]?.count ?? 0) > 2000 { resolved[lang] = [:] }
        resolved[lang, default: [:]][english] = result
        return result.isEmpty ? english : result
    }

    /// Puts the captured values into the translated template, in order.
    private static func fill(_ template: String, with values: [String]) -> String {
        var out = template
        for value in values {
            guard let slot = out.range(of: "%@") else { break }
            out.replaceSubrange(slot, with: value)
        }
        return out
    }

    /// pref: "system" or one of `supported`
    static func apply(_ pref: String) {
        lang = resolve(pref)
    }

    private static func resolve(_ pref: String) -> String {
        if supported.contains(pref) { return pref }
        let system = Locale.preferredLanguages.first ?? "en"
        for code in ["zh", "es", "fr", "ja"] where system.hasPrefix(code) { return code }
        return "en"
    }
}

// MARK: - Localized provider names

extension Provider {
    var displayName: String {
        switch id {
        case "apple": return L.t("On-Device (Apple)", "本机识别 (Apple)")
        case "whisper-local": return L.t("Local Whisper (MLX)", "本地 Whisper (MLX)")
        case "custom": return L.t("Custom (OpenAI-compatible)", "自定义（OpenAI 兼容）")
        default: return name
        }
    }
}
