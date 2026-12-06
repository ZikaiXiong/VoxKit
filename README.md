# VoxKit

> A lightweight macOS menu-bar app for speech-to-text and text-to-speech — press a
> hotkey anywhere, talk, and the transcript lands on your clipboard.

![Platform](https://img.shields.io/badge/macOS-13%2B-blue)
![Swift](https://img.shields.io/badge/Swift-5-orange)
![License](https://img.shields.io/badge/license-Apache--2.0-green)

<p align="center">
  <img src="docs/screenshot.jpg" alt="VoxKit main window" width="720">
</p>

VoxKit lives in your menu bar and stays out of the way. It is a small, native SwiftUI
app (~5 MB, no Electron, no background daemons) built by
[Zikai Xiong](https://zikaixiong.github.io) with Claude (Fable 5).
The interface is fully localized in English, Simplified Chinese, Spanish, French, and
Japanese, and switches live.
Currently 0.x — it works well, but expect rough edges.

## Features

**Dictation, anywhere, with the model of your choice**
- Press the global hotkey (default `⌥ Space`) in any app, speak, press it again —
  the transcript is copied to your clipboard instantly, with optional auto-paste
- A floating review panel (resizable, never steals focus) lets you touch the text up,
  run a one-click AI cleanup (`⌘J`), or just ignore it while you paste
- Pick your engine per task: Apple's on-device recognition (free, offline, live
  streaming text), **OpenAI Whisper running locally** through MLX (free, offline,
  about a second per dictation on Apple silicon), or cloud models from OpenAI, Groq,
  and any OpenAI-compatible endpoint
- Long silences are cut out before upload (conservatively — whispering survives), so
  think-pause-speak dictation doesn't pay for dead air
- Quick Dictation and Meeting modes each remember their own service and model

**Meeting recording — multi-track**
- Pick several audio sources before recording and capture each to its own track:
  your mic, **native system audio** (ScreenCaptureKit — captures your Mac's sound with
  no extra software, just a one-time Screen Recording permission), or a loopback device
  like BlackHole
- After the meeting, a track manager lets you play tracks, mix selected tracks
  offline into a new file, and transcribe any track or mix — e.g. "remote audio
  only", "my mic only", or a full mix — each transcript tagged with its source
- Speaker diarization with OpenAI's diarization model (`[02:15] Speaker A: …`); long
  audio is split automatically at quiet points and merged back with timestamps; chunks are
  transcribed in parallel (4 at a time), so an hour-long meeting takes minutes
- Every recording is kept in a local library (meetings as `tracks/` + `mixes/` +
  `manifest.json`) — re-transcribe with a different model any time, compare versions,
  drag in external audio files (wav/mp3/m4a/aac/flac/aiff/caf/qta) too

**Text-to-speech**
- A dedicated Speak page turns text into audio: system voices (free, offline,
  exportable), OpenAI voices, or any OpenAI-compatible TTS endpoint, with voice and
  speed controls
- No length limit: text over a provider's per-request cap is split at sentence
  boundaries, synthesized part by part and merged into a single audio file
  automatically
- Generated audio is saved automatically; replay, export, or speak it right away

**A lexicon that learns your vocabulary**
- Words you type while correcting transcripts become hotwords automatically; frequent
  words are mined from your history as one-click candidates
- Hotwords are injected into transcription prompts and AI cleanup, so names and
  technical terms come out spelled right — corrections are contextual, never blind
  find-and-replace

**Keys in the Keychain, data on your disk**
- API keys are stored in the **macOS Keychain** — never in files, never in logs
- All recordings, transcripts, and the lexicon stay in
  `~/Library/Application Support/VoxKit/`; no telemetry, no analytics, and no network
  traffic except the model requests you explicitly trigger

## Install

### Option 1 — download the app (no tools required)

1. Grab `VoxKit-<version>.zip` from [Releases](../../releases) and unzip it
2. Drag `VoxKit.app` into **Applications**
3. First launch: the app is not notarized (no Apple Developer subscription), so macOS
   blocks the first double-click —
   - **macOS 15+**: double-click once, then open *System Settings → Privacy & Security*,
     scroll down, click **Open Anyway**
   - **macOS 14 and earlier**: right-click the app → **Open** → **Open**
   - or clear the quarantine flag in Terminal: `xattr -cr /Applications/VoxKit.app`

### Option 2 — build from source

```bash
git clone https://github.com/zikaixiong/VoxKit.git
cd VoxKit
./build.sh            # compiles and packages dist/VoxKit.app
open dist/VoxKit.app
```

Only the Xcode Command Line Tools are required — the build script drives `swiftc`
directly, so there is no Xcode project and no package resolution step.
`./build.sh --zip` additionally produces a distributable zip.

`./scripts/run-tests.sh` runs the test suite the same way (no Xcode needed): text
splitting, silence detection, audio merging and compression on synthesized audio,
request shapes, localization coverage in all five languages, and — when mlx-whisper
is installed — a real end-to-end local transcription.

## Usage

1. **Set up a model** (optional) — on-device recognition works with zero setup. For
   cloud models, paste an API key under *Settings → Services*
2. **Dictate** — press `⌥ Space` anywhere, speak, press again. Watch the level meter
   bounce in the floating bar; the text is copied the moment recognition finishes
3. **Record a meeting** — switch to Meeting mode on the Dictate page; pause/resume as
   needed. The transcript appears in History with timestamps (and speakers, with
   `gpt-4o-transcribe-diarize`)
4. **Fix and teach** — edit any transcript in History (or in the post-dictation
   panel) and save; the words you introduced join your lexicon and improve future
   recognition
5. **Speak** — paste text into the Speak page, pick a voice, generate

## Permissions

VoxKit asks only for what each feature needs:

| Permission | When | Why |
|---|---|---|
| **Microphone** | first recording | capturing audio to transcribe |
| **Speech Recognition** | first on-device transcription | Apple's system recognizer processes your audio (offline when the language supports it) |
| **Accessibility** | only if you enable *auto-paste* | simulating `⌘V` into the frontmost app |
| **Screen Recording** | only if you record *System Audio* in a meeting | macOS routes system-audio capture through ScreenCaptureKit; no video is kept |

After an update, macOS can keep showing VoxKit switched on under *Screen & System
Audio Recording* while refusing the new build — the app is not notarized, so each
build counts as a different app. Select VoxKit in that list, remove it with **–**,
then reopen VoxKit and allow it again.

API keys are written to your login Keychain under the service
`com.zikai.voxkit` and are sent only as authorization headers to the service they
belong to. Nothing else leaves your machine.

## Supported services

| Service | Transcription | TTS | Notes |
|---|---|---|---|
| Apple (on-device) | ✓ live + file | ✓ system voices | free, offline, no key |
| Local Whisper (MLX) | ✓ | | whisper-large-v3-turbo on this Mac via [mlx-whisper](https://pypi.org/project/mlx-whisper/) — free, offline, private |
| OpenAI | ✓ | ✓ | gpt-4o(-mini)-transcribe, gpt-4o-transcribe-diarize, gpt-4o-mini-tts |
| Groq | ✓ | — | whisper-large-v3(-turbo) — fastest cloud option |
| Custom | ✓ | ✓ | any OpenAI-compatible endpoint |

### Local Whisper (optional)

To transcribe entirely on your Mac, install [mlx-whisper](https://pypi.org/project/mlx-whisper/)
into a virtual environment and download the model once:

```bash
python3 -m venv ~/venvs/mlx-whisper
~/venvs/mlx-whisper/bin/pip install mlx-whisper
~/venvs/mlx-whisper/bin/hf download mlx-community/whisper-large-v3-turbo
```

Then pick **Local Whisper (MLX)** as the service. VoxKit keeps a small helper process
warm while you use it (about 1.5 GB of memory, released after 30 idle minutes); audio
is handed to it by file path and never leaves the machine.

AI cleanup runs on Apple Intelligence on-device (macOS 26+) or on OpenAI, Groq, or a
custom endpoint.

## Requirements

- macOS 13 Ventura or later, Apple Silicon

## License

[Apache-2.0](LICENSE) © 2026 Zikai Xiong
