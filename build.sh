#!/bin/bash
# Builds the reMarkable capture agent and the macOS app that embeds it.
set -euo pipefail

cd "$(dirname "$0")"
export PATH="/opt/homebrew/bin:$PATH"

CONFIG="${1:-debug}"

echo "==> Cross-compiling agent for the reMarkable (linux/arm/v7)"
mkdir -p build
GOOS=linux GOARCH=arm GOARM=7 CGO_ENABLED=0 \
    go build -C agent -trimpath -ldflags="-s -w" -o ../build/rm-agent .
file build/rm-agent | sed 's/^/    /'

echo "==> Embedding agent into the app bundle resources"
mkdir -p mac/Sources/RmMirror/Resources
cp build/rm-agent mac/Sources/RmMirror/Resources/rm-agent

echo "==> Building macOS app ($CONFIG)"
swift build --package-path mac -c "$CONFIG"

BIN="$(swift build --package-path mac -c "$CONFIG" --show-bin-path)"
echo "==> Built $BIN/RmMirror"
