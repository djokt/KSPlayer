#!/usr/bin/env bash
#
# build_libdovi.sh
#
# Builds libdovi (the C API of the `dolby_vision` Rust crate from dovi_tool)
# from source and packages it as an .xcframework that KSPlayer can link
# against to parse Dolby Vision RPU metadata.
#
# Output: Frameworks/libdovi.xcframework
#
# Requirements:
#   - Xcode + command line tools (xcodebuild, lipo)
#   - Rust toolchain (rustup) with the `cargo-c` subcommand
#       rustup target add aarch64-apple-ios aarch64-apple-ios-sim x86_64-apple-ios \
#                          aarch64-apple-darwin x86_64-apple-darwin
#       cargo install cargo-c
#   - For tvOS / visionOS slices a nightly toolchain with `-Z build-std`
#     is used automatically when available (those Apple targets are tier 3).
#
# Usage:
#   ./Scripts/build_libdovi.sh [libdovi-version]
#
# After it finishes, simply build KSPlayer normally — Package.swift detects
# the generated xcframework and links it in automatically.

set -euo pipefail

DOVI_VERSION="${1:-3.3.2}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
BUILD_DIR="$ROOT_DIR/.build/libdovi"
SRC_DIR="$BUILD_DIR/dovi_tool"
OUT_DIR="$BUILD_DIR/out"
FRAMEWORK_DIR="$ROOT_DIR/Frameworks"
XCFRAMEWORK="$FRAMEWORK_DIR/libdovi.xcframework"

CRATE="dolby_vision"
LIB_NAME="libdovi.a"

echo "==> Building libdovi $DOVI_VERSION"

if ! command -v cargo >/dev/null 2>&1; then
    echo "error: cargo (Rust) not found. Install from https://rustup.rs" >&2
    exit 1
fi
if ! cargo capi --version >/dev/null 2>&1 && ! cargo cbuild --help >/dev/null 2>&1; then
    echo "error: cargo-c not found. Run: cargo install cargo-c" >&2
    exit 1
fi

rm -rf "$BUILD_DIR"
mkdir -p "$BUILD_DIR" "$OUT_DIR"

# Fetch the dovi_tool sources pinned to the requested libdovi tag.
echo "==> Fetching dovi_tool (libdovi-$DOVI_VERSION)"
git clone --depth 1 --branch "libdovi-$DOVI_VERSION" \
    https://github.com/quietvoid/dovi_tool.git "$SRC_DIR"

# Build one Rust target and install the C API (static lib + cbindgen header)
# into $OUT_DIR/<triple>.
build_target() {
    local triple="$1"
    local extra="${2:-}"
    echo "==> cargo cinstall --target $triple $extra"
    (
        cd "$SRC_DIR/$CRATE"
        # shellcheck disable=SC2086
        cargo cinstall \
            --release \
            --package "$CRATE" \
            --features capi \
            --library-type staticlib \
            --target "$triple" \
            --prefix="/" \
            --libdir=lib \
            --destdir="$OUT_DIR/$triple" \
            $extra
    )
}

# lipo the static libs of several triples into one fat library.
make_fat() {
    local dest="$1"; shift
    mkdir -p "$(dirname "$dest")"
    local libs=()
    for triple in "$@"; do
        local lib="$OUT_DIR/$triple/lib/$LIB_NAME"
        [ -f "$lib" ] && libs+=("$lib")
    done
    if [ "${#libs[@]}" -eq 0 ]; then
        return 1
    elif [ "${#libs[@]}" -eq 1 ]; then
        cp "${libs[0]}" "$dest"
    else
        lipo -create "${libs[@]}" -output "$dest"
    fi
}

# --- Stable (tier 2) Apple targets ---------------------------------------
build_target aarch64-apple-ios
build_target aarch64-apple-ios-sim
build_target x86_64-apple-ios
build_target aarch64-apple-darwin
build_target x86_64-apple-darwin

# --- tvOS / visionOS (tier 3, need nightly + build-std) ------------------
NIGHTLY_OK=0
if rustup toolchain list 2>/dev/null | grep -q nightly; then
    NIGHTLY_OK=1
else
    echo "warning: no nightly toolchain found — tvOS/visionOS slices skipped."
    echo "         Install with: rustup toolchain install nightly"
    echo "                       rustup component add rust-src --toolchain nightly"
fi
if [ "$NIGHTLY_OK" -eq 1 ]; then
    export RUSTUP_TOOLCHAIN=nightly
    BUILD_STD="-Zbuild-std=std,panic_abort"
    build_target aarch64-apple-tvos        "$BUILD_STD" || true
    build_target aarch64-apple-tvos-sim    "$BUILD_STD" || true
    build_target x86_64-apple-tvos         "$BUILD_STD" || true
    build_target aarch64-apple-visionos    "$BUILD_STD" || true
    build_target aarch64-apple-visionos-sim "$BUILD_STD" || true
    unset RUSTUP_TOOLCHAIN
fi

# --- Assemble per-platform fat libraries + headers -----------------------
SLICE_DIR="$BUILD_DIR/slices"
rm -rf "$SLICE_DIR"

# The cbindgen header is identical for every target.
HEADER_SRC="$(find "$OUT_DIR" -path '*/include/libdovi/rpu_parser.h' | head -1)"
if [ -z "$HEADER_SRC" ]; then
    echo "error: libdovi header not produced by cargo-c build" >&2
    exit 1
fi

# Lay out Headers/ with an explicit module map so SwiftPM can import it.
prepare_headers() {
    local dir="$1"
    mkdir -p "$dir/libdovi"
    cp "$HEADER_SRC" "$dir/libdovi/rpu_parser.h"
    cat > "$dir/module.modulemap" <<'EOF'
module libdovi {
    header "libdovi/rpu_parser.h"
    export *
}
EOF
}

XCODEBUILD_ARGS=()
add_slice() {
    local name="$1"; shift
    local dir="$SLICE_DIR/$name"
    if make_fat "$dir/$LIB_NAME" "$@"; then
        prepare_headers "$dir/Headers"
        XCODEBUILD_ARGS+=(-library "$dir/$LIB_NAME" -headers "$dir/Headers")
        echo "    + slice: $name"
    fi
}

add_slice ios-arm64                aarch64-apple-ios
add_slice ios-sim                  aarch64-apple-ios-sim x86_64-apple-ios
add_slice macos                    aarch64-apple-darwin x86_64-apple-darwin
add_slice tvos-arm64               aarch64-apple-tvos
add_slice tvos-sim                 aarch64-apple-tvos-sim x86_64-apple-tvos
add_slice xros-arm64               aarch64-apple-visionos
add_slice xros-sim                 aarch64-apple-visionos-sim

# --- Create the xcframework ----------------------------------------------
mkdir -p "$FRAMEWORK_DIR"
rm -rf "$XCFRAMEWORK"
echo "==> Creating $XCFRAMEWORK"
xcodebuild -create-xcframework "${XCODEBUILD_ARGS[@]}" -output "$XCFRAMEWORK"

echo ""
echo "Done. libdovi.xcframework is ready — build KSPlayer as usual."
