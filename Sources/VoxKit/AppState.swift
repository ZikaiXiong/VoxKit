import SwiftUI
import AVFoundation
import AppKit
import os

enum MainPage: String, CaseIterable, Identifiable {
    case record, speak, history, lexicon, settings
    var id: String { rawValue }
    var title: String {
        switch self {
        case .record: return L.t("Dictate", "听写")
        case .speak: return L.t("Speak", "朗读")
        case .history: return L.t("History", "历史")
        case .lexicon: return L.t("Lexicon", "词典")
        case .settings: return L.t("Settings", "设置")
        }
    }
    var icon: String {
        switch self {
        case .record: return "mic.fill"
        case .speak: return "speaker.wave.2.fill"
        case .history: return "clock.fill"
        case .lexicon: return "character.book.closed.fill"
        case .settings: return "gearshape.fill"
        }
    }
}

@MainActor
final class AppState: ObservableObject, @unchecked Sendable {
    static let shared = AppState()

    enum Phase: Equatable {
        case idle
        case recording
        case paused
        case processing
        case done(String, Bool)   // message, success
    }

    // UI state
    @Published var phase: Phase = .idle
    @Published var activeMode: TranscriptionMode = .quick
    /// Dictation and meetings remember their own provider/model — switching the
    /// segmented mode control swaps the whole selection.
    @Published var uiMode: TranscriptionMode = .quick {
        didSet { if uiMode != oldValue { reloadSelection() } }
    }
    @Published var liveText = ""
    @Published var selectedPage: MainPage? = .record
    @Published var selectedSessionID: UUID?
    @Published var errorMessage: String?
    /// Fine-grained status text while processing ("Transcribing…" / "AI correcting…")
    @Published var processingDetail: String?

    /// Quick-dictation result currently shown in the review panel
    struct ReviewTarget {
        let sessionID: UUID
        let transcriptID: UUID
        let originalDisplay: String
    }
    @Published var reviewTarget: ReviewTarget?

    /// UI language preference: "system" / "zh" / "en"
    @Published var uiLangPref: String {
        didSet {
            UserDefaults.standard.set(uiLangPref, forKey: "uiLang")
            L.apply(uiLangPref)
        }
    }

    /// Selected microphone UID ("" = follow system default)
    @Published var micUID: String {
        didSet { UserDefaults.standard.set(micUID, forKey: "micUID") }
    }

    /// Number of files currently being imported/transcoded
    @Published var importingCount = 0

    // Model selection
    @Published private(set) var providerID: String
    @Published private(set) var model: String
    @Published var language: LanguageChoice {
        didSet { UserDefaults.standard.set(language.rawValue, forKey: "language") }
    }

    let store = Store()
    let recorder = AudioRecorder()
    let meetingRecorder = MeetingRecorder()
    let service = TranscriptionService()
    private let live = AppleLiveRecognizer()
    private var usingLive = false
    /// Guards `startRecording` against re-entry during its async startup window
    /// (phase stays `.idle` across the permission / live / capture-start awaits, so
    /// a second hotkey tap or click would otherwise double-start on the shared
    /// recorder — leaking an orphan WAV and a duplicate live-recognition task).
    private var isStarting = false

    // Multi-track meeting recording
    /// Selected sources for the next meeting (device UIDs; "" = system default mic)
    @Published var meetingSelection: Set<String> = [""]
    /// Per-source custom labels (device UID → name)
    @Published var meetingNames: [String: String] = [:]
    private(set) var isMeetingRecording = false
    private var pendingMeetingFolder: String?
    /// True while an offline mix is being generated (drives a progress indicator)
    @Published var meetingMixing = false
    /// Key of the meeting source currently transcribing (a track/mix `sourceID`) or
    /// being AI-corrected (a `transcriptID`). Set synchronously before the async work
    /// so it both drives the per-source spinner and serializes meeting transcribe /
    /// clean-up — they share one session-scoped progress slot and must not collide.
    /// nil = nothing in flight.
    @Published private(set) var transcribingSource: String?
    /// Provider/model captured at recording start (per-mode selection)
    private(set) var activeProvider: Provider = Providers.apple
    private var activeModel = ""

    var isRecording: Bool { phase == .recording || phase == .paused }

