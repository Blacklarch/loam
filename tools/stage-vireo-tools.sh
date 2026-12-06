#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-only
# Stages the Loam executables that Vireo ships: the Loam CLI and Bash, which go in its APK, and
# the optional tools Vireo installs as feature splits, under OUTPUT_DIR/splits/NAME. Each split
# has its executables, a split.json describing it, and the license files it needs. Build the tools
# first with build-android-terminal-tools.sh and build-android-extra-tools.sh, using the same
# SOURCES_DIR, which the license files come from. Point Vireo's LOAM_TOOLS at OUTPUT_DIR.
set -eu

if [ "$#" -ne 2 ]; then
    printf '%s\n' "Usage: sh tools/stage-vireo-tools.sh OUTPUT_DIR SOURCES_DIR" >&2
    exit 2
fi
: "${ANDROID_NDK_HOME:?Set ANDROID_NDK_HOME to your Android NDK}"
case "$(uname -s)" in
    Darwin) host=darwin-x86_64 ;;
    Linux) host=linux-x86_64 ;;
    *) printf '%s\n' "This script supports macOS and Linux." >&2; exit 2 ;;
esac
root=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
sources=$(CDPATH= cd -- "$2" && pwd)
tools="$root/target/android-extra-tools"
bash="$tools/libloam_bash_5.3.20.so"
for file in "$bash" "$tools/libloam_less_710.so" "$tools/libloam_ssh_10.6.2.so" "$sources/openssl/LICENSE.txt"; do
    if [ ! -f "$file" ]; then
        printf '%s\n' "Missing $file. Run build-android-terminal-tools.sh and build-android-extra-tools.sh first." >&2
        exit 2
    fi
done
export CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER="$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/$host/bin/aarch64-linux-android31-clang"
export CARGO_TARGET_DIR="$root/target"
(cd "$root" && cargo build --locked --target aarch64-linux-android --release)

mkdir -p "$1"
out=$(CDPATH= cd -- "$1" && pwd)
rm -rf -- "$out"/libloam_*.so "$out/splits"
cp "$root/target/aarch64-linux-android/release/loam" "$out/libloam_cli.so"
cp "$bash" "$out/"

# The build scripts verified these archives before building from them.
license() { # ARCHIVE PATH OUTPUT
    tar -xzOf "$sources/$1" "$2" > "$3"
}

less="$out/splits/less"
mkdir -p "$less"
cp "$tools/libloam_less_710.so" "$less/"
license less-710.tar.gz less-710/LICENSE "$less/less-LICENSE.txt"
license less-710.tar.gz less-710/COPYING "$less/less-COPYING.txt"
license ncurses-6.6.tar.gz ncurses-6.6/COPYING "$less/ncurses-X11.txt"
cat > "$less/split.json" <<'JSON'
{
  "title": "less",
  "summary": "A pager for reading long output and files one screen at a time.",
  "tool": "less",
  "version": "710",
  "notices": [
    {"name": "less 710", "license": "GPL-3.0-or-later or the Less License", "files": ["less-LICENSE.txt", "less-COPYING.txt"]},
    {"name": "ncurses", "license": "X11", "files": ["ncurses-X11.txt"]}
  ]
}
JSON

ssh="$out/splits/ssh"
mkdir -p "$ssh"
cp "$tools"/libloam_ssh_10.6.2.so "$tools"/libloam_ssh_10.6.2_*.so "$ssh/"
license openssh-10.6p2.tar.gz openssh-10.6p2/LICENCE "$ssh/openssh-LICENCE.txt"
cp "$sources/openssl/LICENSE.txt" "$ssh/openssl-Apache.txt"
cat > "$ssh/split.json" <<'JSON'
{
  "title": "OpenSSH",
  "summary": "The OpenSSH client: ssh, scp, sftp, ssh-keygen, ssh-agent and ssh-add.",
  "tool": "ssh",
  "version": "10.6.2",
  "notices": [
    {"name": "OpenSSH 10.6p2", "license": "BSD-style", "files": ["openssh-LICENCE.txt"]},
    {"name": "OpenSSL 3.5.5", "license": "Apache-2.0", "files": ["openssl-Apache.txt"]}
  ]
}
JSON
printf '%s\n' "$out"
