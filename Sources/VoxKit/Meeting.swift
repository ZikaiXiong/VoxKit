import Foundation

/// A selectable audio input for multi-track meeting recording.
/// Built from `AudioDeviceManager`; a loopback device (BlackHole / Loopback / …)
/// shows up here like any other input and is flagged by name heuristic.
struct AudioSource: Codable, Hashable, Identifiable {
    enum Kind: String, Codable { case microphone, systemLoopback, systemAudioNative, unknown }

    /// Sentinel device UID for the native ScreenCaptureKit system-audio source
    static let nativeSystemUID = "__voxkit_native_system_audio__"

    var id: String { deviceUID }
    var displayName: String          // user-renamable label, e.g. "My Mic" / "Zoom Audio"
    var kind: Kind
    var deviceUID: String            // CoreAudio device UID (stable across launches)
    var channels: Int
    var sampleRate: Double
    var enabled: Bool = true

    /// Heuristic: does this device look like a system-audio loopback?
    static func looksLikeLoopback(name: String) -> Bool {
        let n = name.lowercased()
        return ["blackhole", "loopback", "soundflower", "vb-cable", "vb-audio",
                "aggregate", "multi-output", "existential"].contains { n.contains($0) }
    }
}

/// One recorded source within a meeting — a single raw track file under `tracks/`.
struct Track: Codable, Hashable, Identifiable {
    var id = UUID()
    var sourceName: String           // display name at record time
    var kind: AudioSource.Kind
    var deviceUID: String
    var fileName: String             // relative to the meeting's tracks/ folder
    var sampleRate: Double
    var channels: Int
    var duration: TimeInterval
    /// Seconds after the meeting's t0 that this track's first sample landed (for alignment)
    var startOffset: TimeInterval = 0
    var includeByDefault: Bool = true
    var warning: String?             // e.g. "device disconnected mid-recording"
    /// Capture backend: "avfoundation" or "screen_capture_kit" (Optional → migration-safe)
    var backend: String?
}

/// A mix generated offline from selected tracks — a file under `mixes/`.
struct Mix: Codable, Hashable, Identifiable {
    var id = UUID()
    var name: String
    var fileName: String             // relative to the meeting's mixes/ folder
    var trackIDs: [UUID]
    var duration: TimeInterval
    var createdAt = Date()
}

/// The multi-track payload attached to a meeting `Session`. Absent on classic
/// single-file recordings, so existing data and quick dictation are unaffected.
struct MeetingData: Codable, Hashable {
    var folderName: String           // subfolder under Audio/ holding tracks/ mixes/ manifest.json
    var tracks: [Track] = []
    var mixes: [Mix] = []
    var defaultMixID: UUID?          // which mix/track feeds transcription by default
    var sampleRate: Double = 16000
    var warnings: [String] = []
}

// MARK: - manifest.json (human-readable export artifact)

/// A flat, inspectable projection of a meeting written to `manifest.json` inside
/// the meeting folder. The app's source of truth stays `sessions.json`; the
/// manifest is written out for transparency/export and never read back, so the
/// two can't drift into an inconsistent state.
struct MeetingManifest: Codable {
    struct TrackEntry: Codable {
        var id: String
        var source: String
        var kind: String
        var backend: String
        var deviceUID: String
        var path: String
        var sampleRate: Double
        var channels: Int
        var duration: TimeInterval
        var startOffset: TimeInterval
        var warning: String?
    }
    struct MixEntry: Codable {
        var id: String
        var name: String
        var path: String
        var trackIDs: [String]
        var duration: TimeInterval
    }
    var sessionID: String
    var title: String
    var createdAt: Date
    var duration: TimeInterval
    var sampleRate: Double
    var tracks: [TrackEntry]
    var mixes: [MixEntry]
    var defaultMix: String?
    var transcriptionStatus: String   // "none" | "1 transcript" | "N transcripts"
    var warnings: [String]

    init(session: Session, meeting: MeetingData) {
        sessionID = session.id.uuidString
        title = session.title
        createdAt = session.date
        duration = session.duration
        sampleRate = meeting.sampleRate
        tracks = meeting.tracks.map {
            TrackEntry(id: $0.id.uuidString, source: $0.sourceName, kind: $0.kind.rawValue,
                       backend: $0.backend ?? "avfoundation",
                       deviceUID: $0.deviceUID, path: "tracks/\($0.fileName)",
                       sampleRate: $0.sampleRate, channels: $0.channels,
                       duration: $0.duration, startOffset: $0.startOffset, warning: $0.warning)
        }
        mixes = meeting.mixes.map {
            MixEntry(id: $0.id.uuidString, name: $0.name, path: "mixes/\($0.fileName)",
                     trackIDs: $0.trackIDs.map(\.uuidString), duration: $0.duration)
        }
        defaultMix = meeting.defaultMixID?.uuidString
        let n = session.transcripts.count
        transcriptionStatus = n == 0 ? "none" : (n == 1 ? "1 transcript" : "\(n) transcripts")
        warnings = meeting.warnings
    }
}
