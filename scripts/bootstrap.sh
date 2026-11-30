#!/usr/bin/env bash
# Prepares native dependencies and generates OpenZilo.xcodeproj.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

"$ROOT/scripts/build-libopenzilo.sh"
"$ROOT/scripts/fetch-sherpa-onnx.sh"

if ! command -v xcodegen >/dev/null; then
    echo "error: XcodeGen is required (brew install xcodegen)" >&2
    exit 1
fi
(cd "$ROOT" && xcodegen generate --quiet)
echo "Open $ROOT/OpenZilo.xcodeproj in Xcode"
