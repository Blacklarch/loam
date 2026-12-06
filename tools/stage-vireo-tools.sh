#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-only
# Stages the Loam executables that Vireo ships in its APK: the Loam CLI and Bash. Build Bash
# first with build-android-terminal-tools.sh. Point Vireo's LOAM_TOOLS at OUTPUT_DIR.
set -eu

if [ "$#" -ne 1 ]; then
    printf '%s\n' "Usage: sh tools/stage-vireo-tools.sh OUTPUT_DIR" >&2
    exit 2
fi
: "${ANDROID_NDK_HOME:?Set ANDROID_NDK_HOME to your Android NDK}"
case "$(uname -s)" in
    Darwin) host=darwin-x86_64 ;;
    Linux) host=linux-x86_64 ;;
    *) printf '%s\n' "This script supports macOS and Linux." >&2; exit 2 ;;
esac
root=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
bash="$root/target/android-extra-tools/libloam_bash_5.3.20.so"
if [ ! -f "$bash" ]; then
    printf '%s\n' "Run tools/build-android-terminal-tools.sh first." >&2
    exit 2
fi
export CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER="$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/$host/bin/aarch64-linux-android31-clang"
export CARGO_TARGET_DIR="$root/target"
(cd "$root" && cargo build --locked --target aarch64-linux-android --release)

mkdir -p "$1"
out=$(CDPATH= cd -- "$1" && pwd)
rm -f -- "$out"/libloam_*.so
cp "$root/target/aarch64-linux-android/release/loam" "$out/libloam_cli.so"
cp "$bash" "$out/"
printf '%s\n' "$out"
