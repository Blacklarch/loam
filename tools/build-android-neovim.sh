#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-only
# Builds Neovim 0.11.6 for Android ARM64 from a clean v0.11.6 checkout in SOURCES_DIR/neovim:
# target/android-extra-tools/libloam_nvim_0.11.6.so, its runtime files in nvim-runtime, its
# tree-sitter parsers in nvim-parsers and license files in nvim-licenses. Neovim generates code
# with Lua while it builds, so a host build provides the generators. Needs CMake 3.16 or newer (set CMAKE to use another
# executable), a host C compiler, GNU Make, and network access for Neovim's pinned dependencies,
# which its build checks against their SHA-256.
set -eu

if [ "$#" -ne 1 ]; then
    printf '%s\n' "Usage: sh tools/build-android-neovim.sh SOURCES_DIR" >&2
    exit 2
fi
: "${ANDROID_NDK_HOME:?Set ANDROID_NDK_HOME to your Android NDK}"
case "$(uname -s)" in
    Darwin) host=darwin-x86_64 ;;
    Linux) host=linux-x86_64 ;;
    *) printf '%s\n' "This script supports macOS and Linux." >&2; exit 2 ;;
esac
root=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
sources=$(CDPATH= cd -- "$1" && pwd)
cmake=${CMAKE:-cmake}
jobs=${LOAM_BUILD_JOBS:-4}
version=0.11.6
commit=e8b87a554f2b500dd39463cabdcffc10261f1cef
if [ "$(git -C "$sources/neovim" rev-parse HEAD)" != "$commit" ] || ! git -C "$sources/neovim" diff --quiet HEAD; then
    printf '%s\n' "Use a clean Neovim v$version checkout ($commit) in $sources/neovim." >&2
    exit 2
fi
ndk="$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/$host/bin"
out="$root/target/android-extra-tools"
mkdir -p "$out"
stage=$(mktemp -d "$root/target/neovim-stage.XXXXXX")
trap 'rm -rf -- "$stage"' EXIT

git -C "$sources/neovim" archive --prefix=src/ HEAD | tar -x -C "$stage"
# patch, not git apply: the stage sits inside this repository, where git apply would skip the files.
(cd "$stage/src" && patch -p1 --batch < "$root/tools/patches/neovim-android.patch")

# Host build: only the code generators, nlua0 and nvim itself, which the Android build runs.
"$cmake" -S "$stage/src/cmake.deps" -B "$stage/host-deps" -D CMAKE_BUILD_TYPE=Release
"$cmake" --build "$stage/host-deps" -j "$jobs"
"$cmake" -S "$stage/src" -B "$stage/host" -D CMAKE_BUILD_TYPE=Release -D DEPS_PREFIX="$stage/host-deps/usr"
"$cmake" --build "$stage/host" -j "$jobs" --target nlua0 nvim_bin
nlua0=$(find "$stage/host/lib" -name 'libnlua0.*' | head -n 1)
host_nvim="$stage/host/bin/nvim"
luajit="$stage/host-deps/usr/bin/luajit"

# Android build. The NDK's toolchain finds libraries only under its find root, so the
# dependencies' prefix is added to it. Map build directories to fixed /loam names, so the binary
# does not record this machine's paths or username.
maps="-ffile-prefix-map=$stage=/loam/build -ffile-prefix-map=$sources=/loam/src -ffile-prefix-map=$ANDROID_NDK_HOME=/loam/ndk"
export CFLAGS="$maps"
export LOAM_ANDROID_CC="$ndk/aarch64-linux-android31-clang $maps"
toolchain="-D CMAKE_TOOLCHAIN_FILE=$ANDROID_NDK_HOME/build/cmake/android.toolchain.cmake -D ANDROID_ABI=arm64-v8a -D ANDROID_PLATFORM=android-31"
# shellcheck disable=SC2086
"$cmake" -S "$stage/src/cmake.deps" -B "$stage/android-deps" $toolchain -D CMAKE_BUILD_TYPE=Release \
    -D USE_BUNDLED_GETTEXT=OFF -D USE_BUNDLED_LIBICONV=OFF
