import Foundation

/// The transcription pipeline: split the audio (skipping long silences),
/// transcribe the chunks in parallel, merge with timestamps, optionally clean up
/// with AI.
@MainActor
final class TranscriptionService: ObservableObject {
    struct Progress: Equatable {
        var done: Int
        var total: Int
        var label: String? = nil   // shown instead of the counts when set (e.g. "AI correcting…")
    }

    @Published var progress: [UUID: Progress] = [:]

    var isBusy: Bool { !progress.isEmpty }

    /// Apple's recognizer needs a concrete language; "Auto" means the interface language.
    static func appleLanguage(_ language: LanguageChoice) -> String {
        language == .auto ? L.lang : language.rawValue
    }

    /// Chunks are ten minutes. The exception is Apple's server-side recognizer
    /// (used for languages without an on-device model), which stops after about
    /// a minute per request.
    private static func chunkSeconds(provider: Provider, language: LanguageChoice) -> Double {
        if provider.id == "apple", !AppleSpeech.supportsOnDevice(lang: appleLanguage(language)) { return 55 }
        return 600
    }

    @discardableResult
    func transcribe(session: Session, provider: Provider, model: String,
                    language: LanguageChoice, store: Store,
                    audioURL: URL? = nil, sourceLabel: String? = nil, sourceID: String? = nil) async -> TranscriptVersion? {
        let audioURL = audioURL ?? store.audioURL(for: session)
        let sessionID = session.id
        progress[sessionID] = Progress(done: 0, total: 0)
        defer { progress[sessionID] = nil }

        do {
            // 1. Split off the main thread. Quiet recordings are amplified; long
            //    silences are cut so they aren't uploaded and paid for.
            let chunkSeconds = Self.chunkSeconds(provider: provider, language: language)
            let skipSilence = (UserDefaults.standard.object(forKey: "skipSilence") as? Bool) ?? true
            let compress = provider.compressesUploads
            let chunks = try await Task.detached(priority: .userInitiated) {
                let prepared = try AudioChunker.prepareChunks(source: audioURL, maxChunkSeconds: chunkSeconds,
                                                              boostQuiet: true, skipSilence: skipSilence).chunks
                return compress ? AudioChunker.compressForUpload(prepared) : prepared
            }.value
            let total = chunks.count
            progress[sessionID] = Progress(done: 0, total: total)

            // 2. The lexicon rides along as a prompt. Whisper-family models copy
            //    the prompt's script, so the Chinese lead-in is used only when the
            //    user picked Chinese — on Auto it would turn English audio into
            //    Chinese text.
            var promptParts: [String] = []
            if provider.supportsPrompt {
                if language == .zh { promptParts.append("以下是普通话的句子，请使用简体中文转写。") }
                if let glossary = Learner.hotwordPrompt(store.lexicon, chinese: language == .zh) {
                    promptParts.append(glossary)
                }
            }
            let prompt = promptParts.isEmpty ? nil : promptParts.joined(separator: " ")

            // 3. Transcribe, several chunks at a time
            let languageCode = language.apiCode
            let appleLanguage = Self.appleLanguage(language)
            let results = await Parallel.map(
                count: total, limit: Parallel.limit(for: provider),
                progress: { [weak self] done in self?.progress[sessionID] = Progress(done: done, total: total) }
            ) { index in
                await Self.transcribeChunk(chunks[index], timeOffset: total > 1 ? chunks[index].start : 0,
                                           provider: provider, model: model, languageCode: languageCode,
                                           prompt: prompt, appleLanguage: appleLanguage)
            }
            AudioChunker.cleanup(chunks)

            // 4. Merge in order
            var pieces: [String] = []
            var failures = 0
            var lastFailure = ""
            for (chunk, result) in zip(chunks, results) {
                var text = result.text
                if let failure = result.failure {
                    failures += 1
                    lastFailure = failure
                    text = L.t("[Chunk failed: \(failure)]", "〔本段转写失败：\(failure)〕")
                }
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                // Diarized text already carries [mm:ss] speaker stamps of its own
                if total > 1, !trimmed.hasPrefix("[") {
                    pieces.append("[\(Format.mmss(chunk.start))] \(trimmed)")
                } else {
                    pieces.append(trimmed)
                }
            }
            // Nothing but failure markers is not a transcript: report the error
            // and store nothing (the audio stays).
            if total > 0, failures == total {
                throw VoxError.message(total == 1 ? lastFailure
                    : L.t("all \(total) chunks failed — last error: ",
                          "全部 \(total) 段转写都失败了，最后一次错误：") + lastFailure)
            }

            var joined = pieces.joined(separator: total > 1 ? "\n\n" : "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            // Chinese always comes out Simplified, whatever script the model chose
            if language == .zh || language == .auto, LanguageDetect.shouldConvertToSimplified(joined) {
                joined = LanguageDetect.simplified(joined)
            }

            var notes: [String] = []
            if failures > 0 {
                notes.append(L.t("\(failures)/\(total) chunks failed", "\(failures)/\(total) 段失败"))
            }
            var version = TranscriptVersion(
                providerID: provider.id, model: model, language: language.rawValue,
                originalText: joined, chunkCount: total, note: nil)
            version.source = sourceLabel
            version.sourceID = sourceID

            // 5. Optional AI cleanup (the model's own text is always kept)
            if AICorrector.autoEnabled && AICorrector.isConfigured && failures == 0 {
                progress[sessionID] = Progress(done: total, total: total, label: L.t("AI correcting…", "AI 修正中…"))
                do {
                    let outcome = try await AICorrector.correct(
                        text: version.displayText, language: version.language, lexicon: store.lexicon)
                    if outcome.hasChange {
                        version.correctedText = outcome.text
                    } else if outcome.skippedChunks > 0 {
                        notes.append(L.t("AI correction skipped", "AI 修正被跳过"))
                    }
                } catch {
                    notes.append(L.t("AI correction failed", "AI 修正失败"))
                }
            }
            version.note = notes.isEmpty ? nil : notes.joined(separator: " · ")

            store.appendTranscript(version, to: sessionID)
            AutoNamer.nameIfNeeded(sessionID: sessionID, store: store)
            return version
        } catch {
            AppState.shared.errorMessage = L.t("Transcription failed for “\(session.title)”: ", "「\(session.title)」转写失败：")
                + error.localizedDescription
            return nil
        }
    }

    /// One chunk's outcome: cleaned text, or the failure description.
    struct ChunkResult: Sendable {
        var text: String
        var failure: String?
    }

    /// Transcribes one chunk off the main actor, so several can be in flight at
    /// once. A failed request is retried once, and up to twice more while the
    /// failure stays transient (5xx, TLS resets, dropped connections, timeouts).
    nonisolated static func transcribeChunk(_ chunk: AudioChunk, timeOffset: TimeInterval,
                                            provider: Provider, model: String,
                                            languageCode: String?, prompt: String?,
                                            appleLanguage: String) async -> ChunkResult {
        var text = ""
        var lastError: Error?
        for attempt in 0..<4 {
            do {
                switch provider.id {
                case "apple":
                    text = try await AppleSpeech.transcribeFile(url: chunk.url, language: appleLanguage)
                case LocalWhisper.providerID:
                    text = try await LocalWhisper.shared.transcribe(audio: chunk.url, model: model,
                                                                    language: languageCode, prompt: prompt)
                default:
                    text = try await CloudTranscriber.transcribe(fileURL: chunk.url, provider: provider, model: model,
                                                                 language: languageCode, prompt: prompt,
                                                                 timeOffset: timeOffset)
                }
                lastError = nil
                break
            } catch {
                lastError = error
                guard attempt == 0 || (attempt < 3 && VoxError.isTransient(error)) else { break }
                let backoff: [UInt64] = [1_200_000_000, 3_000_000_000, 6_000_000_000]
                try? await Task.sleep(nanoseconds: backoff[min(attempt, backoff.count - 1)])
            }
        }
        if let lastError {
            return ChunkResult(text: "", failure: lastError.localizedDescription)
        }
        // A model that hears nothing sometimes returns our own prompt, or
        // video-caption boilerplate, instead of speech.
        if Learner.isPromptEcho(text) { return ChunkResult(text: "") }
        return ChunkResult(text: Learner.strippingCaptionHallucinations(text))
    }
}
