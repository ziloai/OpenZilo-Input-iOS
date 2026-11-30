#!/usr/bin/env bash
# Builds libopenzilo for iOS and generates its Swift bindings.
#
# Output:
#   OpenZiloKit/Vendor/libopenziloFFI.xcframework        (static library + C header + module map)
#   OpenZiloKit/Sources/LibOpenZilo/libopenzilo.swift     (UniFFI Swift bindings)
#
# Requires macOS with Xcode, rustup and git. The library is built from a pinned tag and
# commit so the bindings always match the native code.
set -euo pipefail

LIBOPENZILO_VERSION="0.1.1"
LIBOPENZILO_COMMIT="40b31b65716d78aad2e7edbdbeac0222419b8412"
IOS_TARGETS=(aarch64-apple-ios aarch64-apple-ios-sim x86_64-apple-ios)

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$ROOT/build/libopenzilo"
SOURCE="$WORK/src"
VENDOR="$ROOT/OpenZiloKit/Vendor"
BINDINGS_TARGET="$ROOT/OpenZiloKit/Sources/LibOpenZilo/libopenzilo.swift"

if [[ "$(uname -s)" != "Darwin" ]]; then
    echo "error: building the iOS library requires macOS with Xcode" >&2
    exit 1
fi
for tool in git cargo rustup xcodebuild lipo; do
    command -v "$tool" >/dev/null || { echo "error: $tool is required" >&2; exit 1; }
done

mkdir -p "$WORK" "$VENDOR"
if [[ ! -d "$SOURCE/.git" ]]; then
    git clone --quiet --depth 1 --branch "v$LIBOPENZILO_VERSION" https://github.com/ziloai/libopenzilo.git "$SOURCE"
fi
actual="$(git -C "$SOURCE" rev-parse HEAD)"
if [[ "$actual" != "$LIBOPENZILO_COMMIT" ]]; then
    echo "error: libopenzilo checkout is $actual, expected $LIBOPENZILO_COMMIT (delete $WORK and retry)" >&2
    exit 1
fi

MIN_RUSTC_MINOR=98
rustc_ver="$(rustc --version | awk '{print $2}')"
rustc_major="${rustc_ver%%.*}"
rustc_rest="${rustc_ver#*.}"
rustc_minor="${rustc_rest%%.*}"
if (( rustc_major < 1 || (rustc_major == 1 && rustc_minor < MIN_RUSTC_MINOR) )); then
    echo "Updating Rust stable toolchain (found $rustc_ver, need >= 1.$MIN_RUSTC_MINOR)"
    rustup update stable --no-self-update
    rustup default stable
fi

rustup target add "${IOS_TARGETS[@]}" >/dev/null
export IPHONEOS_DEPLOYMENT_TARGET="17.0"
export CARGO_TARGET_DIR="$WORK/target"
for target in "${IOS_TARGETS[@]}"; do
    echo "Building libopenzilo for $target"
    cargo build --quiet --locked --release --lib --manifest-path "$SOURCE/Cargo.toml" --target "$target"
done

echo "Generating Swift bindings"
cargo build --quiet --locked --release --lib --manifest-path "$SOURCE/Cargo.toml"
cargo build --quiet --locked --release --features cli --bin uniffi-bindgen --manifest-path "$SOURCE/Cargo.toml"
rm -rf "$WORK/bindings"
(cd "$SOURCE" && "$CARGO_TARGET_DIR/release/uniffi-bindgen" generate \
    --library "$CARGO_TARGET_DIR/release/liblibopenzilo.dylib" \
    --language swift --out-dir "$WORK/bindings")

rm -rf "$WORK/headers" "$WORK/simulator"
mkdir -p "$WORK/headers" "$WORK/simulator"
cp "$WORK/bindings/libopenziloFFI.h" "$WORK/headers/"
cp "$WORK/bindings/libopenziloFFI.modulemap" "$WORK/headers/module.modulemap"
lipo -create \
    "$CARGO_TARGET_DIR/aarch64-apple-ios-sim/release/liblibopenzilo.a" \
    "$CARGO_TARGET_DIR/x86_64-apple-ios/release/liblibopenzilo.a" \
    -output "$WORK/simulator/liblibopenzilo.a"

rm -rf "$VENDOR/libopenziloFFI.xcframework"
xcodebuild -create-xcframework \
    -library "$CARGO_TARGET_DIR/aarch64-apple-ios/release/liblibopenzilo.a" -headers "$WORK/headers" \
    -library "$WORK/simulator/liblibopenzilo.a" -headers "$WORK/headers" \
    -output "$VENDOR/libopenziloFFI.xcframework" >/dev/null
cp "$WORK/bindings/libopenzilo.swift" "$BINDINGS_TARGET"

echo "libopenzilo $LIBOPENZILO_VERSION is ready in $VENDOR"
