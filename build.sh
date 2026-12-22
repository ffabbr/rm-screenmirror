#!/bin/bash
# Builds the reMarkable capture agent and the macOS app that embeds it.
# Usage: build.sh [debug|release]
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
# SwiftPM's default build engine links through `clang --sysroot`, which leaves
# the SDK version in LC_BUILD_VERSION at the deployment target (14.0). AppKit
# reads that field to decide which look an app was written for, so the app got
# the macOS 14 appearance on newer systems. -isysroot makes the linker record
# the real SDK.
SDK_FLAGS=(-Xswiftc -Xclang-linker -Xswiftc -isysroot
           -Xswiftc -Xclang-linker -Xswiftc "$(xcrun --show-sdk-path)")
swift build --package-path mac -c "$CONFIG" "${SDK_FLAGS[@]}"

BIN="$(swift build --package-path mac -c "$CONFIG" --show-bin-path)"
echo "==> Built $BIN/RmMirror"