"$cmake" --build "$stage/android-deps" -j "$jobs"
# shellcheck disable=SC2086
"$cmake" -S "$stage/src" -B "$stage/android" $toolchain -D CMAKE_BUILD_TYPE=Release \
    -D CMAKE_INSTALL_PREFIX=/loam/nvim -D DEPS_PREFIX="$stage/android-deps/usr" \
    -D CMAKE_FIND_ROOT_PATH="$stage/android-deps/usr" \
    -D ENABLE_TRANSLATIONS=OFF -D ENABLE_LIBINTL=OFF -D LUA_PRG="$luajit" -D LUA_GEN_PRG="$luajit" \
    -D LOAM_NLUA0_HOST="$nlua0" -D LOAM_NVIM_HOST="$host_nvim" \
    -D CMAKE_EXE_LINKER_FLAGS="-Wl,-z,max-page-size=16384"
"$cmake" --build "$stage/android" -j "$jobs"
DESTDIR="$stage/install" "$cmake" --install "$stage/android"

installed="$stage/install/loam/nvim"
"$ndk/llvm-strip" "$installed/bin/nvim" "$installed"/lib/nvim/parser/*.so
for binary in "$installed/bin/nvim" "$installed"/lib/nvim/parser/*.so; do
    for leak in "$stage" "$sources" "$ANDROID_NDK_HOME" "$HOME" "$(id -un)"; do
        if LC_ALL=C grep -q -F -- "$leak" "$binary"; then
            printf '%s\n' "$binary still contains $leak:" >&2
            LC_ALL=C strings "$binary" | grep -F -- "$leak" | head -n 5 >&2
            exit 1
        fi
    done
done
cp "$installed/bin/nvim" "$out/libloam_nvim_$version.so"
rm -rf "$out/nvim-runtime" "$out/nvim-licenses" "$out/nvim-parsers"
cp -R "$installed/share/nvim/runtime" "$out/nvim-runtime"
# The tree-sitter parsers Neovim bundles, which its Lua, help and Markdown support load.
mkdir -p "$out/nvim-parsers"
cp "$installed"/lib/nvim/parser/*.so "$out/nvim-parsers/"

# License notices for Neovim and the libraries it links statically.
licenses="$out/nvim-licenses"
mkdir -p "$licenses"
cp "$stage/src/LICENSE.txt" "$licenses/neovim-LICENSE.txt"
deps="$stage/android-deps/build/src"
cp "$deps/libuv/LICENSE" "$licenses/libuv-LICENSE.txt"
cp "$deps/libuv/LICENSE-extra" "$licenses/libuv-LICENSE-extra.txt"
cp "$deps/luajit/COPYRIGHT" "$licenses/luajit-COPYRIGHT.txt"
cp "$deps/luv/LICENSE.txt" "$licenses/luv-LICENSE.txt"
cp "$deps/lua_compat53/LICENSE" "$licenses/lua-compat-5.3-LICENSE.txt"
cp "$deps/treesitter/LICENSE" "$licenses/tree-sitter-LICENSE.txt"
cp "$deps/unibilium/LICENSE" "$licenses/unibilium-LICENSE.txt"
cp "$deps/utf8proc/LICENSE.md" "$licenses/utf8proc-LICENSE.txt"
for lang in c lua markdown query vim vimdoc; do
    license=$(find "$deps/treesitter_$lang" -maxdepth 1 -name 'LICENSE*' | head -n 1)
    if [ -z "$license" ]; then
        printf '%s\n' "No license file for the $lang parser." >&2
        exit 1
    fi
    cp "$license" "$licenses/tree-sitter-$lang-LICENSE.txt"
done
# LPeg's license is only in its manual.
sed -n '/Copyright &copy;/,/SOFTWARE\./p' "$deps/lpeg/lpeg.html" | sed -e 's/<[^>]*>//g' -e 's/&copy;/(c)/' \
    > "$licenses/lpeg-LICENSE.txt"
printf '%s\n' "$out/libloam_nvim_$version.so"
