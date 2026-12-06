import Foundation

/// OpenAI Whisper running on this Mac through MLX (`mlx-whisper` in a Python
/// environment the user installed). Free, offline, and private: the audio file
/// is handed to a local helper process by path and never leaves the machine.
///
/// The helper is long-lived — the ~1.5 GB model loads once and stays warm, so a
/// dictation comes back in about a second instead of paying ~4.5 s of start-up
/// (Python launch, weight loading, first-run GPU warm-up) on every call. It is
/// warmed up the moment a recording starts, speaks one JSON object per line
/// over stdin/stdout, and is shut down after 30 idle minutes to give the
/// memory back.
actor LocalWhisper {
    static let shared = LocalWhisper()
    static let providerID = "whisper-local"

    /// Lead-in the helper prepends when it detects Chinese in Auto mode. Whisper
    /// copies its prompt's style: without a punctuated Simplified-Chinese lead-in,
    /// Chinese comes out unpunctuated (and sometimes Traditional).
    static let zhHint = "以下内容可能中英夹杂，请按原语言转写，中文使用简体中文。"

    // MARK: Configuration

    static var defaultPythonPath: String { NSHomeDirectory() + "/venvs/mlx-whisper/bin/python" }

    /// Python interpreter of the environment that has `mlx-whisper` installed.
    static var pythonPath: String {
        let stored = (UserDefaults.standard.string(forKey: "whisperLocal.python") ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return stored.isEmpty ? defaultPythonPath : (stored as NSString).expandingTildeInPath
    }

    static var isInstalled: Bool { FileManager.default.isExecutableFile(atPath: pythonPath) }

    /// Hugging Face repo for a model name from the picker.
    static func repo(for model: String) -> String {
        model.contains("/") ? model : "mlx-community/" + model
    }

    /// Whether the model's weights are already in the local Hugging Face cache
    /// (the helper runs offline, so it can't fetch them on demand).
    static func modelIsDownloaded(_ model: String) -> Bool {
        let env = ProcessInfo.processInfo.environment
        let hub = env["HF_HUB_CACHE"]
            ?? (env["HF_HOME"].map { $0 + "/hub" })
            ?? NSHomeDirectory() + "/.cache/huggingface/hub"
        let snapshots = hub + "/models--" + repo(for: model).replacingOccurrences(of: "/", with: "--") + "/snapshots"
        return !((try? FileManager.default.contentsOfDirectory(atPath: snapshots)) ?? []).isEmpty
    }

    /// Why local Whisper can't run right now, or nil when it's ready.
    static func unavailableReason(model: String) -> String? {
        guard isInstalled else {
            return L.t("Local Whisper isn't set up: no Python found at \(pythonPath). Install mlx-whisper, or fix the path under Settings → Local Whisper.",
                       "本地 Whisper 尚未就绪：在 \(pythonPath) 找不到 Python。请安装 mlx-whisper，或到「设置 → 本地 Whisper」修改路径。")
        }
        guard modelIsDownloaded(model) else {
            return L.t("The model \(repo(for: model)) isn't downloaded yet. Run in Terminal: hf download \(repo(for: model))",
                       "模型 \(repo(for: model)) 还没有下载。请在终端运行：hf download \(repo(for: model))")
        }
        return nil
    }

    // MARK: Worker process

    private var process: Process?
    private var stdin: FileHandle?
    private var buffer = Data()
    private var pending: [Int: CheckedContinuation<String, Error>] = [:]
    private var nextID = 1
    private var activity = 0
    private let stderrTail = StderrTail()

    /// Transcribes one audio file. `language` nil = auto-detect (the helper then
    /// adds the Chinese lead-in itself when it hears Chinese).
    func transcribe(audio: URL, model: String, language: String?, prompt: String?) async throws -> String {
        var request: [String: Any] = ["audio": audio.path]
        if let language, !language.isEmpty {
            request["language"] = language
        } else {
            request["zh_hint"] = Self.zhHint
        }
        if let prompt, !prompt.isEmpty { request["prompt"] = prompt }
        return try await send(request, model: model)
    }

    /// Starts the helper and loads the model ahead of time. Called when a
    /// recording begins, so the start-up cost is paid while the user is still
    /// speaking. A no-op when already warm; failures surface on the real request.
    func warmUp(model: String) async {
        _ = try? await send(["warm": true], model: model)
    }

    private func send(_ fields: [String: Any], model: String) async throws -> String {
        if let reason = Self.unavailableReason(model: model) { throw VoxError.message(reason) }
        try startIfNeeded()
        let id = nextID
        nextID += 1
        var request = fields
        request["id"] = id
        request["model"] = Self.repo(for: model)
        var line = try JSONSerialization.data(withJSONObject: request)
        line.append(0x0A)

        activity += 1
        defer { scheduleIdleShutdown() }
        return try await withCheckedThrowingContinuation { continuation in
            pending[id] = continuation
            do {
                try stdin?.write(contentsOf: line)
            } catch {
                pending[id] = nil
                continuation.resume(throwing: VoxError.message(
                    L.t("Local Whisper helper is not responding: ", "本地 Whisper 助手进程无响应：") + error.localizedDescription))
            }
        }
    }

    private func startIfNeeded() throws {
        if let process, process.isRunning { return }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VoxKit", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let script = support.appendingPathComponent("whisper_worker.py")
        try Self.workerScript.write(to: script, atomically: true, encoding: .utf8)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: Self.pythonPath)
        proc.arguments = ["-u", script.path]
        var env = ProcessInfo.processInfo.environment
        // Apps launched from Finder get a bare PATH; ffmpeg (only needed for
        // non-WAV input) lives in Homebrew.
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "/usr/bin:/bin")
        env["HF_HUB_OFFLINE"] = "1"
        proc.environment = env
        let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        // An ordered stream keeps stdout chunks in sequence on their way into the actor.
        let (stream, feed) = AsyncStream<Data>.makeStream()
        outPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                feed.finish()
            } else {
                feed.yield(data)
            }
        }
        let tail = stderrTail
        tail.reset()
        errPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil } else { tail.append(data) }
        }
        try proc.run()
        process = proc
        stdin = inPipe.fileHandleForWriting
        buffer = Data()
        Task { [weak self] in
            for await data in stream { await self?.ingest(data) }
            await self?.workerExited(proc)
        }
    }

    private func ingest(_ data: Data) {
        buffer.append(data)
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = buffer.subdata(in: buffer.startIndex..<newline)
            buffer.removeSubrange(buffer.startIndex...newline)
            guard let reply = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let id = reply["id"] as? Int, let continuation = pending.removeValue(forKey: id) else { continue }
            if let error = reply["error"] as? String {
                continuation.resume(throwing: VoxError.message(L.t("Local Whisper: ", "本地 Whisper：") + error))
            } else {
                continuation.resume(returning: (reply["text"] as? String) ?? "")
            }
        }
    }

    private func workerExited(_ proc: Process) {
        guard process === proc else { return }
        process = nil
        stdin = nil
        let detail = stderrTail.lastLine
        for (_, continuation) in pending {
            continuation.resume(throwing: VoxError.message(
                L.t("Local Whisper helper quit unexpectedly", "本地 Whisper 助手进程意外退出")
                + (detail.isEmpty ? "" : "：" + detail)))
        }
        pending.removeAll()
    }

    /// Frees the model's memory after 30 minutes without a request.
    private func scheduleIdleShutdown() {
        let stamp = activity
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1800 * 1_000_000_000)
            await self?.shutdownIfIdle(since: stamp)
        }
    }

    private func shutdownIfIdle(since stamp: Int) {
        guard stamp == activity, pending.isEmpty else { return }
        shutdown()
    }

    /// Stops the helper (closing stdin ends its read loop).
    func shutdown() {
        try? stdin?.close()
        stdin = nil
        process = nil
    }

    /// Rolling tail of the helper's stderr, for a useful message if it dies.
    private final class StderrTail: @unchecked Sendable {
        private let lock = NSLock()
        private var text = ""
        func reset() { lock.lock(); text = ""; lock.unlock() }
        func append(_ data: Data) {
            guard let s = String(data: data, encoding: .utf8) else { return }
            lock.lock(); text = String((text + s).suffix(4000)); lock.unlock()
        }
        var lastLine: String {
            lock.lock(); defer { lock.unlock() }
            return text.split(separator: "\n").last { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                .map { String($0.prefix(300)) } ?? ""
        }
    }

    // MARK: Helper script

    static let workerScript = #"""
# VoxKit local-Whisper worker. Long-lived: reads one JSON request per line on
# stdin, writes one JSON reply per line on stdout. The model stays loaded
# between requests. Audio never leaves this machine (HF hub is forced offline).
import json
import os
import sys

proto = os.fdopen(os.dup(1), "w", buffering=1)   # replies go to the real stdout
os.dup2(2, 1)                                    # anything a library prints goes to stderr
os.environ.setdefault("HF_HUB_OFFLINE", "1")

import hashlib
import wave

import numpy as np
import mlx.core as mx
import mlx_whisper
from mlx_whisper.audio import N_FRAMES, N_SAMPLES, load_audio, log_mel_spectrogram, pad_or_trim
from mlx_whisper.transcribe import ModelHolder


def load(path):
    """16 kHz mono 16-bit WAV (what VoxKit writes) is read directly; anything
    else goes through mlx_whisper's ffmpeg loader."""
    try:
        with wave.open(path, "rb") as w:
            if w.getframerate() == 16000 and w.getnchannels() == 1 and w.getsampwidth() == 2:
                pcm = np.frombuffer(w.readframes(w.getnframes()), dtype=np.int16)
                return pcm.astype(np.float32) / 32768.0
    except Exception:
        pass
    return load_audio(path)


_encoded = {}   # fingerprint of the last encoder input -> its output


def get_model(repo):
    """The shared model, with its audio encoder memoized on the last input.

    The encoder is ~80% of the cost of a short clip (Whisper always encodes a
    full 30 s window). Language detection and the transcription that follows
    feed it the very same window, as do temperature-fallback retries, so
    remembering one result halves the latency of an auto-language dictation.
    """
    model = ModelHolder.get_model(repo, mx.float16)
    base = type(model.encoder)
    if not getattr(base, "_voxkit_cached", False):
        class CachedEncoder(base):
            _voxkit_cached = True

            def __call__(self, x):
                key = (x.shape, hashlib.blake2b(np.array(x).tobytes(), digest_size=16).digest())
                if _encoded.get("key") != key:
                    out = super().__call__(x)
                    mx.eval(out)
                    _encoded["key"], _encoded["out"] = key, out
                return _encoded["out"]

        model.encoder.__class__ = CachedEncoder
    return model


def detect_language(model, audio):
    # Build exactly the first window transcribe() will decode (content frames,
    # zero-padded to 30 s) so the encoder result is reused, not recomputed.
    mel = log_mel_spectrogram(audio, n_mels=model.dims.n_mels, padding=N_SAMPLES)
    content = mel.shape[-2] - N_FRAMES
    segment = pad_or_trim(mel[: min(content, N_FRAMES)], N_FRAMES, axis=-2).astype(mx.float16)
    _, probs = model.detect_language(segment)
    return max(probs, key=probs.get)


_warmed = set()


def warm(repo):
    """Loads the model and runs one throwaway inference, so the first real
    request doesn't pay for loading weights and compiling GPU kernels."""
    if repo in _warmed:
        return
    get_model(repo)
    mlx_whisper.transcribe(np.zeros(16000, dtype=np.float32), path_or_hf_repo=repo,
                           language="en", verbose=None)
    _warmed.add(repo)


def handle(req):
    repo = req["model"]
    if req.get("warm"):
        warm(repo)
        return {"text": ""}
    model = get_model(repo)
    audio = load(req["audio"])
    language = req.get("language") or None
    prompt = req.get("prompt") or ""
    if language is None:
        language = detect_language(model, audio)
        # Whisper copies the prompt's style: a punctuated Simplified-Chinese
        # lead-in is what makes Chinese come out punctuated and Simplified.
        if language == "zh" and req.get("zh_hint"):
            prompt = (req["zh_hint"] + " " + prompt).strip()
    result = mlx_whisper.transcribe(audio, path_or_hf_repo=repo, language=language,
                                    initial_prompt=prompt or None, verbose=None)
    _warmed.add(repo)
    return {"text": result["text"].strip(), "language": language}


proto.write(json.dumps({"ready": True}) + "\n")
for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    reply = {}
    try:
        req = json.loads(line)
        reply["id"] = req.get("id")
        reply.update(handle(req))
    except Exception as e:   # one bad request must not kill the worker
        detail = [l for l in str(e).strip().splitlines() if l.strip()]
        reply["error"] = f"{type(e).__name__}: {detail[-1] if detail else ''}"[:300]
    proto.write(json.dumps(reply, ensure_ascii=False) + "\n")
"""#
}
