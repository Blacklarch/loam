#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-only
# Builds Git 2.54.0 for Android ARM64 with its HTTPS helper, from a clean v2.54.0 checkout:
# target/android-extra-tools/libloam_git_2.54.0.so and libloam_git_2.54.0_git-remote-https.so, with
# Git's license files in git-licenses and its repository templates in git-templates.
# Git's HTTPS helper links the static libcurl and OpenSSL from build-android-extra-tools.sh, so run
# that first. The build works on a copy, so the checkout stays clean.
set -eu

if [ "$#" -ne 1 ]; then
    printf '%s\n' "Usage: sh tools/build-android-git.sh GIT_SOURCE" >&2
    exit 2
fi
: "${ANDROID_NDK_HOME:?Set ANDROID_NDK_HOME to your Android NDK}"
case "$(uname -s)" in
    Darwin) host=darwin-x86_64 ;;
    Linux) host=linux-x86_64 ;;
    *) printf '%s\n' "This script supports macOS and Linux." >&2; exit 2 ;;
esac
root=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
git_source=$(CDPATH= cd -- "$1" && pwd)
git_commit=94f057755b7941b321fd11fec1b2e3ca5313a4e0
if [ "$(git -C "$git_source" rev-parse HEAD)" != "$git_commit" ] || ! git -C "$git_source" diff --quiet HEAD; then
    printf '%s\n' "Use a clean Git v2.54.0 checkout ($git_commit)." >&2
    exit 2
fi
out="$root/target/android-extra-tools"
deps="$out/deps"
if [ ! -f "$deps/lib/libcurl.a" ]; then
    printf '%s\n' "Run tools/build-android-extra-tools.sh first." >&2
    exit 2
fi
ndk="$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/$host/bin"
stage=$(mktemp -d "$root/target/git-stage.XXXXXX")
trap 'rm -rf -- "$stage"' EXIT
git -C "$git_source" archive HEAD | tar -x -C "$stage"
# Git's Makefile reads its version from the checkout, which the copy does not have.
printf '%s\n' 2.54.0 > "$stage/version"

# Build recipes use a host shell. Bionic's passwd entries have a null pw_gecos, which Git would
# read when no user.name is set.
make -C "$stage" -j "${LOAM_BUILD_JOBS:-4}" git git-remote-http \
    uname_S=Linux CC="$ndk/aarch64-linux-android31-clang" AR="$ndk/llvm-ar" \
    CURLDIR="$deps" CURL_CONFIG="$deps/bin/curl-config" CURL_LDFLAGS="-L$deps/lib -lcurl -lssl -lcrypto -lz" \
    CC_LD_DYNPATH=-L NO_OPENSSL=YesPlease NO_GETTEXT=YesPlease NO_ICONV=YesPlease \
    NO_EXPAT=YesPlease NO_PERL=YesPlease NO_PYTHON=YesPlease NO_TCLTK=YesPlease NO_PTHREADS=YesPlease \
    HAVE_SYNC_FILE_RANGE= HAVE_PLATFORM_PROCINFO= NO_STRLCPY= \
    NO_GECOS_IN_PWENT=YesPlease \
    DEFAULT_HELP_FORMAT=man SHELL_PATH=/bin/sh 'SHELL_PATH_CQ="/system/bin/sh"' \
    prefix=/loam/git CFLAGS="-O2 -g0 -fPIE -ffile-prefix-map=$stage=/loam/src/git -ffile-prefix-map=$ANDROID_NDK_HOME=/loam/ndk" \
    LDFLAGS="-pie -Wl,-z,max-page-size=16384"

for leak in "$stage" "$git_source" "$ANDROID_NDK_HOME" "$HOME" "$(id -un)"; do
    for binary in git git-remote-http; do
        if LC_ALL=C grep -q -F -- "$leak" "$stage/$binary"; then
            printf '%s\n' "Git's $binary still contains $leak." >&2
            exit 1
        fi
    done
done
cp "$stage/git" "$out/libloam_git_2.54.0.so"
# Git starts this helper by name for https:// remotes; Loam links it as git-remote-https.
cp "$stage/git-remote-http" "$out/libloam_git_2.54.0_git-remote-https.so"
rm -rf "$out/git-licenses"
mkdir -p "$out/git-licenses"
cp "$stage/COPYING" "$out/git-licenses/git-COPYING.txt"
cp "$stage/LGPL-2.1" "$out/git-licenses/git-LGPL-2.1.txt"
cp "$stage/sha1dc/LICENSE.txt" "$out/git-licenses/sha1dc-LICENSE.txt"
cp "$stage/reftable/LICENSE" "$out/git-licenses/reftable-LICENSE.txt"
# The default templates for new repositories, without the sample hooks, whose #!/bin/sh does not
# exist on Android. Vireo ships them as data and sets GIT_TEMPLATE_DIR.
rm -rf "$out/git-templates"
mkdir -p "$out/git-templates/info"
cp "$stage/templates/description" "$out/git-templates/description"
cp "$stage/templates/info/exclude" "$out/git-templates/info/exclude"
printf '%s\n' "$out/libloam_git_2.54.0.so"
