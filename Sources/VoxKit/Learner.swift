import Foundation

/// Vocabulary learning. Short wrong→right replacement pairs proved too
/// context-dependent to reapply safely, so the lexicon stores *words* instead:
/// when the user corrects a transcript, the terms they typed in are extracted
/// and promoted to hotwords. Models then fix similar-sounding mistakes in
/// context rather than via mechanical substitution.
enum Learner {
    // MARK: Vocabulary extraction from corrections

    /// Words the user introduced while editing — candidates for the lexicon.
    ///
    /// The character-level diff yields *partial-word* runs for Latin text (fixing
    /// "polyhedal"→"polyhedral" inserts just "r"), so each inserted run is
    /// expanded to the full whitespace-delimited token(s) it belongs to before
    /// filtering. CJK runs are taken as-is (no spaces to expand to — the run IS
    /// the changed term). This is what keeps fragments like "hedr"/"oids" out of
    /// the lexicon; they used to poison every transcription prompt.
    static func vocabularyFromCorrection(original: String, corrected: String) -> [String] {
        guard original != corrected else { return [] }
        let o = Array(original), c = Array(corrected)
        guard o.count <= 30_000, c.count <= 30_000 else { return [] }   // diff cost cap

        var inserted = Set<Int>()
        for case let .insert(offset, _, _) in c.difference(from: o) { inserted.insert(offset) }
        guard !inserted.isEmpty else { return [] }

        // Latin word boundary: Han characters are letters too, so without the
        // CJK exclusion a Latin word right after Chinese text would expand into one mixed blob
        func isWordChar(_ ch: Character) -> Bool {
            (ch.isLetter || ch.isNumber) && !ch.unicodeScalars.contains(where: { Self.isCJK($0) })
        }
        var results: [String] = []
        var seen = Set<String>()
        var j = 0
        while j < c.count {
            guard inserted.contains(j) else { j += 1; continue }
            var end = j
            while end < c.count, inserted.contains(end) { end += 1 }
            let run = String(c[j..<end])
            // Punctuation/whitespace-only insertions (the AI proofreader adds
            // commas constantly) must not promote the neighboring ordinary word.
            guard run.contains(where: { $0.isLetter || $0.isNumber }) else { j = end; continue }
            var candidate: String
            if run.unicodeScalars.contains(where: { Self.isCJK($0) }) {
                candidate = run
            } else {
                var lo = j, hi = end
                while lo > 0, isWordChar(c[lo - 1]) { lo -= 1 }
                while hi < c.count, isWordChar(c[hi]) { hi += 1 }
                candidate = String(c[lo..<hi])
            }
            candidate = sanitizeTerm(candidate)
            if isVocabularyWord(candidate), seen.insert(candidate).inserted {
                results.append(candidate)
            }
            j = end
        }
        return results
    }

    private static func isCJK(_ scalar: Unicode.Scalar) -> Bool {
        (0x4E00...0x9FFF).contains(scalar.value) || (0x3040...0x30FF).contains(scalar.value)
    }

