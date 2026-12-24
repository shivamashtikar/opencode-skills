#!/usr/bin/env bash
# Build the tts-panel binary (needs only the Xcode command line tools).
set -euo pipefail
cd "$(dirname "$0")"
swiftc -O main.swift -o tts-panel
echo "built $(pwd)/tts-panel"
