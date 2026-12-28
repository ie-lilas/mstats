#!/bin/sh
set -eu

# Xcode's GUI inherits a smaller PATH than an interactive login shell.
export PATH="${RUST_TOOLCHAIN_BIN:-$HOME/.cargo/bin}:$HOME/.rustup/toolchains/stable-aarch64-apple-darwin/bin:/opt/homebrew/bin:$PATH"
export CARGO_HOME="$OBJROOT/mstats-cargo"
export MACOSX_DEPLOYMENT_TARGET=12.0
cd "$SRCROOT/Backend"

profile=debug
cargo_profile=dev
if [ "$CONFIGURATION" = Release ]; then
    profile=release
    cargo_profile=release
fi

build_library() {
    feature=$1
    library=$2
    rust_target="$PROJECT_TEMP_DIR/rust-$feature"
    cargo build --offline --locked --no-default-features --features "$feature" \
        --profile "$cargo_profile" --target-dir "$rust_target"
    cp "$rust_target/$profile/libmstats_core.a" "$BUILT_PRODUCTS_DIR/$library"
}

build_library monitor libmstats_core.a
build_library fan-helper libmstats_fans.a
