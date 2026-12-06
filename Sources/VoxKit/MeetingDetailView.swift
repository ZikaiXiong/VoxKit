import SwiftUI
import AppKit

/// Post-meeting track manager: play tracks/mixes (with a draggable scrubber), pick
/// tracks to mix, create a mix, transcribe a track or mix, and read EACH source's
/// own transcript (corrected vs. model-original) inline — so every track/mix keeps
/// its own editable result rather than sharing one combined view.
struct MeetingPanel: View {
    let session: Session
    @ObservedObject var state: AppState
    @ObservedObject var store: Store

    @StateObject private var player = PlayerController()
    @State private var playingURL: URL?
    @State private var selected: Set<UUID> = []

    private var meeting: MeetingData { session.meeting ?? MeetingData(folderName: "") }
    /// Any transcribe or clean-up for this meeting is in flight (serialized).
    private var busy: Bool { state.transcribingSource != nil || state.service.progress[session.id] != nil }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                tracksCard
                if !meeting.mixes.isEmpty { mixesCard }
                if !assignment.orphans.isEmpty { orphanCard }
            }
            .padding(.bottom, 6)
        }
        .onAppear {
            if selected.isEmpty { selected = Set(meeting.tracks.map(\.id)) }
        }
        .onDisappear { player.unload() }
    }

    // MARK: Tracks

    private var tracksCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label(L.t("Tracks", "音轨"), systemImage: "waveform").font(.headline)
                    Spacer()
                    if state.meetingMixing { ProgressView().controlSize(.small) }
                    Button {
                        createMix()
                    } label: {
                        Label(L.t("Create Mix", "生成混音"), systemImage: "square.stack.3d.down.forward")
                    }
                    .disabled(selected.count < 2 || state.meetingMixing)
                }

                ForEach(meeting.tracks) { track in
                    let url = store.trackURL(for: session, fileName: track.fileName)
                    VStack(alignment: .leading, spacing: 6) {
                        trackRow(track, url: url)
                            .contextMenu { revealItem(url) }
                        scrubber(for: url)
                        transcriptSection(sourceID: track.id)
                    }
                    if track.id != meeting.tracks.last?.id { Divider() }
                }
            }
        }
    }

    private func trackRow(_ track: Track, url: URL?) -> some View {
        HStack(spacing: 10) {
            Toggle("", isOn: Binding(
                get: { selected.contains(track.id) },
                set: { on in if on { selected.insert(track.id) } else { selected.remove(track.id) } }
            ))
            .labelsHidden().toggleStyle(.checkbox)

            playButton(url: url)

            VStack(alignment: .leading, spacing: 2) {
                Text(track.sourceName).font(.callout).lineLimit(1)
                HStack(spacing: 6) {
                    Image(systemName: track.kind == .microphone ? "mic" : "speaker.wave.2")
                        .font(.caption2).foregroundStyle(.tertiary)
                    Text(Format.mmss(track.duration)).font(.caption2).foregroundStyle(.tertiary)
                    if let w = track.warning {
                        TagChip(text: w, color: .orange)
                    }
                }
            }
            Spacer()
            transcribeButton(url: url, label: track.sourceName, sourceID: track.id)
        }
        .padding(.vertical, 3)
    }

    // MARK: Mixes

    private var mixesCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                Label(L.t("Mixes", "混音"), systemImage: "square.stack.3d.down.forward.fill").font(.headline)
                ForEach(meeting.mixes) { mix in
                    let url = store.mixURL(for: session, fileName: mix.fileName)
                    VStack(alignment: .leading, spacing: 6) {
                        mixRow(mix, url: url)
                            .contextMenu { revealItem(url) }
                        scrubber(for: url)
                        transcriptSection(sourceID: mix.id)
                    }
                    if mix.id != meeting.mixes.last?.id { Divider() }
                }
            }
        }
    }

    private func mixRow(_ mix: Mix, url: URL?) -> some View {
        let isDefault = meeting.defaultMixID == mix.id
        return HStack(spacing: 10) {
            Button {
                store.setDefaultMix(mix.id, for: session.id)
            } label: {
                Image(systemName: isDefault ? "star.fill" : "star")
                    .foregroundStyle(isDefault ? Color.yellow : Color.secondary)
            }
            .buttonStyle(.plain)
            .help(L.t("Use for transcription", "用于转写"))

            playButton(url: url)

            VStack(alignment: .leading, spacing: 2) {
                Text(mix.name).font(.callout).lineLimit(1)
                Text("\(Format.mmss(mix.duration)) · \(mix.trackIDs.count) \(L.t("tracks", "音轨"))")
                    .font(.caption2).foregroundStyle(.tertiary)
            }
            Spacer()
            transcribeButton(url: url, label: mix.name, sourceID: mix.id)
            Button {
                if playingURL == url { player.unload(); playingURL = nil }
                store.deleteMix(mix.id, for: session.id)
            } label: {
                Image(systemName: "trash").foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
        }
        .padding(.vertical, 3)
    }

    // MARK: Orphan transcripts (a deleted mix, or legacy data with no source match)

    private var orphanCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                Label(L.t("Other transcripts", "其他转写"), systemImage: "text.alignleft").font(.headline)
                SourceTranscriptSection(session: session, versions: assignment.orphans, state: state, store: store)
            }
        }
    }

    // MARK: Shared controls

    private func playButton(url: URL?) -> some View {
        Button {
            guard let url else { return }
            if playingURL == url {
                player.toggle()          // same item: pause / resume in place
            } else {
                player.load(url: url)    // different item: load and play from the start
                playingURL = url
                player.toggle()
            }
        } label: {
            Image(systemName: playingURL == url && player.playing ? "pause.circle.fill" : "play.circle.fill")
                .font(.system(size: 22))
                .foregroundStyle(LinearGradient.vox)
        }
        .buttonStyle(.plain)
        .disabled(url == nil)
    }

    /// Draggable progress bar — only under the item currently loaded in the player.
    @ViewBuilder
    private func scrubber(for url: URL?) -> some View {
        if let url, playingURL == url {
            HStack(spacing: 8) {
                Text(Format.mmss(player.position))
                    .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                Slider(value: Binding(get: { player.position }, set: { player.seek(to: $0) }),
                       in: 0...max(1, player.duration))
                    .controlSize(.mini)
                    .disabled(!player.ready)
                Text(Format.mmss(player.duration))
                    .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
            }
            .padding(.leading, 32)
            .padding(.trailing, 4)
        }
    }

    @ViewBuilder
    private func transcribeButton(url: URL?, label: String, sourceID: UUID) -> some View {
        let isActive = state.transcribingSource == sourceID.uuidString    // only THIS source spins
        Button {
            guard let url else { return }
            state.transcribeMeetingAudio(session: session, audioURL: url, label: label, sourceID: sourceID.uuidString)
        } label: {
            if isActive {
                ProgressView().controlSize(.small)
            } else {
                Label(L.t("Transcribe", "转写"), systemImage: "text.viewfinder")
            }
        }
        .disabled(url == nil || busy)
    }

    /// Context-menu entry that reveals a track/mix's `.wav` selected in Finder.
    @ViewBuilder
    private func revealItem(_ url: URL?) -> some View {
        if let url, FileManager.default.fileExists(atPath: url.path) {
            Button {
                revealInFinder(url)
            } label: {
                Label(L.t("Show in Finder", "在访达中显示"), systemImage: "folder")
            }
        }
    }

    @ViewBuilder
    private func transcriptSection(sourceID: UUID) -> some View {
        let versions = assignment.perSource[sourceID.uuidString] ?? []
        if !versions.isEmpty {
            SourceTranscriptSection(session: session, versions: versions, state: state, store: store)
                .padding(.leading, 32)
        }
    }

    // MARK: Transcript association

    /// Assigns every transcript to AT MOST one source so nothing double-displays.
    /// New transcripts match by stable `sourceID` (unambiguous). Legacy rows (no
    /// sourceID) fall back to the human label, but each is claimed by only ONE
    /// source — tracks first, then mixes, in order — so colliding/duplicate labels
    /// can't attach the same transcript to several rows. Whatever stays unclaimed
    /// (e.g. a deleted mix's transcript) is an orphan, surfaced separately.
    private var assignment: (perSource: [String: [TranscriptVersion]], orphans: [TranscriptVersion]) {
        var perSource: [String: [TranscriptVersion]] = [:]
        var claimed = Set<UUID>()
        let sources: [(id: String, label: String)] =
            meeting.tracks.map { ($0.id.uuidString, $0.sourceName) }
            + meeting.mixes.map { ($0.id.uuidString, $0.name) }

        // Pass 1: exact sourceID matches.
        for src in sources {
            let exact = session.transcripts.filter { $0.sourceID == src.id }
            guard !exact.isEmpty else { continue }
            perSource[src.id, default: []].append(contentsOf: exact)
            exact.forEach { claimed.insert($0.id) }
        }
        // Pass 2: legacy label matches, each claimed once.
        for src in sources {
            let legacy = session.transcripts.filter {
                $0.sourceID == nil && $0.source == src.label && !claimed.contains($0.id)
            }
            guard !legacy.isEmpty else { continue }
            perSource[src.id, default: []].append(contentsOf: legacy)
            legacy.forEach { claimed.insert($0.id) }
        }
        let orphans = session.transcripts.filter { !claimed.contains($0.id) }
        return (perSource, orphans)
    }

    private func createMix() {
        let ids = meeting.tracks.map(\.id).filter { selected.contains($0) }
        let names = meeting.tracks.filter { selected.contains($0.id) }.map(\.sourceName)
        let name = ids.count == meeting.tracks.count
            ? L.t("Full Mix", "完整混音")
            : names.joined(separator: " + ")
        Task { await state.createMeetingMix(sessionID: session.id, trackIDs: ids, name: name) }
    }
}

