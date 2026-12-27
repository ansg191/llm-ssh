#!/bin/bash
# Builds libtern_ssh.a for the platform and architectures that Xcode is building.
# The "Build tern-ssh" phase of the llm-ssh target runs it before compiling Swift.
set -euo pipefail

# rustup and cargo read rust-toolchain.toml and .cargo/config.toml from the working directory.
cd "$(dirname "$0")"

# Xcode started from the Dock only has the system PATH, so name the places rustup installs to.
# Xcode's own entries have to go: its toolchain's cc, unlike /usr/bin/cc, finds no macOS SDK by itself.
export PATH="$HOME/.cargo/bin:/opt/homebrew/opt/rustup/bin:/usr/local/opt/rustup/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
# SDKROOT names the iOS SDK, but build scripts and proc macros run on the Mac. rustc and the cc crate
# find the iOS SDK without it.
unset SDKROOT TOOLCHAINS

if ! command -v cargo >/dev/null; then
  echo "error: Tern's SSH library needs Rust. Install rustup from https://rustup.rs; it fetches the rest by itself." >&2
  exit 1
fi

if [ "$CONFIGURATION" = Debug ]; then
  profile=dev dir=debug
else
  profile=release dir=release
  # Panic messages name source files. Leave the home folder, and so the user name, out of the app.
  export CARGO_ENCODED_RUSTFLAGS="--remap-path-prefix=$HOME=~"
fi

libs=()
for arch in $ARCHS; do
  case "$PLATFORM_NAME-$arch" in
    iphoneos-arm64) target=aarch64-apple-ios ;;
    iphonesimulator-arm64) target=aarch64-apple-ios-sim ;;
    macosx-arm64) target=aarch64-apple-darwin ;;
    *) echo "error: tern-ssh has no Rust target for $PLATFORM_NAME $arch" >&2; exit 1 ;;
  esac
  # Only the static library: with the rlib in the same build, cargo skips LTO without a word.
  cargo rustc --locked --lib --crate-type staticlib --profile "$profile" --target "$target" --target-dir "$PWD/target"
  libs+=("$PWD/target/$target/$dir/libtern_ssh.a")
done

out="$SCRIPT_OUTPUT_FILE_0"
mkdir -p "$(dirname "$out")"
if [ "${#libs[@]}" -gt 1 ]; then
  lipo -create "${libs[@]}" -output "$out"
elif ! cmp -s "${libs[0]}" "$out"; then
  # An unchanged library stays as it is, so Xcode doesn't link the app again.
  cp "${libs[0]}" "$out"
fi
