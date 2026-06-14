import SwiftUI
import AppKit

/// Post-meeting track manager: play tracks, pick tracks to mix, create a mix,
/// and send a track or mix to transcription. Shown in the session detail view
/// when the session has a multi-track meeting payload.
struct MeetingPanel: View {
    let session: Session
    @ObservedObject var state: AppState
    @ObservedObject var store: Store

    @StateObject private var player = PlayerController()
    @State private var playingURL: URL?
    @State private var selected: Set<UUID> = []

    private var meeting: MeetingData { session.meeting ?? MeetingData(folderName: "") }
    private var transcribing: Bool { state.service.progress[session.id] != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            tracksCard
            if !meeting.mixes.isEmpty { mixesCard }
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
                    .help(L.t("Mix the selected tracks into one file", "把所选音轨混合为一个文件"))
                }

                ForEach(meeting.tracks) { track in
                    trackRow(track)
                    if track.id != meeting.tracks.last?.id { Divider() }
                }
            }
        }
    }

    private func trackRow(_ track: Track) -> some View {
        let url = store.trackURL(for: session, fileName: track.fileName)
        return HStack(spacing: 10) {
            Toggle("", isOn: Binding(
                get: { selected.contains(track.id) },
                set: { on in if on { selected.insert(track.id) } else { selected.remove(track.id) } }
            ))
            .labelsHidden().toggleStyle(.checkbox)

            playButton(url: url)

            VStack(alignment: .leading, spacing: 2) {
                Text(track.sourceName).font(.callout).lineLimit(1)
                HStack(spacing: 6) {
                    Image(systemName: track.kind == .systemLoopback ? "speaker.wave.2" : "mic")
                        .font(.caption2).foregroundStyle(.tertiary)
                    Text(Format.mmss(track.duration)).font(.caption2).foregroundStyle(.tertiary)
                    if let w = track.warning {
                        TagChip(text: w, color: .orange)
                    }
                }
            }
            Spacer()
            transcribeButton(url: url, label: track.sourceName)
        }
        .padding(.vertical, 3)
    }

    // MARK: Mixes

    private var mixesCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                Label(L.t("Mixes", "混音"), systemImage: "square.stack.3d.down.forward.fill").font(.headline)
                ForEach(meeting.mixes) { mix in
                    mixRow(mix)
                    if mix.id != meeting.mixes.last?.id { Divider() }
                }
            }
        }
    }

    private func mixRow(_ mix: Mix) -> some View {
        let url = store.mixURL(for: session, fileName: mix.fileName)
        let isDefault = meeting.defaultMixID == mix.id
        return HStack(spacing: 10) {
            Button {
                store.setDefaultMix(mix.id, for: session.id)
            } label: {
                Image(systemName: isDefault ? "star.fill" : "star")
                    .foregroundStyle(isDefault ? Color.yellow : Color.secondary)
            }
            .buttonStyle(.plain)
            .help(L.t("Default mix for transcription", "默认用于转写的混音"))

            playButton(url: url)

            VStack(alignment: .leading, spacing: 2) {
                Text(mix.name).font(.callout).lineLimit(1)
                Text("\(Format.mmss(mix.duration)) · \(mix.trackIDs.count) \(L.t("tracks", "音轨"))")
                    .font(.caption2).foregroundStyle(.tertiary)
            }
            Spacer()
            transcribeButton(url: url, label: mix.name)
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

    // MARK: Shared controls

    private func playButton(url: URL?) -> some View {
        Button {
            guard let url else { return }
            if playingURL == url {
                player.toggle()          // same track: pause / resume in place
            } else {
                player.load(url: url)    // different track: load and play from the start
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

    @ViewBuilder
    private func transcribeButton(url: URL?, label: String) -> some View {
        Button {
            guard let url else { return }
            state.transcribeMeetingAudio(session: session, audioURL: url, label: label)
        } label: {
            if transcribing {
                ProgressView().controlSize(.small)
            } else {
                Label(L.t("Transcribe", "转写"), systemImage: "text.viewfinder")
            }
        }
        .disabled(url == nil || transcribing)
        .help(L.t("Transcribe this audio with the meeting model", "用会议模型转写这段音频"))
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
