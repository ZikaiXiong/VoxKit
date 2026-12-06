import XCTest
@testable import VoxKit

/// Bounded chunk concurrency: results in order, never more than the limit in
/// flight. Mirrors the standalone harness.
final class ParallelTests: XCTestCase {
    func testLimits() {
        XCTAssertEqual(Parallel.limit(for: Providers.openai), 4)
        XCTAssertEqual(Parallel.limit(for: Providers.apple), 1)
        XCTAssertEqual(Parallel.limit(for: Providers.whisperLocal), 1)
    }

    func testMapKeepsOrderAndRunsConcurrently() async {
        let start = Date()
        let out = await Parallel.map(count: 10, limit: 4) { index -> String in
            try? await Task.sleep(nanoseconds: UInt64(200_000_000 - (index % 4) * 40_000_000))
            return "piece\(index)"
        }
        XCTAssertEqual(out, (0..<10).map { "piece\($0)" })
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.0)
    }
}
