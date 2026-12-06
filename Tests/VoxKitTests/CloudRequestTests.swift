import XCTest
@testable import VoxKit

/// Request shape for the OpenAI-compatible transcription endpoint (server-side
/// chunking is the fix for gpt-4o models dropping words after a pause) and the
/// caption-hallucination guard that protects against its side effect.
/// Mirrors the standalone harness.
final class CloudRequestTests: XCTestCase {

    private func value(_ f: [(name: String, value: String)], _ n: String) -> String? {
        f.first { $0.name == n }?.value
    }

    func testServerChunkingScope() {
        XCTAssertTrue(CloudTranscriber.wantsServerChunking(providerID: "openai", model: "gpt-4o-transcribe"))
        XCTAssertTrue(CloudTranscriber.wantsServerChunking(providerID: "openai", model: "gpt-4o-mini-transcribe"))
        XCTAssertTrue(CloudTranscriber.wantsServerChunking(providerID: "openai", model: "gpt-4o-transcribe-diarize"))
        XCTAssertFalse(CloudTranscriber.wantsServerChunking(providerID: "openai", model: "whisper-1"))
        XCTAssertFalse(CloudTranscriber.wantsServerChunking(providerID: "groq", model: "whisper-large-v3"))
        XCTAssertFalse(CloudTranscriber.wantsServerChunking(providerID: "custom", model: "gpt-4o-transcribe"))
    }

    func testFormFields() {
        let f4o = CloudTranscriber.formFields(model: "gpt-4o-transcribe", language: nil,
                                              prompt: "Glossary: PDHG", chunking: true)
        XCTAssertEqual(value(f4o, "chunking_strategy"), "auto")
        XCTAssertEqual(value(f4o, "prompt"), "Glossary: PDHG")
        XCTAssertEqual(value(f4o, "response_format"), "json")
        XCTAssertNil(value(f4o, "language"))

        let fDia = CloudTranscriber.formFields(model: "gpt-4o-transcribe-diarize", language: "zh",
                                               prompt: "x", chunking: true)
        XCTAssertEqual(value(fDia, "response_format"), "diarized_json")
        XCTAssertNil(value(fDia, "prompt"))
        XCTAssertEqual(value(fDia, "language"), "zh")

        let fW = CloudTranscriber.formFields(model: "whisper-1", language: nil, prompt: nil, chunking: false)
        XCTAssertNil(value(fW, "chunking_strategy"))
    }

    func testCaptionHallucinationsStripped() {
        XCTAssertEqual(Learner.strippingCaptionHallucinations("我觉得优先级一可以进行调整。字幕由Amara.org社区提供"),
                       "我觉得优先级一可以进行调整。")
        XCTAssertEqual(Learner.strippingCaptionHallucinations("[00:00] 请不吝点赞 订阅 转发 打赏支持明镜与点点栏目\n\n[00:05] 正文内容。"),
                       "[00:05] 正文内容。")
        XCTAssertEqual(Learner.strippingCaptionHallucinations("[01:02] 说话人 A：字幕由Amara.org社区提供\n\n[01:05] 说话人 B：好的。"),
                       "[01:05] 说话人 B：好的。")
        let clean = "Thank you for watching, everyone. 谢谢大家。"
        XCTAssertEqual(Learner.strippingCaptionHallucinations(clean), clean)
    }
}