// MARK: - Per-source transcript display (corrected / model-original)

/// One source's transcript(s): a Corrected/Original toggle, an editable corrected
/// draft, copy / clean-up / save-&-learn, and a version picker when the source was
/// re-transcribed more than once. Mirrors the single-file detail view, compactly.
private struct SourceTranscriptSection: View {
    let session: Session
    let versions: [TranscriptVersion]          // chronological; latest is the default shown
    @ObservedObject var state: AppState
    @ObservedObject var store: Store

    @State private var selectedID: UUID?
    @State private var tab: Tab = .corrected
    @State private var copied = false
    enum Tab { case original, corrected }

    private var current: TranscriptVersion? {
        if let id = selectedID, let v = versions.first(where: { $0.id == id }) { return v }
        return versions.last
    }

    /// A transcribe/clean-up for this meeting is in flight (serialized).
    private var busy: Bool { state.transcribingSource != nil || state.service.progress[session.id] != nil }

    var body: some View {
        if let v = current {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Picker("", selection: $tab) {
                        Text(L.t("Corrected", "修正稿")).tag(Tab.corrected)
                        Text(L.t("Original", "模型原文")).tag(Tab.original)
                    }
                    .pickerStyle(.segmented).labelsHidden().frame(width: 168).controlSize(.small)

                    if versions.count > 1 {
                        Picker("", selection: Binding(get: { v.id }, set: { selectedID = $0 })) {
                            ForEach(versions) { ver in
                                Text("\(Providers.displayName(forID: ver.providerID)) · \(ver.model == "on-device" ? L.t("on-device", "本机") : ver.model)")
                                    .tag(ver.id)
                            }
                        }
                        .labelsHidden().fixedSize().controlSize(.small)
                    }

                    Spacer()
                    if let note = v.note {
                        Text(note).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }

                Group {
                    if tab == .original {
                        ScrollView {
                            Text(v.originalText.isEmpty ? L.t("(empty)", "（空）") : v.originalText)
                                .textSelection(.enabled)
                                .font(.system(size: 13))
                                .lineSpacing(4)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(8)
                        }
                    } else {
                        TextEditor(text: store.correctedBinding(sessionID: session.id, transcriptID: v.id))
                            .font(.system(size: 13))
                            .lineSpacing(4)
                            .scrollContentBackground(.hidden)
                            .padding(4)
                    }
                }
                .frame(height: 150)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color(nsColor: .textBackgroundColor))
                        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(.quaternary, lineWidth: 1))
                )

                HStack(spacing: 8) {
                    Button {
                        let text = tab == .original ? v.originalText : v.displayText
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(text, forType: .string)
                        copied = true
                        Task { try? await Task.sleep(nanoseconds: 1_200_000_000); copied = false }
                    } label: {
                        Label(copied ? L.t("Copied", "已复制") : L.t("Copy", "复制"),
                              systemImage: copied ? "checkmark" : "doc.on.doc")
                    }
                    .controlSize(.small)

                    Button {
                        state.aiCorrect(sessionID: session.id, transcriptID: v.id)
                    } label: {
                        if state.transcribingSource == v.id.uuidString {
                            ProgressView().controlSize(.small)
                        } else {
                            Label(L.t("Clean Up", "清理润色"), systemImage: "wand.and.stars")
                        }
                    }
                    .controlSize(.small)
                    .disabled(busy)

                    Spacer()

                    Button {
                        let corrected = v.correctedText ?? v.originalText
                        _ = store.learn(original: v.originalText, corrected: corrected)
                    } label: {
                        Label(L.t("Save & Learn", "保存并学习"), systemImage: "brain.head.profile")
                    }
                    .controlSize(.small)
                    .disabled(!v.hasCorrection)
                }
            }
            .padding(.vertical, 4)
        }
    }
}
