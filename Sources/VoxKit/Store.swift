import Foundation
import SwiftUI
import AVFoundation

/// Data hub: session history + lexicon, persisted as JSON under ~/Library/Application Support/VoxKit
@MainActor
final class Store: ObservableObject {
    @Published private(set) var sessions: [Session] = []
    @Published private(set) var speechItems: [SpeechItem] = []
    @Published var lexicon = LexiconData()

    let rootDir: URL
    let audioDir: URL
    let speechDir: URL
    private var saveTask: Task<Void, Never>?

    init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        rootDir = base.appendingPathComponent("VoxKit", isDirectory: true)
        audioDir = rootDir.appendingPathComponent("Audio", isDirectory: true)
        speechDir = rootDir.appendingPathComponent("Speech", isDirectory: true)
        try? FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: speechDir, withIntermediateDirectories: true)
        load()
    }

    private var sessionsFile: URL { rootDir.appendingPathComponent("sessions.json") }
    private var lexiconFile: URL { rootDir.appendingPathComponent("lexicon.json") }
    private var speechFile: URL { rootDir.appendingPathComponent("speech.json") }

    private func load() {
        if let data = try? Data(contentsOf: sessionsFile), !data.isEmpty {
            sessions = Self.decodeSessionsTolerantly(data, backupFile: sessionsFile)
        }
        if let data = try? Data(contentsOf: lexiconFile),
           let decoded = try? JSONDecoder().decode(LexiconData.self, from: data) {
            lexicon = decoded
        }
        cleanUpLexiconOnce()
        if let data = try? Data(contentsOf: speechFile),
           let decoded = try? JSONDecoder().decode([SpeechItem].self, from: data) {
            speechItems = decoded
        }
    }

    /// Decodes the sessions array without letting one bad element wipe the rest.
    /// Array decoding is all-or-nothing, so on any failure we back up the original
    /// file and salvage every element that still decodes individually.
    nonisolated static func decodeSessionsTolerantly(_ data: Data, backupFile: URL?) -> [Session] {
        if let all = try? JSONDecoder().decode([Session].self, from: data) { return all }
        // Fast path failed — preserve the original before anything can overwrite it.
        if let backupFile {
            try? data.write(to: backupFile.appendingPathExtension("bak"), options: .atomic)
        }
        guard let array = try? JSONSerialization.jsonObject(with: data) as? [Any] else { return [] }
        let decoder = JSONDecoder()
        var salvaged: [Session] = []
        for element in array {
            if let elementData = try? JSONSerialization.data(withJSONObject: element),
               let session = try? decoder.decode(Session.self, from: elementData) {
                salvaged.append(session)
            }
        }
        return salvaged
    }

    /// One-time lexicon wash. Earlier learners promoted diff fragments, stopwords
    /// and whole Chinese clauses to hotwords, and that junk went into every
    /// transcription prompt. Re-filters the list and flips it to newest-first,
    /// the order the prompt builder relies on.
    private func cleanUpLexiconOnce() {
        let flag = "lexicon.cleanup.v2"
        guard !UserDefaults.standard.bool(forKey: flag) else { return }
        let cleaned = Array(Learner.cleanedHotwords(lexicon.hotwords).reversed())
        if cleaned != lexicon.hotwords {
            lexicon.hotwords = cleaned
            scheduleSave()
        }
        UserDefaults.standard.set(true, forKey: flag)
    }

    func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled else { return }
            self?.saveNow()
        }
    }

    func saveNow() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(sessions) { try? data.write(to: sessionsFile, options: .atomic) }
        if let data = try? encoder.encode(lexicon) { try? data.write(to: lexiconFile, options: .atomic) }
        if let data = try? encoder.encode(speechItems) { try? data.write(to: speechFile, options: .atomic) }
    }

    // MARK: Generated speech

    func speechURL(for item: SpeechItem) -> URL {
        speechDir.appendingPathComponent(item.fileName)
    }

    func addSpeech(_ item: SpeechItem) {
        speechItems.insert(item, at: 0)
        scheduleSave()
    }

    func deleteSpeech(_ item: SpeechItem) {
        try? FileManager.default.removeItem(at: speechURL(for: item))
        speechItems.removeAll { $0.id == item.id }
        scheduleSave()
    }

    // MARK: Audio files

    func newAudioURL(ext: String = "wav") -> URL {
        audioDir.appendingPathComponent("\(UUID().uuidString).\(ext)")
    }

    func audioURL(for session: Session) -> URL {
        audioDir.appendingPathComponent(session.audioFileName)
    }

    // MARK: Session operations

    func session(_ id: UUID?) -> Session? {
        guard let id else { return nil }
        return sessions.first { $0.id == id }
    }

    func add(_ session: Session) {
        sessions.insert(session, at: 0)
        scheduleSave()
    }

    func delete(_ session: Session) {
        trashAudio(for: session)
        sessions.removeAll { $0.id == session.id }
        scheduleSave()
    }

    /// Moves a recording's audio to the system Trash (recoverable), falling back
    /// to a hard delete only if trashing isn't possible. For meetings this is the
    /// whole meeting folder; for classic recordings the single audio file.
    private func trashAudio(for session: Session) {
        let target = meetingFolder(for: session) ?? audioURL(for: session)
        guard FileManager.default.fileExists(atPath: target.path) else { return }
        if (try? FileManager.default.trashItem(at: target, resultingItemURL: nil)) == nil {
            try? FileManager.default.removeItem(at: target)
        }
    }

    // MARK: Meeting folders (multi-track recordings)

    func meetingFolder(for session: Session) -> URL? {
        guard let name = session.meeting?.folderName else { return nil }
        return audioDir.appendingPathComponent(name, isDirectory: true)
    }
    func tracksDir(for session: Session) -> URL? {
        meetingFolder(for: session)?.appendingPathComponent("tracks", isDirectory: true)
    }
    func mixesDir(for session: Session) -> URL? {
        meetingFolder(for: session)?.appendingPathComponent("mixes", isDirectory: true)
    }
    func trackURL(for session: Session, fileName: String) -> URL? {
        tracksDir(for: session)?.appendingPathComponent(fileName)
    }
    func mixURL(for session: Session, fileName: String) -> URL? {
        mixesDir(for: session)?.appendingPathComponent(fileName)
    }

    /// On-disk location to reveal in Finder: the meeting folder (a directory) for
    /// multi-track recordings, otherwise the single audio file. nil if nothing
    /// exists on disk (e.g. the audio was trashed).
    func revealURL(for session: Session) -> URL? {
        if let folder = meetingFolder(for: session), FileManager.default.fileExists(atPath: folder.path) {
            return folder
        }
        let file = audioURL(for: session)
        return FileManager.default.fileExists(atPath: file.path) ? file : nil
    }

    /// Tracks directory for a folder name (used during recording, before a Session exists).
    func meetingTracksDir(folderName: String) -> URL {
        audioDir.appendingPathComponent(folderName, isDirectory: true).appendingPathComponent("tracks", isDirectory: true)
    }

    /// Creates `Audio/<date>_<id>/{tracks,mixes}/` and returns the folder name.
    func createMeetingFolder() -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        let name = "\(f.string(from: Date()))_\(UUID().uuidString.prefix(8))"
        let folder = audioDir.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: folder.appendingPathComponent("tracks"), withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: folder.appendingPathComponent("mixes"), withIntermediateDirectories: true)
        return name
    }

    /// Writes manifest.json into the meeting folder — a human-readable export
    /// artifact; the app never reads it back (sessions.json is the source of truth).
    func writeManifest(for session: Session) {
        guard let meeting = session.meeting, let folder = meetingFolder(for: session) else { return }
        let manifest = MeetingManifest(session: session, meeting: meeting)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        if let data = try? enc.encode(manifest) {
            try? data.write(to: folder.appendingPathComponent("manifest.json"), options: .atomic)
        }
    }

    func appendMix(_ mix: Mix, to sessionID: UUID) {
        guard let i = sessions.firstIndex(where: { $0.id == sessionID }), var m = sessions[i].meeting else { return }
        m.mixes.append(mix)
        if m.defaultMixID == nil { m.defaultMixID = mix.id }
        sessions[i].meeting = m
        scheduleSave()
        writeManifest(for: sessions[i])
    }

    func setDefaultMix(_ mixID: UUID, for sessionID: UUID) {
        guard let i = sessions.firstIndex(where: { $0.id == sessionID }), var m = sessions[i].meeting else { return }
        m.defaultMixID = mixID
        sessions[i].meeting = m
        scheduleSave()
        writeManifest(for: sessions[i])
    }

    func deleteMix(_ mixID: UUID, for sessionID: UUID) {
        guard let i = sessions.firstIndex(where: { $0.id == sessionID }), var m = sessions[i].meeting,
              let mix = m.mixes.first(where: { $0.id == mixID }) else { return }
        if let url = mixURL(for: sessions[i], fileName: mix.fileName) {
            try? FileManager.default.removeItem(at: url)
        }
        m.mixes.removeAll { $0.id == mixID }
        if m.defaultMixID == mixID { m.defaultMixID = m.mixes.first?.id }
        sessions[i].meeting = m
        scheduleSave()
        writeManifest(for: sessions[i])
    }

    func appendTranscript(_ version: TranscriptVersion, to sessionID: UUID) {
        guard let i = sessions.firstIndex(where: { $0.id == sessionID }) else { return }
        sessions[i].transcripts.append(version)
        // Meeting transcripts are per-source (each shown under its own track/mix), so
        // they must not hijack the session's single "current" pointer — that drives
        // the classic single-file UI (History tag, auto-naming). Only classic
        // recordings (no sourceID) set it.
        if version.sourceID == nil {
            sessions[i].currentTranscriptID = version.id
        }
        scheduleSave()
    }

    func updateTranscript(sessionID: UUID, transcriptID: UUID, mutate: (inout TranscriptVersion) -> Void) {
        guard let i = sessions.firstIndex(where: { $0.id == sessionID }),
              let j = sessions[i].transcripts.firstIndex(where: { $0.id == transcriptID }) else { return }
        mutate(&sessions[i].transcripts[j])
        scheduleSave()
    }

    func setCurrentTranscript(sessionID: UUID, transcriptID: UUID) {
        guard let i = sessions.firstIndex(where: { $0.id == sessionID }) else { return }
        sessions[i].currentTranscriptID = transcriptID
        scheduleSave()
    }

    func titleBinding(for sessionID: UUID) -> Binding<String> {
        Binding(
            get: { [weak self] in self?.session(sessionID)?.title ?? "" },
            set: { [weak self] newValue in
                guard let self, let i = self.sessions.firstIndex(where: { $0.id == sessionID }) else { return }
                self.sessions[i].title = newValue
                self.sessions[i].titleState = .userEdited   // a manual title is never auto-overwritten
                self.scheduleSave()
            })
    }

    /// Sets an AI-generated title, but only if the user hasn't named it in the meantime
    func setAITitle(_ title: String, for sessionID: UUID) {
        guard let i = sessions.firstIndex(where: { $0.id == sessionID }),
              sessions[i].titleState == .auto else { return }
        sessions[i].title = title
        sessions[i].titleState = .aiNamed
        scheduleSave()
    }

    func togglePin(_ sessionID: UUID) {
        guard let i = sessions.firstIndex(where: { $0.id == sessionID }) else { return }
        sessions[i].pinned.toggle()
        scheduleSave()
    }

    /// Deletes expired short recordings. Run once at launch.
    /// Long recordings (≥ threshold) and pinned recordings are always kept.
    func runStartupCleanup() {
        guard CleanupSettings.enabled else { return }
        let now = Date()
        let threshold = CleanupSettings.longThresholdSeconds
        let days = CleanupSettings.deleteAfterDays
        let expired = sessions.filter {
            CleanupSettings.isExpired($0, now: now, thresholdSeconds: threshold, deleteAfterDays: days)
        }
        guard !expired.isEmpty else { return }
        for session in expired {
            trashAudio(for: session)
        }
        let expiredIDs = Set(expired.map(\.id))
        sessions.removeAll { expiredIDs.contains($0.id) }
        scheduleSave()
    }

    func correctedBinding(sessionID: UUID, transcriptID: UUID) -> Binding<String> {
        Binding(
            get: { [weak self] in
                guard let s = self?.session(sessionID),
                      let v = s.transcripts.first(where: { $0.id == transcriptID }) else { return "" }
                return v.correctedText ?? v.originalText
            },
            set: { [weak self] newValue in
                self?.updateTranscript(sessionID: sessionID, transcriptID: transcriptID) { $0.correctedText = newValue }
            })
    }

    /// Imports an external audio file: transcodes it to the library's standard
    /// 16kHz WAV off the main thread, then creates a session for it.
    func importAudio(from url: URL) async throws -> Session {
        let dest = newAudioURL()
        do {
            let duration = try await Task.detached(priority: .userInitiated) {
                try AudioChunker.transcodeToStandardWAV(from: url, to: dest)
            }.value
            var session = Session(
                title: url.deletingPathExtension().lastPathComponent,
                mode: .meeting, duration: duration,
                audioFileName: dest.lastPathComponent)
            session.titleState = .userEdited   // the imported filename is a deliberate name
            add(session)
            return session
        } catch {
            try? FileManager.default.removeItem(at: dest)
            throw error
        }
    }

    // MARK: Lexicon operations

    /// Learns vocabulary from one correction: words the user typed in while
    /// editing become hotwords. Returns the number of new words added.
    @discardableResult
    func learn(original: String, corrected: String) -> Int {
        let words = Learner.vocabularyFromCorrection(original: original, corrected: corrected)
        var added = 0
        for word in words.reversed() {
            // Newest first; a re-learned word moves back to the front — the
            // user just had to fix it again, so it matters right now
            if let i = lexicon.hotwords.firstIndex(of: word) {
                lexicon.hotwords.remove(at: i)
            } else {
                added += 1
            }
            lexicon.hotwords.insert(word, at: 0)
        }
        if !words.isEmpty { scheduleSave() }
        return added
    }

    func addHotword(_ word: String) {
        let w = word.trimmingCharacters(in: .whitespaces)
        guard !w.isEmpty else { return }
        lexicon.hotwords.removeAll { $0 == w }
        lexicon.hotwords.insert(w, at: 0)   // newest first (see Learner.hotwordPrompt)
        scheduleSave()
    }

    func removeHotword(_ word: String) {
        lexicon.hotwords.removeAll { $0 == word }
        scheduleSave()
    }

    /// Frequent-token candidates from all transcripts (corrected or original)
    func frequentTokenCandidates() -> [(String, Int)] {
        let texts = sessions.flatMap { $0.transcripts.map(\.displayText) }
        let existing = Set(lexicon.hotwords)
        return Learner.frequentTokens(in: texts, excluding: existing)
    }
}
