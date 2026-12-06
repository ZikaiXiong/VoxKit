import XCTest
@testable import VoxKit

/// Lexicon rules: no Chinese clauses, word boundaries in code-switched text,
/// prompt order and budget. Mirrors the standalone harness.
final class LexiconTests: XCTestCase {
    func testChineseClausesRejectedTermsKept() {
        for clause in ["然后我们那个算法的时候", "也在清单上", "下标h", "optimization文章", "s j"] {
            XCTAssertFalse(Learner.isVocabularyWord(clause), clause)
        }
        for term in ["锥约束", "次梯度", "单纯形法", "error bound", "Ada Lovelace"] {
            XCTAssertTrue(Learner.isVocabularyWord(term), term)
        }
    }

    func testCodeSwitchedCorrectionLearnsWholeWord() {
        XCTAssertEqual(Learner.vocabularyFromCorrection(original: "这是一个Arrow bound",
                                                        corrected: "这是一个error bound"), ["error"])
    }

    func testPromptKeepsHeadWithinBudget() {
        let prompt = Learner.hotwordPrompt(LexiconData(hotwords: (1...100).map { "term\($0)" }), chinese: false) ?? ""
        XCTAssertTrue(prompt.hasPrefix("Glossary: term1, term2"))
        XCTAssertLessThanOrEqual(prompt.count, 240)
        XCTAssertFalse(prompt.contains("term100"))
    }
}