    private init() {
        let defaults = UserDefaults.standard
        providerID = Self.storedProvider(for: .quick)
        model = ""
        language = LanguageChoice(rawValue: defaults.string(forKey: "language") ?? "auto") ?? .auto
        uiLangPref = defaults.string(forKey: "uiLang") ?? "system"
        micUID = defaults.string(forKey: "micUID") ?? ""
        L.apply(uiLangPref)
        live.onUpdate = { [weak self] text in
            Task { @MainActor in self?.liveText = text }
        }
        // Engine delivered no audio even after automatic rebuilds — surface it clearly
        recorder.onStartupFailure = { [weak self] in
            Task { @MainActor in
                guard let self, self.isRecording else { return }
                self.recorder.cancel()
                self.live.cancel()
                self.usingLive = false
                self.liveText = ""
                self.phase = .idle
                HUDController.shared.hide()
                self.errorMessage = L.t("The microphone delivered no audio (it may be busy or not ready) even after automatic retries. Press the hotkey again, or pick another mic on the Dictate page.",
                    "麦克风没有送出音频（可能被其他应用占用或设备未就绪），自动重试后仍失败。请再按一次快捷键重试，或在「听写」页换一个麦克风。")
            }
        }
        // Capture died mid-recording (mic unplugged, HAL reset): the file was
        // finalized and kept — salvage it through the normal stop path instead of
        // throwing the recording away.
        recorder.onInterrupted = { [weak self] in
            Task { @MainActor in
                guard let self, self.isRecording, !self.isMeetingRecording else { return }
                self.errorMessage = L.t("The microphone was disconnected — the audio recorded so far was kept and transcribed.",
                                        "麦克风连接中断——已保留已录下的部分并转写。")
                await self.stopAndFinish()
            }
        }
        restoreModel()
    }

    var provider: Provider { Providers.by(providerID) }

    // MARK: Model selection (remembered per mode)

    /// The service chosen for a mode. Until one is chosen: OpenAI if its key is
    /// set, otherwise Apple's recognizer, which needs no setup.
    nonisolated static func storedProvider(for mode: TranscriptionMode) -> String {
        if let stored = UserDefaults.standard.string(forKey: "provider.\(mode.rawValue)"),
           Providers.all.contains(where: { $0.id == stored }) {
            return stored
        }
        return Keychain.has(account: "openai") ? "openai" : "apple"
    }

    func provider(for mode: TranscriptionMode) -> Provider {
        Providers.by(Self.storedProvider(for: mode))
    }

    func resolvedModel(forProvider pid: String, mode: TranscriptionMode? = nil) -> String {
        let models = ProviderConfig.models(Providers.by(pid))
        let effectiveMode = mode ?? uiMode
        if let saved = UserDefaults.standard.string(forKey: "model.\(effectiveMode.rawValue).\(pid)"),
           models.contains(saved) {
            return saved
        }
        // Meetings on OpenAI default to the diarizing model (speaker labels)
        if effectiveMode == .meeting, pid == "openai", models.contains("gpt-4o-transcribe-diarize") {
            return "gpt-4o-transcribe-diarize"
        }
        return models.first ?? ""
    }

    func selectProvider(_ id: String) {
        providerID = id
        UserDefaults.standard.set(id, forKey: "provider.\(uiMode.rawValue)")
        restoreModel()
    }

    func selectModel(_ m: String) {
        model = m
        UserDefaults.standard.set(m, forKey: "model.\(uiMode.rawValue).\(providerID)")
    }

    private func restoreModel() {
        model = resolvedModel(forProvider: providerID)
    }

    private func reloadSelection() {
        providerID = Self.storedProvider(for: uiMode)
        restoreModel()
    }

    var providerBinding: Binding<String> {
        Binding(get: { self.providerID }, set: { self.selectProvider($0) })
    }
    var modelBinding: Binding<String> {
        Binding(get: { self.model }, set: { self.selectModel($0) })
    }

    // MARK: Recording flow

    func toggleQuick() {
        switch phase {
        case .idle, .done:
            Task { await startRecording(.quick) }
        case .recording, .paused:
            if activeMode == .quick {
                Task { await stopAndFinish() }
            } else {
                errorMessage = L.t("A meeting recording is in progress. Stop it from the main window first.",
                                   "正在进行会议录音，请先在主窗口结束。")
            }
        case .processing:
            break
        }
    }

