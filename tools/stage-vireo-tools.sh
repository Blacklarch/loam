#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-only
# Stages the Loam executables that Vireo ships: the Loam CLI and Bash, which go in its APK, and
# the optional tools Vireo installs as feature splits, under OUTPUT_DIR/splits/NAME. Each split
# has its executables, a split.json describing it, the license files it needs, and any data files
# under share/. Build the tools first with build-android-terminal-tools.sh,
# build-android-extra-tools.sh, build-android-git.sh and build-android-neovim.sh, using the same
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
for file in "$bash" "$tools/libloam_less_710.so" "$tools/libloam_ssh_10.6.2.so" "$tools/libloam_curl_8.23.0.so" \
    "$tools/libloam_fastfetch_2.54.0.so" "$tools/libloam_git_2.54.0.so" "$tools/git-licenses/git-COPYING.txt" "$tools/git-templates/description" \
    "$tools/libloam_nvim_0.11.6.so" "$tools/nvim-runtime/syntax/syntax.vim" "$tools/nvim-licenses/neovim-LICENSE.txt" "$tools/nvim-parsers/lua.so" \
    "$sources/openssl/LICENSE.txt" "$sources/fastfetch/LICENSE"; do
    if [ ! -f "$file" ]; then
        printf '%s\n' "Missing $file. Run the build-android-*.sh scripts first." >&2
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

curl="$out/splits/curl"
mkdir -p "$curl"
cp "$tools/libloam_curl_8.23.0.so" "$curl/"
tar -xJOf "$sources/curl-8.23.0.tar.xz" curl-8.23.0/COPYING > "$curl/curl-COPYING.txt"
cp "$sources/openssl/LICENSE.txt" "$curl/openssl-Apache.txt"
cat > "$curl/split.json" <<'JSON'
{
  "title": "curl",
  "summary": "Transfers data with URLs, over HTTP, HTTPS, FTP and more.",
  "tool": "curl",
  "version": "8.23.0",
  "notices": [
    {"name": "curl 8.23.0", "license": "curl", "files": ["curl-COPYING.txt"]},
    {"name": "OpenSSL 3.5.5", "license": "Apache-2.0", "files": ["openssl-Apache.txt"]}
  ]
}
JSON

fastfetch="$out/splits/fastfetch"
mkdir -p "$fastfetch"
cp "$tools/libloam_fastfetch_2.54.0.so" "$fastfetch/"
cp "$sources/fastfetch/LICENSE" "$fastfetch/fastfetch-LICENSE.txt"
# Fastfetch's bundled libraries carry their licenses in their source; the build includes yyjson
# and AMD's display-library headers. widecharwidth is in the public domain.
sed -n '2,20p' "$sources/fastfetch/src/3rdparty/yyjson/yyjson.h" | sed 's/^ //' > "$fastfetch/yyjson-MIT.txt"
sed -n '2,20p' "$sources/fastfetch/src/3rdparty/display-library/adl_sdk.h" | sed 's|^// \{0,1\}||' \
    > "$fastfetch/display-library-MIT.txt"
cat > "$fastfetch/split.json" <<'JSON'
{
  "title": "Fastfetch",
  "summary": "Shows information about the system, with a logo.",
  "tool": "fastfetch",
  "version": "2.54.0",
  "notices": [
    {"name": "Fastfetch 2.54.0", "license": "MIT", "files": ["fastfetch-LICENSE.txt"]},
    {"name": "yyjson 0.12.0", "license": "MIT", "files": ["yyjson-MIT.txt"]},
    {"name": "AMD Display Library SDK", "license": "MIT", "files": ["display-library-MIT.txt"]}
  ]
}
JSON

