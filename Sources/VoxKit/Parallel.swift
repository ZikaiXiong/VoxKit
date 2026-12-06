import Foundation

/// Bounded parallelism for chunk transcription. Chunks are recognized
/// independently, so running several at once changes nothing but the wait.
enum Parallel {
    /// Chunks in flight at once: four for cloud requests, one for the engines
    /// that run on this Mac (Apple's recognizer and local Whisper share one GPU).
    static func limit(for provider: Provider) -> Int {
        provider.needsKey ? 4 : 1
    }

    /// Runs `work` for 0..<count with at most `limit` in flight and returns the
    /// results in index order, whatever order they finished in. `progress` is
    /// told how many have finished so far.
    static func map<T: Sendable>(count: Int, limit: Int,
                                 progress: (@MainActor @Sendable (Int) -> Void)? = nil,
                                 work: @escaping @Sendable (Int) async -> T) async -> [T] {
        await withTaskGroup(of: (Int, T).self) { group in
            var results = [T?](repeating: nil, count: count)
            var next = 0
            var finished = 0
            while next < min(max(1, limit), count) {
                let index = next
                next += 1
                group.addTask { (index, await work(index)) }
            }
            for await (index, value) in group {
                results[index] = value
                finished += 1
                await progress?(finished)
                if next < count {
                    let following = next
                    next += 1
                    group.addTask { (following, await work(following)) }
                }
            }
            return results.compactMap { $0 }
        }
    }
}