    func startRecording(_ mode: TranscriptionMode) async {
        guard (phase == .idle || isDonePhase), !isStarting else { return }
        isStarting = true
        defer { isStarting = false }
        // A lingering review panel from the previous dictation closes silently
        if reviewTarget != nil { finishReview(editedText: nil) }
        guard await AudioRecorder.ensurePermission() else {
            errorMessage = L.t("Microphone access denied: allow VoxKit under System Settings → Privacy & Security → Microphone.",
                               "未获得麦克风权限：请在「系统设置 → 隐私与安全性 → 麦克风」中允许「声记」。")
            return
        }
        // Multi-track meeting recording takes a separate path
        if mode == .meeting {
            await startMeeting()
            return
        }
        // Snapshot the mode's own provider/model — the picker may change mid-recording
        let provider = provider(for: mode)
        if provider.needsKey && !Keychain.has(account: provider.id) {
            errorMessage = L.t("\(provider.displayName) has no API key yet. Add one in Settings, or switch to On-Device.",
                               "\(provider.displayName) 还没有配置 API Key，请到「设置」中填写，或切换到「本机识别」。")
            selectedPage = .settings
            return
        }
        if provider.id == LocalWhisper.providerID,
           let reason = LocalWhisper.unavailableReason(model: resolvedModel(forProvider: provider.id, mode: mode)) {
            errorMessage = reason
            selectedPage = .settings
            return
        }
        activeProvider = provider
        activeModel = resolvedModel(forProvider: provider.id, mode: mode)
        if provider.id == LocalWhisper.providerID {
            // Load the model while the user is speaking, not after they stop
            let model = activeModel
            Task.detached(priority: .userInitiated) { await LocalWhisper.shared.warmUp(model: model) }
        }

        let url = store.newAudioURL()
        liveText = ""
        usingLive = false

        // On-device recognition + Quick Dictation → live streaming text
        if provider.id == "apple" && mode == .quick {
            if await live.start(language: TranscriptionService.appleLanguage(language)) {
                usingLive = true
                recorder.bufferHandler = { [live] buffer in live.append(buffer) }
            }
        }
        if !usingLive { recorder.bufferHandler = nil }

        do {
            // Resolve the selected microphone; fall back to system default if it vanished
            let requestedUID = micUID
            let deviceUID: String?
            switch AudioDeviceManager.shared.resolutionForRecording(uid: requestedUID) {
            case .systemDefault:
                deviceUID = nil
            case .resolved:
                deviceUID = requestedUID
            case .unavailable:
                deviceUID = nil
                micUID = ""                  // reset the stale picker selection
                AudioLog.devices.log("selected mic uid=\(requestedUID, privacy: .public) unavailable; using system default")
            }
            try await recorder.start(to: url, deviceUID: deviceUID)
        } catch {
            live.cancel()
            errorMessage = L.t("Failed to start recording: ", "录音启动失败：") + error.localizedDescription
            return
        }

        activeMode = mode
        phase = .recording
        if mode == .quick { HUDController.shared.show() }
    }

    private var isDonePhase: Bool {
        if case .done = phase { return true }
        return false
    }

    // MARK: Meeting sources

    static func systemDefaultSource() -> AudioSource {
        AudioSource(displayName: L.t("System Default Mic", "系统默认麦克风"),
                    kind: .microphone, deviceUID: "", channels: 1, sampleRate: 16000)
    }

    /// All selectable sources: system default mic, native system audio (ScreenCaptureKit),
    /// then every CoreAudio input device (including any loopback).
    func availableMeetingSources() -> [AudioSource] {
        var list = [Self.systemDefaultSource()]
        list.append(AudioSource(displayName: L.t("System Audio", "系统声音"),
                                kind: .systemAudioNative, deviceUID: AudioSource.nativeSystemUID,
                                channels: 2, sampleRate: 48000))
        for d in AudioDeviceManager.shared.devices {
            let kind: AudioSource.Kind = AudioSource.looksLikeLoopback(name: d.name) ? .systemLoopback : .microphone
            list.append(AudioSource(displayName: d.name, kind: kind, deviceUID: d.id,
                                    channels: 1, sampleRate: 16000))
        }
        return list
    }

    /// The sources the user has ticked, with any custom labels applied.
    func selectedMeetingSources() -> [AudioSource] {
        availableMeetingSources()
            .filter { meetingSelection.contains($0.deviceUID) }
            .map { source in
                var s = source
                if let name = meetingNames[source.deviceUID], !name.isEmpty { s.displayName = name }
                return s
            }
    }

