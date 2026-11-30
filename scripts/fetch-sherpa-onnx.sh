#!/usr/bin/env bash
# Downloads the pinned sherpa-onnx iOS runtime (sherpa-onnx with a statically linked
# ONNX Runtime) used for on-device speech recognition, and verifies its checksum.
#
# Output: OpenZiloKit/Vendor/SherpaOnnxC.xcframework
set -euo pipefail

VERSION="2.0.1"
SIZE=31577060
SHA256="fc4c665e694322ced5393aafafaae6bb3e0a7449d98d5db60bc220ac7ac4cbc9"
URL="https://github.com/k2-fsa/sherpa-onnx/releases/download/xcframework/sherpa-onnx-v${VERSION}-ios-shared-onnxruntime-static.xcframework.zip"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$ROOT/build/sherpa-onnx"
VENDOR="$ROOT/OpenZiloKit/Vendor"
ARCHIVE="$WORK/sherpa-onnx-$VERSION.zip"

mkdir -p "$WORK" "$VENDOR"
if [[ ! -f "$ARCHIVE" ]]; then
    curl --fail --location --silent --show-error --max-filesize $((SIZE + 1)) -o "$ARCHIVE.download" "$URL"
    mv "$ARCHIVE.download" "$ARCHIVE"
fi

actual_size="$(wc -c < "$ARCHIVE" | tr -d ' ')"
actual_sha="$(shasum -a 256 "$ARCHIVE" | cut -d ' ' -f 1)"
if [[ "$actual_size" != "$SIZE" || "$actual_sha" != "$SHA256" ]]; then
    rm -f "$ARCHIVE"
    echo "error: sherpa-onnx runtime checksum mismatch" >&2
    exit 1
fi

rm -rf "$WORK/extract" "$VENDOR/SherpaOnnxC.xcframework"
mkdir -p "$WORK/extract"
unzip -q "$ARCHIVE" -d "$WORK/extract"
mv "$WORK/extract/SherpaOnnxC.xcframework" "$VENDOR/SherpaOnnxC.xcframework"
echo "sherpa-onnx $VERSION is ready in $VENDOR"