git="$out/splits/git"
mkdir -p "$git"
cp "$tools/libloam_git_2.54.0.so" "$tools"/libloam_git_2.54.0_*.so "$git/"
cp "$tools"/git-licenses/*.txt "$git/"
mkdir -p "$git/share/git-core"
cp -R "$tools/git-templates" "$git/share/git-core/templates"
tar -xJOf "$sources/curl-8.23.0.tar.xz" curl-8.23.0/COPYING > "$git/curl-COPYING.txt"
cp "$sources/openssl/LICENSE.txt" "$git/openssl-Apache.txt"
cat > "$git/split.json" <<'JSON'
{
  "title": "Git",
  "summary": "Version control: clone, commit, branch and push, over HTTPS or SSH.",
  "tool": "git",
  "version": "2.54.0",
  "env": {"GIT_TEMPLATE_DIR": "share/git-core/templates"},
  "notices": [
    {"name": "Git 2.54.0", "license": "GPL-2.0-only", "files": ["git-COPYING.txt", "git-LGPL-2.1.txt"]},
    {"name": "SHA-1 collision detection", "license": "MIT", "files": ["sha1dc-LICENSE.txt"]},
    {"name": "reftable", "license": "BSD-3-Clause", "files": ["reftable-LICENSE.txt"]},
    {"name": "curl 8.23.0", "license": "curl", "files": ["curl-COPYING.txt"]},
    {"name": "OpenSSL 3.5.5", "license": "Apache-2.0", "files": ["openssl-Apache.txt"]}
  ]
}
JSON

nvim="$out/splits/nvim"
mkdir -p "$nvim/share/nvim"
cp "$tools/libloam_nvim_0.11.6.so" "$nvim/"
cp -R "$tools/nvim-runtime" "$nvim/share/nvim/runtime"
cp "$tools"/nvim-licenses/*.txt "$nvim/"
# Android runs no code from app data, so the tree-sitter parsers go with the executables in the
# native library directory. A NAME.loamlink file holds a library's name; Vireo makes it a link.
for parser in "$tools"/nvim-parsers/*.so; do
    lang=$(basename "$parser" .so)
    cp "$parser" "$nvim/libnvim-parser-$lang.so"
    mkdir -p "$nvim/share/nvim/runtime/parser"
    printf '%s\n' "libnvim-parser-$lang.so" > "$nvim/share/nvim/runtime/parser/$lang.so.loamlink"
done
# Vireo unpacks share/ for each installed split and sets env paths relative to that copy.
cat > "$nvim/split.json" <<'JSON'
{
  "title": "Neovim",
  "summary": "A modal text editor that you can extend with Lua.",
  "tool": "nvim",
  "version": "0.11.6",
  "env": {"VIMRUNTIME": "share/nvim/runtime"},
  "notices": [
    {"name": "Neovim 0.11.6", "license": "Apache-2.0 and Vim", "files": ["neovim-LICENSE.txt"]},
    {"name": "libuv", "license": "MIT", "files": ["libuv-LICENSE.txt", "libuv-LICENSE-extra.txt"]},
    {"name": "LuaJIT", "license": "MIT", "files": ["luajit-COPYRIGHT.txt"]},
    {"name": "luv", "license": "Apache-2.0", "files": ["luv-LICENSE.txt"]},
    {"name": "lua-compat-5.3", "license": "MIT", "files": ["lua-compat-5.3-LICENSE.txt"]},
    {"name": "LPeg", "license": "MIT", "files": ["lpeg-LICENSE.txt"]},
    {"name": "tree-sitter", "license": "MIT", "files": ["tree-sitter-LICENSE.txt"]},
    {"name": "tree-sitter-c", "license": "MIT", "files": ["tree-sitter-c-LICENSE.txt"]},
    {"name": "tree-sitter-lua", "license": "MIT", "files": ["tree-sitter-lua-LICENSE.txt"]},
    {"name": "tree-sitter-markdown", "license": "MIT", "files": ["tree-sitter-markdown-LICENSE.txt"]},
    {"name": "tree-sitter-query", "license": "Apache-2.0", "files": ["tree-sitter-query-LICENSE.txt"]},
    {"name": "tree-sitter-vim", "license": "MIT", "files": ["tree-sitter-vim-LICENSE.txt"]},
    {"name": "tree-sitter-vimdoc", "license": "Apache-2.0", "files": ["tree-sitter-vimdoc-LICENSE.txt"]},
    {"name": "unibilium", "license": "LGPL-3.0-or-later", "files": ["unibilium-LICENSE.txt"]},
    {"name": "utf8proc", "license": "MIT and Unicode", "files": ["utf8proc-LICENSE.txt"]}
  ]
}
JSON
printf '%s\n' "$out"