    private func startMeeting() async {
        var sources = selectedMeetingSources()
        if sources.isEmpty { sources = [Self.systemDefaultSource()] }

        let folderName = store.createMeetingFolder()
        let tracksDir = store.meetingTracksDir(folderName: folderName)
        do {
            try await meetingRecorder.start(sources: sources, tracksDir: tracksDir)
        } catch {
            try? FileManager.default.removeItem(at: store.audioDir.appendingPathComponent(folderName))
            errorMessage = L.t("Failed to start the meeting recording: ", "会议录音启动失败：") + error.localizedDescription
            return
        }
        pendingMeetingFolder = folderName
        isMeetingRecording = true
        activeMode = .meeting
        phase = .recording
    }

    private func stopMeeting() async {
        guard let folderName = pendingMeetingFolder else { isMeetingRecording = false; phase = .idle; return }
        pendingMeetingFolder = nil
        isMeetingRecording = false
        let (tracks, warnings, duration) = await meetingRecorder.stop()

        guard duration > 0.4, !tracks.isEmpty else {
            try? FileManager.default.removeItem(at: store.audioDir.appendingPathComponent(folderName))
            phase = .idle
            errorMessage = warnings.isEmpty
                ? L.t("Too short, cancelled", "录音太短，已取消")
                : warnings.joined(separator: "\n")
            return
        }

        var meeting = MeetingData(folderName: folderName)
        meeting.tracks = tracks
        meeting.sampleRate = 16000
        meeting.warnings = warnings
        var session = Session(title: Session.autoTitle(mode: .meeting), mode: .meeting,
                              duration: duration, audioFileName: "", language: language.rawValue)
        session.meeting = meeting
        store.add(session)
        store.writeManifest(for: session)

        selectedSessionID = session.id
        selectedPage = .history
        phase = .idle
        if !warnings.isEmpty {
            errorMessage = L.t("Meeting saved with warnings:\n", "会议已保存，但有提示：\n") + warnings.joined(separator: "\n")
        }
    }

    /// Generates an offline mix from selected tracks and stores it on the session.
    func createMeetingMix(sessionID: UUID, trackIDs: [UUID], name: String) async {
        guard let session = store.session(sessionID), let meeting = session.meeting else { return }
        let tracks = meeting.tracks.filter { trackIDs.contains($0.id) }
        guard !tracks.isEmpty else { return }
        let urls = tracks.compactMap { store.trackURL(for: session, fileName: $0.fileName) }
        guard urls.count == tracks.count else { return }
        let fileName = "mix_\(UUID().uuidString.prefix(6)).wav"
        guard let dest = store.mixURL(for: session, fileName: fileName) else { return }

        meetingMixing = true
        defer { meetingMixing = false }
        do {
            let duration = try await Task.detached(priority: .userInitiated) {
                try AudioMixer.mix(trackURLs: urls, into: dest)
            }.value
            store.appendMix(Mix(name: name, fileName: fileName, trackIDs: trackIDs, duration: duration), to: sessionID)
        } catch {
            errorMessage = L.t("Mix failed: ", "混音失败：") + error.localizedDescription
        }
    }

    /// Transcribes a specific track or mix of a meeting, tagging the result.
    func transcribeMeetingAudio(session: Session, audioURL: URL, label: String, sourceID: String? = nil) {
        // Serialize against any other transcribe/clean-up for this meeting. The
        // synchronous marker closes the gap before service.progress is set inside
        // the Task (so two fast taps can't both slip through).
        guard transcribingSource == nil, service.progress[session.id] == nil else { return }
        let p = provider(for: .meeting)
        let m = resolvedModel(forProvider: p.id, mode: .meeting)
        if p.needsKey && !Keychain.has(account: p.id) {
            errorMessage = L.t("\(p.displayName) has no API key yet. Add one in Settings.",
                               "\(p.displayName) 还没有配置 API Key，请到「设置」中填写。")
            return
        }
        let lang = LanguageChoice(rawValue: session.language) ?? .auto
        let store = self.store
        transcribingSource = sourceID ?? label
        Task {
            defer { transcribingSource = nil }
            await self.service.transcribe(session: session, provider: p, model: m, language: lang,
                                          store: store, audioURL: audioURL, sourceLabel: label, sourceID: sourceID)
        }
    }

    func pauseOrResume() {
        if isMeetingRecording {
            if phase == .recording { meetingRecorder.pause(); phase = .paused }
            else if phase == .paused { meetingRecorder.resume(); phase = .recording }
            return
        }
        if phase == .recording {
            recorder.pause()
            phase = .paused
        } else if phase == .paused {
            recorder.resume()
            phase = .recording
        }
    }

