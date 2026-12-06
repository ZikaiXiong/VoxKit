#!/bin/bash
# Run VoxKit's pure-logic unit tests with the Command Line Tools `swiftc`.
#
# The project builds with swiftc directly (see build.sh) because this setup has
# no full Xcode, so SwiftPM / `swift test` can't compile a package manifest.
# This harness compiles the dependency-free audio-support sources together with
# a small assertion runner and executes it.
#
# (With full Xcode you can instead run the mirrored XCTest suite via `swift test`.)
set -euo pipefail
cd "$(dirname "$0")/.."

echo "▸ Checking translation coverage…"
python3 scripts/check-translations.py

ARCH="$(uname -m)"
mkdir -p .build
echo "▸ Building standalone test harness (${ARCH})…"
swiftc -swift-version 5 -target "${ARCH}-apple-macos13.0" \
  Tests/Standalone/main.swift \
  Sources/VoxKit/AudioSupport.swift \
  Sources/VoxKit/AudioDeviceManager.swift \
  Sources/VoxKit/TTSChunker.swift \
  Sources/VoxKit/LanguageDetect.swift \
  Sources/VoxKit/Keychain.swift \
  Sources/VoxKit/AudioChunker.swift \
  Sources/VoxKit/Learner.swift \
  Sources/VoxKit/CloudTranscriber.swift \
  Sources/VoxKit/Parallel.swift \
  Sources/VoxKit/LocalWhisper.swift \
  Sources/VoxKit/Models.swift \
  Sources/VoxKit/Meeting.swift \
  Sources/VoxKit/L10n.swift \
  Sources/VoxKit/Translations.swift \
  Sources/VoxKit/Providers.swift \
  -o .build/voxkit-tests

echo "▸ Running…"
echo
.build/voxkit-tests