    /// Normalizes a lexicon candidate: trims whitespace, strips control
    /// characters, and peels leading/trailing punctuation (a trailing full-width comma,
    /// "al-"→"al") while keeping interior marks ("state-of-the-art", "Ada Lovelace").
    static func sanitizeTerm(_ raw: String) -> String {
        var t = String(raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
        t = t.trimmingCharacters(in: .whitespacesAndNewlines)
        let peel = CharacterSet.punctuationCharacters.union(.symbols)
        while let f = t.unicodeScalars.first, peel.contains(f) { t.removeFirst() }
        while let l = t.unicodeScalars.last, peel.contains(l) { t.removeLast() }
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A lexicon entry must look like a word or term worth prompting with —
    /// not punctuation noise, not a fragment, not a stopword.
    static func isVocabularyWord(_ text: String) -> Bool {
        guard (2...20).contains(text.count) else { return false }
        guard text.components(separatedBy: .whitespaces).count <= 3 else { return false }
        let letters = CharacterSet.letters
        guard text.unicodeScalars.contains(where: { letters.contains($0) }) else { return false }
        // Only word-ish characters (interior -'.&/ and spaces allowed)
        let allowedPunct = Set<Character>(["-", "'", "’", ".", "&", "/", " "])
        guard text.allSatisfy({ $0.isLetter || $0.isNumber || allowedPunct.contains($0) }) else { return false }
        let hasCJK = text.unicodeScalars.contains(where: isCJK)
        if hasCJK {
            // Chinese has no spaces, so the word-count limit above never fires:
            // a whole rewritten clause would pass as one
            // "word". A term is short, single-script, and free of the pronouns and
            // particles that only appear in running speech.
            guard text.count <= 8 else { return false }
            guard !text.contains(where: { $0.isASCII && $0.isLetter }) else { return false }
            guard !text.contains(where: { clauseCharacters.contains($0) }) else { return false }
        } else {
            // Latin: at least 3 chars, or a 2-char all-caps acronym (LP, QP, QS);
            // every part of a multi-word term is a real word, not a letter ("s j")
            let isAcronym = text.allSatisfy { $0.isUppercase || $0.isNumber }
            guard text.count >= 3 || isAcronym else { return false }
            guard text.split(separator: " ").allSatisfy({ $0.count >= 2 }) else { return false }
        }
        guard !stopwords.contains(text.lowercased()) else { return false }
        return true
    }

    /// Characters that mark running speech rather than a term.
    private static let clauseCharacters = Set<Character>("我你他她它们的了吗呢吧啊呀嘛就都也还很这那么把被让")

    /// One-shot cleanup of an existing hotword list through the current
    /// sanitizer/validator (drops junk learned by the old fragment-prone
    /// extractor), deduplicated, order preserved.
    static func cleanedHotwords(_ hotwords: [String]) -> [String] {
        var seen = Set<String>()
        return hotwords
            .map(sanitizeTerm)
            .filter { isVocabularyWord($0) && seen.insert($0).inserted }
    }

    /// True when a transcription result is the model echoing our own prompt back
    /// (happens on near-silent/unclear audio) — must be discarded, not stored.
    static func isPromptEcho(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.hasPrefix("Glossary:") || t.hasPrefix("常用词汇：")
            || t.hasPrefix("以下是普通话的句子") || t.hasPrefix("以下内容可能中英夹杂")
    }

    /// Video-caption boilerplate that speech models "hear" in noise-only audio
    /// (learned from subtitled video). These markers never occur in genuine
    /// speech, so any sentence containing one is removed — and a line left
    /// with nothing but its [mm:ss]/speaker prefix is dropped entirely.
    private static let captionMarkers = ["Amara.org", "明镜与点点", "明鏡與點點",
                                         "Television Series Exclusive", "独播剧场", "獨播劇場"]

    static func strippingCaptionHallucinations(_ text: String) -> String {
        guard captionMarkers.contains(where: { text.localizedCaseInsensitiveContains($0) }) else { return text }
        let terminators = Set<Character>("。！？!?")
        var lines: [String] = []
        for line in text.components(separatedBy: "\n") {
            guard captionMarkers.contains(where: { line.localizedCaseInsensitiveContains($0) }) else {
                lines.append(line)
                continue
            }
            var kept = "", sentence = ""
            func flush() {
                if !captionMarkers.contains(where: { sentence.localizedCaseInsensitiveContains($0) }) { kept += sentence }
                sentence = ""
            }
            for ch in line {
                sentence.append(ch)
                if terminators.contains(ch) { flush() }
            }
            flush()
            // Drop the line if only a timestamp / speaker label survived
            let content = kept
                .replacingOccurrences(of: #"^\s*\[[0-9:]+\]\s*"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #"^(说话人|Speaker) \S+?[：:]\s*"#, with: "", options: .regularExpression)
            if !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                lines.append(kept.trimmingCharacters(in: .whitespaces))
            }
        }
        return lines.joined(separator: "\n")
            .replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Hotword prompt

    /// Vocabulary list injected into transcription prompts. The header language
    /// matters: whisper-style models follow the prompt's script, so a Chinese
    /// header on English audio can flip the whole transcript into Chinese —
    /// callers pass `chinese: true` only when the audio is known to be Chinese.
    ///
    /// The lexicon is kept newest-first (re-learned words move back to the
    /// front), so the head of the list is what's most relevant now. Terms are
    /// taken in order up to a character budget: whisper-family models only
    /// read the LAST ~224 prompt tokens, so an overlong prompt would silently
    /// drop exactly the most important (first) terms.
    static func hotwordPrompt(_ lexicon: LexiconData, chinese: Bool,
                              maxTerms: Int = 40, charBudget: Int = 220) -> String? {
        var seen = Set<String>()
        var unique: [String] = []
        var used = 0
        for word in lexicon.hotwords where word.count >= 2 && seen.insert(word).inserted {
            let cost = word.count + (unique.isEmpty ? 0 : 2)   // separator
            guard unique.count < maxTerms, used + cost <= charBudget else { break }
            unique.append(word)
            used += cost
        }
        guard !unique.isEmpty else { return nil }
        return chinese
            ? "常用词汇：" + unique.joined(separator: "、")
            : "Glossary: " + unique.joined(separator: ", ")
    }

    // MARK: Frequent-token mining

    /// Common words that are never worth prompting with (checked lowercased).
    /// Used both when learning from corrections and when mining frequent tokens;
    /// manual additions on the Lexicon page deliberately bypass this.
    private static let stopwords: Set<String> = [
        "所以", "我们", "你们", "他们", "这个", "那个", "就是", "然后", "一个", "什么",
        "时候", "现在", "可以", "没有", "知道", "觉得", "其实", "这样", "但是", "因为",
        "如果", "还是", "的话", "不是", "这些", "那些", "大家", "一下", "这里", "那里",
        "以及", "里头", "这边", "那边", "东西", "事情", "怎么", "为什么", "比如说",
        "and", "the", "that", "this", "with", "have", "from", "they", "will",
        "what", "about", "there", "which", "would", "could", "should", "your",
        "out", "over", "man", "all", "can", "but", "not", "you", "are", "for",
        "was", "has", "had", "one", "two", "get", "got", "said", "say", "like",
        "just", "very", "then", "than", "them", "when", "who", "how", "why",
        "yes", "yeah", "okay", "into", "also", "some", "more", "our", "his",
        "her", "him", "she", "its", "were", "been", "did", "does", "let",
    ]

    /// Frequent words mined from transcripts — hotword candidates for the Lexicon page
    static func frequentTokens(in texts: [String], excluding existing: Set<String>) -> [(String, Int)] {
        var counts: [String: Int] = [:]
        for text in texts {
            var latin = ""
            var cjk = ""
            func flushLatin() {
                if latin.count >= 3 { counts[latin, default: 0] += 1 }
                latin = ""
            }
            func flushCJK() {
                if (2...6).contains(cjk.count) { counts[cjk, default: 0] += 1 }
                cjk = ""
            }
            for scalar in text.unicodeScalars {
                // CJK ideographs + Japanese kana count as one run category
                if (0x4E00...0x9FFF).contains(scalar.value) || (0x3040...0x30FF).contains(scalar.value) {
                    flushLatin()
                    cjk.unicodeScalars.append(scalar)
                } else if CharacterSet.alphanumerics.contains(scalar), scalar.value < 0x3000 {
                    // Latin incl. accented letters (Spanish/French)
                    flushCJK()
                    latin.unicodeScalars.append(scalar)
                } else {
                    flushLatin(); flushCJK()
                }
            }
            flushLatin(); flushCJK()
        }
        return counts
            .filter { $0.value >= 3 && !existing.contains($0.key) && !stopwords.contains($0.key.lowercased()) }
            .sorted { $0.value > $1.value }
            .prefix(30)
            .map { ($0.key, $0.value) }
    }
}