    func cancelRecording() {
        guard isRecording else { return }
        if isMeetingRecording {
            isMeetingRecording = false
            meetingRecorder.cancel()
            if let folderName = pendingMeetingFolder {
                try? FileManager.default.removeItem(at: store.audioDir.appendingPathComponent(folderName))
                pendingMeetingFolder = nil
            }
            phase = .idle
            return
        }
        recorder.cancel()
        live.cancel()
        usingLive = false
        liveText = ""
        phase = .idle
        HUDController.shared.hide()
    }

    func stopAndFinish() async {
        guard isRecording else { return }
        if isMeetingRecording {
            phase = .processing
            await stopMeeting()
            return
        }
        phase = .processing
        let duration = recorder.elapsed

        let micWasLive = recorder.isReceivingAudio
        guard let url = await recorder.stop(), duration > 0.4 else {
            live.cancel()
            usingLive = false
            if let url = recorder.fileURL { try? FileManager.default.removeItem(at: url) }
            finishQuickHUD(micWasLive
                           ? L.t("Too short, cancelled", "录音太短，已取消")
                           : L.t("Mic wasn't ready yet — try again", "麦克风尚未就绪，请再试一次"),
                           success: false)
            return
        }

        let session = Session(
            title: Session.autoTitle(mode: .quick),
            mode: .quick, duration: duration,
            audioFileName: url.lastPathComponent,
            language: language.rawValue)
        store.add(session)

        // Apple's live recognizer already has the text; everything else (and a
        // live run that heard nothing) goes through the file pipeline.
        let liveText = usingLive ? await live.finish().trimmingCharacters(in: .whitespacesAndNewlines) : ""
        usingLive = false
        if !liveText.isEmpty {
            var version = TranscriptVersion(
                providerID: "apple", model: "on-device",
                language: language.rawValue, originalText: liveText)
            if AICorrector.autoEnabled && AICorrector.isConfigured {
                processingDetail = L.t("AI correcting…", "AI 修正中…")
                if let outcome = try? await AICorrector.correct(
                    text: liveText, language: version.language, lexicon: store.lexicon),
                   outcome.hasChange {
                    version.correctedText = outcome.text
                }
                processingDetail = nil
            }
            store.appendTranscript(version, to: session.id)
            AutoNamer.nameIfNeeded(sessionID: session.id, store: store)
            deliverQuickResult(version.displayText, sessionID: session.id, transcriptID: version.id)
        } else if let version = await service.transcribe(session: session, provider: activeProvider, model: activeModel,
                                                         language: language, store: store) {
            deliverQuickResult(version.displayText, sessionID: session.id, transcriptID: version.id)
        } else {
            finishQuickHUD(L.t("Failed — audio saved to History", "转写失败，录音已保存到历史"), success: false)
        }
    }

    func retranscribe(session: Session, providerID: String, model: String) {
        let p = Providers.by(providerID)
        if p.needsKey && !Keychain.has(account: p.id) {
            errorMessage = L.t("\(p.displayName) has no API key yet. Add one in Settings.",
                               "\(p.displayName) 还没有配置 API Key，请到「设置」中填写。")
            return
        }
        let lang = LanguageChoice(rawValue: session.language) ?? .auto
        Task { await self.service.transcribe(session: session, provider: p, model: model, language: lang, store: self.store) }
    }

    /// Imports audio files (drag & drop or open panel) — transcodes then transcribes on demand.
    func importAudioFiles(_ urls: [URL]) {
        let supported = Set(AudioChunker.importableExtensions)
        let formatList = AudioChunker.importableExtensions.joined(separator: " / ")
        Task {
            for url in urls {
                guard supported.contains(url.pathExtension.lowercased()) else {
                    errorMessage = L.t("Unsupported format: \(url.lastPathComponent) (\(formatList))",
                                       "不支持的格式：\(url.lastPathComponent)（支持 \(formatList)）")
                    continue
                }
                importingCount += 1
                defer { importingCount -= 1 }
                do {
                    let session = try await store.importAudio(from: url)
                    selectedPage = .history
                    selectedSessionID = session.id
                } catch {
                    errorMessage = L.t("Import failed: ", "导入失败：") + error.localizedDescription
                }
            }
        }
    }

