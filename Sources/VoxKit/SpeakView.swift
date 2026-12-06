import SwiftUI
import AppKit
import AVFoundation

struct SpeakView: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        SpeakContent(state: state, store: state.store)
    }
}

private struct SpeakContent: View {
    @ObservedObject var state: AppState
    @ObservedObject var store: Store

    @State private var text = ""
    @State private var isGenerating = false
    /// Chunk progress while a long text is generated in parts (done, total)
    @State private var genProgress: (done: Int, total: Int)?
    @State private var generateTask: Task<Void, Never>?
    @State private var toast: String?
    @StateObject private var player = PlayerController()
    @State private var playingItemID: UUID?

    @AppStorage("tts.provider") private var providerID = TTSEngine.systemID
    @AppStorage("tts.speed") private var speed = 1.0
    @AppStorage("tts.autoSpeak") private var autoSpeak = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            inputCard
            optionsCard
            historyList
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 18)
        .overlay(alignment: .bottom) {
            if let toast {
                Text(toast)
                    .font(.callout.weight(.medium))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Capsule().fill(.regularMaterial))
                    .padding(.bottom, 12)
                    .transition(.opacity)
            }
        }
        .onAppear {
            // A service that no longer exists falls back to the system voice
            if !TTSEngine.providerIDs.contains(providerID) { providerID = TTSEngine.systemID }
        }
        .onDisappear { stopPlayback() }
    }

    // MARK: Input

    private var inputCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                TextEditor(text: $text)
                    .font(.system(size: 14))
                    .lineSpacing(4)
                    .scrollContentBackground(.hidden)
                    .frame(minHeight: 110, maxHeight: 180)
                    .overlay(alignment: .topLeading) {
                        if text.isEmpty {
                            Text(L.t("Text to speak", "输入要朗读的文字"))
                                .foregroundStyle(.tertiary)
                                .padding(.top, 8)
                                .padding(.leading, 5)
                                .allowsHitTesting(false)
                        }
                    }
                HStack {
                    charCountFooter
                    Spacer()
                    if !text.isEmpty {
                        Button(L.t("Clear", "清空")) { text = "" }
                            .controlSize(.small)
                    }
                }
            }
        }
    }

    private var charCountFooter: some View {
        Text(L.t("\(text.count) chars", "\(text.count) 字"))
            .font(.caption)
            .foregroundStyle(.tertiary)
    }

    // MARK: Options

    private var optionsCard: some View {
        Card {
            VStack(spacing: 10) {
                HStack(spacing: 16) {
                    Picker(L.t("Service", "服务"), selection: $providerID) {
                        ForEach(TTSEngine.providerIDs, id: \.self) { id in
                            Text(TTSEngine.name(id)).tag(id)
                        }
                    }
                    .fixedSize()

                    voiceControl

                    Spacer()

                    keyStatus
                }
                Divider()
                HStack(spacing: 16) {
                    modelControl

                    HStack(spacing: 6) {
                        Text(L.t("Speed", "语速")).foregroundStyle(.secondary)
                        Slider(value: $speed, in: 0.5...2.0, step: 0.1)
                            .frame(width: 130)
                        Text(String(format: "%.1f×", speed))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }

                    Toggle(L.t("Speak after generating", "生成后自动朗读"), isOn: $autoSpeak)

                    Spacer()

                    generateButton
                }
            }
        }
    }

    @ViewBuilder
    private var voiceControl: some View {
        if providerID == TTSEngine.systemID {
            Picker(L.t("Voice", "音色"), selection: voiceBinding) {
                Text(L.t("Default", "默认")).tag("")
                ForEach(TTSEngine.systemVoices(), id: \.identifier) { v in
                    Text("\(v.name) (\(v.language))").tag(v.identifier)
                }
            }
            .frame(maxWidth: 300)
        } else if providerID == "custom" {
            HStack(spacing: 6) {
                Text(L.t("Voice", "音色")).foregroundStyle(.secondary)
                TextField(L.t("voice name", "音色名"), text: voiceBinding)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 180)
            }
        } else {
            Picker(L.t("Voice", "音色"), selection: voiceBinding) {
                ForEach(TTSEngine.voices(providerID)) { v in
                    Text(v.label).tag(v.id)
                }
            }
            .fixedSize()
        }
    }

    @ViewBuilder
    private var modelControl: some View {
        if providerID == "custom" {
            HStack(spacing: 6) {
                Text(L.t("Model", "模型")).foregroundStyle(.secondary)
                TextField(L.t("model name", "模型名"), text: modelBinding)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 200)
            }
        } else if providerID != TTSEngine.systemID {
            Picker(L.t("Model", "模型"), selection: modelBinding) {
                ForEach(TTSEngine.models(providerID), id: \.self) { Text($0).tag($0) }
            }
            .fixedSize()
        }
    }

    private var voiceBinding: Binding<String> {
        Binding(get: { providerID == TTSEngine.systemID
                        ? (UserDefaults.standard.string(forKey: "tts.voice.\(providerID)") ?? "")
                        : TTSEngine.voice(for: providerID) },
                set: { UserDefaults.standard.set($0, forKey: "tts.voice.\(providerID)") })
    }

    private var modelBinding: Binding<String> {
        Binding(get: { TTSEngine.model(for: providerID) },
                set: { UserDefaults.standard.set($0, forKey: "tts.model.\(providerID)") })
    }

    /// Shown only when something is missing
    @ViewBuilder
    private var keyStatus: some View {
        if TTSEngine.needsKey(providerID), !Keychain.has(account: providerID) {
            Button {
                state.selectedPage = .settings
            } label: {
                TagChip(text: L.t("No API key — click to set up", "缺少 API Key，点此配置"), color: .orange)
            }
            .buttonStyle(.plain)
        }
    }

    private var generateButton: some View {
        HStack(spacing: 8) {
            if isGenerating {
                Button(L.t("Cancel", "取消")) { generateTask?.cancel() }
            }
            Button {
                generate()
            } label: {
                HStack(spacing: 6) {
                    if isGenerating {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "waveform.badge.plus")
                    }
                    Text(generatingLabel)
                        .fontWeight(.medium)
                }
                .frame(minWidth: 110)
            }
            .buttonStyle(.borderedProminent)
            .tint(Color(red: 0.32, green: 0.36, blue: 0.95))
            .disabled(isGenerating || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private var generatingLabel: String {
        guard isGenerating else { return L.t("Generate", "生成语音") }
        guard let p = genProgress, p.total > 1 else { return L.t("Generating…", "生成中…") }
        return p.done < p.total
            ? L.t("Part \(p.done + 1)/\(p.total)…", "第 \(p.done + 1)/\(p.total) 段…")
            : L.t("Merging…", "合并中…")
    }

    private func generate() {
        let input = text
        isGenerating = true
        genProgress = nil
        generateTask = Task {
            defer {
                isGenerating = false
                genProgress = nil
                generateTask = nil
            }
            do {
                let item = try await TTSEngine.generate(text: input, providerID: providerID,
                                                        speed: speed, into: store.speechDir) { done, total in
                    Task { @MainActor in genProgress = (done, total) }
                }
                store.addSpeech(item)
                showToast(L.t("Generated & saved (\(Format.mmss(item.duration)))", "已生成并保存（\(Format.mmss(item.duration))）"))
                if autoSpeak { play(item) }
            } catch is CancellationError {
                showToast(L.t("Cancelled", "已取消"))
            } catch {
                state.errorMessage = L.t("Speech generation failed: ", "语音生成失败：") + error.localizedDescription
            }
        }
    }

    // MARK: History

    private var historyList: some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label(L.t("Generated audio", "生成记录"), systemImage: "music.note.list")
                        .font(.headline)
                    Spacer()
                    if !store.speechItems.isEmpty {
                        Button {
                            NSWorkspace.shared.activateFileViewerSelecting([store.speechDir])
                        } label: {
                            Image(systemName: "folder")
                        }
                        .buttonStyle(.borderless)
                        .help(L.t("Show in Finder", "在访达中显示"))
                    }
                }

                if store.speechItems.isEmpty {
                    Text(L.t("None yet", "暂无"))
                        .captionStyle()
                        .padding(.vertical, 10)
                } else {
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(store.speechItems) { item in
                                speechRow(item)
                                Divider()
                            }
                        }
                    }
                }
            }
        }
        .frame(maxHeight: .infinity)
    }

    private func speechRow(_ item: SpeechItem) -> some View {
        HStack(spacing: 12) {
            Button {
                if playingItemID == item.id, player.playing {
                    player.toggle()
                } else {
                    play(item)
                }
            } label: {
                Image(systemName: playingItemID == item.id && player.playing ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: 26))
                    .foregroundStyle(LinearGradient.vox)
            }
            .buttonStyle(.plain)

            VStack(alignment: .leading, spacing: 3) {
                Text(item.preview)
                    .font(.callout)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    TagChip(text: TTSEngine.name(item.providerID))
                    if !item.voice.isEmpty { TagChip(text: item.voice, color: .purple) }
                    Text("\(Format.shortDate(item.date)) · \(Format.mmss(item.duration))")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }

            Spacer()

            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(item.text, forType: .string)
                showToast(L.t("Text copied", "文本已复制"))
            } label: {
                Image(systemName: "doc.on.doc")
            }
            .buttonStyle(.borderless)
            .help(L.t("Copy text", "复制原文"))

            Button {
                exportSpeech(item)
            } label: {
                Image(systemName: "square.and.arrow.up")
            }
            .buttonStyle(.borderless)
            .help(L.t("Export audio", "导出音频"))

            Button {
                if playingItemID == item.id { stopPlayback() }
                store.deleteSpeech(item)
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 7)
    }

    private func play(_ item: SpeechItem) {
        player.load(url: store.speechURL(for: item))
        playingItemID = item.id
        player.toggle()
    }

    private func stopPlayback() {
        player.unload()
        playingItemID = nil
    }

    private func exportSpeech(_ item: SpeechItem) {
        let panel = NSSavePanel()
        let ext = (item.fileName as NSString).pathExtension
        panel.nameFieldStringValue = item.preview.prefix(24).replacingOccurrences(of: "/", with: "-") + ".\(ext)"
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        try? FileManager.default.removeItem(at: dest)
        do {
            try FileManager.default.copyItem(at: store.speechURL(for: item), to: dest)
            showToast(L.t("Exported", "已导出"))
        } catch {
            state.errorMessage = L.t("Export failed: ", "导出失败：") + error.localizedDescription
        }
    }

    private func showToast(_ message: String) {
        withAnimation { toast = message }
        Task {
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            withAnimation { toast = nil }
        }
    }
}
