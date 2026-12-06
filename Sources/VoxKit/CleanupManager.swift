import Foundation

/// User-tunable thresholds for automatic recording cleanup and AI auto-naming.
/// All values live in UserDefaults so the Settings page binds to them directly.
enum CleanupSettings {
    /// Master switch for auto-deleting short recordings
    static var enabled: Bool {
        UserDefaults.standard.object(forKey: "cleanup.enabled") as? Bool ?? true
    }
    /// Recordings at or above this length are "long": kept indefinitely and AI-named
    static var longThresholdMinutes: Int {
        UserDefaults.standard.object(forKey: "cleanup.longMinutes") as? Int ?? 5
    }
    static var longThresholdSeconds: TimeInterval { TimeInterval(longThresholdMinutes) * 60 }
    /// Short recordings are deleted this many days after they were made
    static var deleteAfterDays: Int {
        UserDefaults.standard.object(forKey: "cleanup.deleteDays") as? Int ?? 7
    }
    /// Whether long recordings get an AI-generated title
    static var autoSummaryEnabled: Bool {
        UserDefaults.standard.object(forKey: "cleanup.autoSummary") as? Bool ?? true
    }
    /// Target title length (characters, for CJK; words ≈ half for Latin scripts)
    static let summaryMaxChars = 10

    /// Whether a session is eligible for auto-deletion. Always kept: pinned
    /// recordings, multi-track meetings, recordings at or above the length
    /// threshold, and anything with a non-auto title — AI-named (long enough to
    /// summarize once, so a later threshold change must not reclassify them away)
    /// or user-edited (a manual rename, and every imported file, signals the user
    /// cares — deleting those would be silent data loss). Only short, un-pinned,
    /// auto-titled recordings expire `deleteAfterDays` after they were made.
    static func isExpired(_ session: Session, now: Date,
                          thresholdSeconds: TimeInterval, deleteAfterDays: Int) -> Bool {
        guard !session.pinned else { return false }
        guard session.meeting == nil else { return false }   // multi-track meetings are never auto-deleted
        guard session.titleState == .auto else { return false }
        guard session.duration < thresholdSeconds else { return false }
        let cutoff = now.addingTimeInterval(-Double(deleteAfterDays) * 86_400)
        return session.date < cutoff
    }
}

/// Asks the configured AI model to summarize a long recording's transcript into a
/// short title, so the history isn't full of near-identical auto-generated names.
enum AutoNamer {
    @MainActor
    static func nameIfNeeded(sessionID: UUID, store: Store) {
        guard CleanupSettings.autoSummaryEnabled, AICorrector.isConfigured else { return }
        guard let session = store.session(sessionID) else { return }
        // Only rename system-generated titles, never a user's or an already-AI'd one
        guard session.titleState == .auto else { return }
        guard session.duration >= CleanupSettings.longThresholdSeconds else { return }
        guard let text = session.current?.displayText,
              text.trimmingCharacters(in: .whitespacesAndNewlines).count >= 8 else { return }

        let maxChars = CleanupSettings.summaryMaxChars
        let language = session.language
        Task {
            guard let title = try? await AICorrector.summarize(text: text, maxChars: maxChars, language: language) else { return }
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            store.setAITitle(trimmed, for: sessionID)
        }
    }
}