    /// Manually triggers AI correction (button on the detail page)
    func aiCorrect(sessionID: UUID, transcriptID: UUID) {
        guard AICorrector.isConfigured else {
            errorMessage = L.t("AI Cleanup isn't set up yet — choose a model in Settings.", "AI 清理还没有配置，请到「设置」选择模型。")
            selectedPage = .settings
            return
        }
        guard transcribingSource == nil, service.progress[sessionID] == nil else {
            errorMessage = L.t("Another transcription or correction is still running — please wait.",
                               "还有转写或修正正在进行，请稍候。")
            return
        }
        guard let session = store.session(sessionID),
              let version = session.transcripts.first(where: { $0.id == transcriptID }) else { return }
        transcribingSource = transcriptID.uuidString   // synchronous marker; serializes vs. transcribe
        Task {
            defer { transcribingSource = nil }
            service.progress[sessionID] = .init(done: 1, total: 1, label: L.t("AI correcting…", "AI 修正中…"))
            defer { service.progress[sessionID] = nil }
            do {
                let outcome = try await AICorrector.correct(
                    text: version.displayText, language: version.language, lexicon: store.lexicon)
                if outcome.hasChange {
                    store.updateTranscript(sessionID: sessionID, transcriptID: transcriptID) {
                        $0.correctedText = outcome.text
                    }
                } else if outcome.skippedChunks > 0 {
                    errorMessage = L.t("The AI output drifted too far from the original or was blocked by guardrails; the original text was kept. Retry, or switch the correction model in Settings.",
                                       "AI 修正结果与原文偏离过大或被安全护栏拦截，已保留原文。可重试或在设置中换一个修正模型。")
                } else {
                    errorMessage = L.t("AI found nothing to fix.", "AI 检查完毕，没有发现需要修正的地方。")
                }
            } catch {
                errorMessage = L.t("AI correction failed: ", "AI 修正失败：") + error.localizedDescription
            }
        }
    }

    // MARK: Quick Dictation wrap-up

    private func deliverQuickResult(_ text: String, sessionID: UUID? = nil, transcriptID: UUID? = nil) {
        let final = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !final.isEmpty else {
            // Distinguish "no speech" from "no signal at all" — the latter usually means the wrong mic
            let message = recorder.peakLevel < 0.12
                ? L.t("No sound received — check the Microphone selection", "没有收到声音，请检查「麦克风」选择")
                : L.t("Nothing recognized", "未识别到内容")
            finishQuickHUD(message, success: false)
            return
        }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(final, forType: .string)
        if UserDefaults.standard.bool(forKey: "autoPaste") {
            Paster.pasteToFrontApp()
        }

        // Optional review panel: the text is already copied; the panel offers a
        // chance to fix it (re-copied + lexicon learns) without leaving the flow.
        let reviewEnabled = (UserDefaults.standard.object(forKey: "quickReview") as? Bool) ?? true
        if reviewEnabled, let sessionID, let transcriptID {
            phase = .idle
            HUDController.shared.hide()
            reviewTarget = ReviewTarget(sessionID: sessionID, transcriptID: transcriptID, originalDisplay: final)
            ReviewPanelController.shared.show()
        } else {
            finishQuickHUD(L.t("Copied (\(final.count) chars)", "已复制（\(final.count) 字）"), success: true)
        }
    }

    /// Closes the review panel; a non-nil `editedText` means the user changed the
    /// text — re-copy it, store it as the corrected version, and learn the fixes.
    func finishReview(editedText: String?) {
        defer {
            reviewTarget = nil
            ReviewPanelController.shared.hide()
        }
        guard let target = reviewTarget,
              let edited = editedText?.trimmingCharacters(in: .whitespacesAndNewlines),
              !edited.isEmpty, edited != target.originalDisplay else { return }

        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(edited, forType: .string)

        store.updateTranscript(sessionID: target.sessionID, transcriptID: target.transcriptID) {
            $0.correctedText = edited
        }
        if let session = store.session(target.sessionID),
           let version = session.transcripts.first(where: { $0.id == target.transcriptID }) {
            store.learn(original: version.originalText, corrected: edited)
        }
    }

    private func finishQuickHUD(_ message: String, success: Bool) {
        liveText = ""
        phase = .done(message, success)
        Task {
            try? await Task.sleep(nanoseconds: 1_700_000_000)
            if case .done = self.phase {
                self.phase = .idle
                HUDController.shared.hide()
            }
        }
    }
}
