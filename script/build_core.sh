#!/usr/bin/env bash
# Builds the Rust playback core as a static library. Run by Xcode before
# compiling Swift; Debug uses Cargo's dev profile, Release the release one.
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR/core"
# Xcode runs scripts without the login shell's PATH.
export PATH="$HOME/.local/share/mise/shims:/opt/homebrew/bin:$HOME/.cargo/bin:$PATH"
# Xcode exports SDK settings that confuse cc-rs when building C dependencies.
unset SDKROOT MACOSX_DEPLOYMENT_TARGET_SETTING_NAME
export MACOSX_DEPLOYMENT_TARGET=15.0
if [[ "${CONFIGURATION:-Debug}" == "Release" ]]; then
    PROFILE_DIR="release"
    CARGO_FLAGS=(--release)
else
    PROFILE_DIR="debug"
    CARGO_FLAGS=()
fi

LIB_PATH="$ROOT_DIR/core/target/$PROFILE_DIR/libnanyin_core.a"
STAMP_PATH="$ROOT_DIR/core/target/$PROFILE_DIR/.nanyin_core.inputs"
compute_fingerprint() {
    {
        [[ -f "$ROOT_DIR/mise.toml" ]] && stat -f '%N %m %z' "$ROOT_DIR/mise.toml"
        find Cargo.toml Cargo.lock .cargo/config.toml include src -type f 2>/dev/null \
            | LC_ALL=C sort \
            | xargs stat -f '%N %m %z' 2>/dev/null
    } | shasum -a 256 | awk '{print $1}'
}
CURRENT_FP="$(compute_fingerprint)"
if [[ -f "$LIB_PATH" && -f "$STAMP_PATH" && "$(cat "$STAMP_PATH")" == "$CURRENT_FP" ]]; then
    exit 0
fi

mise exec -- cargo build "${CARGO_FLAGS[@]}"
printf '%s\n' "$CURRENT_FP" > "$STAMP_PATH"
