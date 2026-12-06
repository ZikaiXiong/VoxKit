import XCTest
@testable import VoxKit

/// Lexicon hygiene: the correction learner must extract whole terms (not diff
/// fragments), reject stopwords/punctuation noise, wash existing junk, and
/// recognize prompt echoes. Mirrors the standalone harness.
final class LearnerTests: XCTestCase {

    func testSanitizeTerm() {
        XCTAssertEqual(Learner.sanitizeTerm("证据，"), "证据")
        XCTAssertEqual(Learner.sanitizeTerm(" Ada Lovelace"), "Ada Lovelace")
        XCTAssertEqual(Learner.sanitizeTerm("al-"), "al")
        XCTAssertEqual(Learner.sanitizeTerm("\u{8}deep"), "deep")
    }

    func testVocabularyValidator() {
        for junk in ["to", "or", "le", "tz", "al", "st", "out", "over", "man", "以及", "找"] {
            XCTAssertFalse(Learner.isVocabularyWord(junk), junk)
        }
        for good in ["PDHG", "QS", "LP", "conic program", "Ada Lovelace", "polyhedral", "次梯度", "阈值"] {
            XCTAssertTrue(Learner.isVocabularyWord(good), good)
        }
    }

    func testCleanedHotwordsWashesRealJunk() {
        let dirty = ["PDHG", "conic program", " to", "\u{8}deep", "al-", " Ada Lovelace", "or",
                     "le", "man", "证据，", "找。", "tz", "里头", "over", "st", "ma", "nu", "证据"]
        let washed = Learner.cleanedHotwords(dirty)
        for kept in ["PDHG", "conic program", "Ada Lovelace", "deep", "证据"] {
            XCTAssertTrue(washed.contains(kept), kept)
        }
        for gone in ["to", "or", "le", "man", "tz", "里头", "over", "st", "ma", "nu", "al", "找"] {
            XCTAssertFalse(washed.contains(gone), gone)
        }
        XCTAssertEqual(washed.filter { $0 == "证据" }.count, 1)
    }

    func testCorrectionLearnsWholeTokens() {
        XCTAssertEqual(Learner.vocabularyFromCorrection(original: "the polyhedal cone",
                                                        corrected: "the polyhedral cone"),
                       ["polyhedral"])
        XCTAssertEqual(Learner.vocabularyFromCorrection(original: "我们用赛百味方法",
                                                        corrected: "我们用次梯度方法"),
                       ["次梯度"])
        XCTAssertEqual(Learner.vocabularyFromCorrection(original: "hello world",
                                                        corrected: "hello, world"),
                       [])
    }

    func testPromptEchoDetection() {
        XCTAssertTrue(Learner.isPromptEcho("Glossary: PDHG, conic program, 默认, to"))
        XCTAssertTrue(Learner.isPromptEcho("常用词汇：PDHG、模型"))
        XCTAssertTrue(Learner.isPromptEcho("  以下是普通话的句子，请使用简体中文转写。"))
        XCTAssertFalse(Learner.isPromptEcho("今天我们讨论 conic program 的对偶。"))
    }

    func testSimplifiedConversion() {
        XCTAssertEqual(LanguageDetect.simplified("這個東西我們還要拆到最後"), "这个东西我们还要拆到最后")
        XCTAssertEqual(LanguageDetect.simplified("Mixed 距離 and English"), "Mixed 距离 and English")
        XCTAssertTrue(LanguageDetect.shouldConvertToSimplified("Hello 我們去开会"))
        XCTAssertFalse(LanguageDetect.shouldConvertToSimplified("こんにちは漢字テスト"))
        XCTAssertFalse(LanguageDetect.shouldConvertToSimplified("Pure English text."))
    }
}
