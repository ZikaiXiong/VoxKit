import Foundation

/// Chinese transcripts always come out Simplified. Models choose the script on
/// their own (the OpenAI diarize model can't even be prompted), so the finished
/// text gets one deterministic pass instead of per-model steering.
enum LanguageDetect {
    /// Whether the finished transcript should get a Traditional→Simplified pass:
    /// it contains Han characters anywhere (mixed-language meetings often start
    /// in English, so head-sampling is not enough) and no kana (Japanese kanji
    /// must never be "simplified").
    static func shouldConvertToSimplified(_ text: String) -> Bool {
        var hasHan = false
        for scalar in text.unicodeScalars {
            if (0x3040...0x30FF).contains(scalar.value) { return false }   // kana → Japanese
            if (0x4E00...0x9FFF).contains(scalar.value) { hasHan = true }
        }
        return hasHan
    }

    /// Traditional→Simplified via the system ICU transliterator (offline,
    /// character-level, id "Hant-Hans"). Simplified input passes through
    /// unchanged; returns the input as-is if the transform is unavailable.
    /// This is the safety net for models that can't be prompt-steered (the
    /// OpenAI diarize model) and for Chinese appearing mid-recording after an
    /// English start.
    static func simplified(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        return (text as NSString).applyingTransform(StringTransform(rawValue: "Hant-Hans"), reverse: false) ?? text
    }
}
