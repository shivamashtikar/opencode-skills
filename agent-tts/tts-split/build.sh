#!/usr/bin/env bash
# Build the tts-split binary (needs only the Xcode command line tools).
set -euo pipefail
cd "$(dirname "$0")"
swiftc -O main.swift -o tts-split
echo "built $(pwd)/tts-split"
