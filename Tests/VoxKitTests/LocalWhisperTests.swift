import XCTest
@testable import VoxKit

/// Local Whisper (MLX) wiring. The real end-to-end run (speech synthesized with
/// `say`, transcribed by the helper process) lives in the standalone harness,
/// where it is skipped automatically when mlx-whisper isn't installed.
final class LocalWhisperTests: XCTestCase {
    func testProviderRegistration() {
        XCTAssertTrue(Providers.all.contains { $0.id == LocalWhisper.providerID })
        XCTAssertFalse(Providers.cloud.contains { $0.id == LocalWhisper.providerID }, "no API key row for a local service")
        XCTAssertFalse(Providers.whisperLocal.needsKey)
        XCTAssertFalse(Providers.whisperLocal.compressesUploads, "nothing is uploaded")
    }

    func testSequentialAndRepoMapping() {
        XCTAssertEqual(Parallel.limit(for: Providers.whisperLocal), 1)
        XCTAssertEqual(LocalWhisper.repo(for: "whisper-large-v3-turbo"), "mlx-community/whisper-large-v3-turbo")
        XCTAssertEqual(LocalWhisper.repo(for: "someone/custom-whisper"), "someone/custom-whisper")
    }
}
