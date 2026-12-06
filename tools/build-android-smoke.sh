#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-only
set -eu

if [ "$#" -lt 1 ] || [ "$#" -gt 3 ]; then
    printf '%s\n' "Usage: sh tools/build-android-smoke.sh PATH_TO_GIT_V2_54_0 [EXTRA_TOOLS_DIR [NEOVIM_DIR]]" >&2
    exit 2
fi

root=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
git_source=$(CDPATH= cd -- "$1" && pwd)
extra_tools=
if [ "$#" -ge 2 ]; then
    extra_tools=$(CDPATH= cd -- "$2" && pwd)
fi
neovim=
if [ "$#" -eq 3 ]; then
    neovim=$(CDPATH= cd -- "$3" && pwd)
fi
git_commit=94f057755b7941b321fd11fec1b2e3ca5313a4e0
if [ "$(git -C "$git_source" rev-parse HEAD)" != "$git_commit" ] ||
   ! git -C "$git_source" diff --quiet HEAD; then
    printf '%s\n' "Use a clean Git v2.54.0 checkout ($git_commit)." >&2
    exit 2
fi

: "${ANDROID_HOME:?Set ANDROID_HOME to your Android SDK}"
: "${ANDROID_NDK_HOME:?Set ANDROID_NDK_HOME to your Android NDK}"
: "${JAVA_HOME:?Set JAVA_HOME to your JDK}"
case "$(uname -s)" in
    Darwin) host=darwin-x86_64 ;;
    Linux) host=linux-x86_64 ;;
    *) printf '%s\n' "This script supports macOS and Linux." >&2; exit 2 ;;
esac
ndk="$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/$host/bin"
build_tools="$ANDROID_HOME/build-tools/36.0.0"
android_jar="$ANDROID_HOME/platforms/android-36/android.jar"
out="$root/target/android-smoke"
mkdir -p "$out"
stage=$(mktemp -d "$out/stage.XXXXXX")
trap 'rm -rf -- "$stage"' EXIT

export CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER="$ndk/aarch64-linux-android31-clang"
export CARGO_TARGET_DIR="$root/target"
cd "$root"
cargo build --locked --target aarch64-linux-android --release

# With the extra tools' static libcurl and OpenSSL, Git also builds its HTTPS helper. Otherwise this
# Git build covers local repository operations. Build recipes use a host shell. Bionic's passwd
# entries have a null pw_gecos, which Git would read when no user.name is set.
git_targets=git
curl_options=NO_CURL=YesPlease
curl_ldflags=
curl_config=false
if [ -n "$extra_tools" ]; then
    git_targets="git git-remote-http"
    curl_options="CURLDIR=$extra_tools/deps"
    curl_config="$extra_tools/deps/bin/curl-config"
    curl_ldflags="-L$extra_tools/deps/lib -lcurl -lssl -lcrypto -lz"
fi
make -C "$git_source" -j "${LOAM_BUILD_JOBS:-4}" $git_targets \
    uname_S=Linux CC="$CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER" AR="$ndk/llvm-ar" \
    "$curl_options" CURL_LDFLAGS="$curl_ldflags" CURL_CONFIG="$curl_config" CC_LD_DYNPATH=-L \
    NO_OPENSSL=YesPlease NO_GETTEXT=YesPlease NO_ICONV=YesPlease \
    NO_EXPAT=YesPlease NO_PERL=YesPlease NO_PYTHON=YesPlease NO_TCLTK=YesPlease NO_PTHREADS=YesPlease \
    HAVE_SYNC_FILE_RANGE= HAVE_PLATFORM_PROCINFO= NO_STRLCPY= \
    NO_GECOS_IN_PWENT=YesPlease \
    DEFAULT_HELP_FORMAT=man SHELL_PATH=/bin/sh 'SHELL_PATH_CQ="/system/bin/sh"' \
    prefix=/loam/git CFLAGS="-O2 -g0 -fPIE -ffile-prefix-map=$git_source=/loam/src/git -ffile-prefix-map=$ANDROID_NDK_HOME=/loam/ndk" \
    LDFLAGS="-pie -Wl,-z,max-page-size=16384"

mkdir -p "$stage/classes" "$stage/lib/arm64-v8a"
cp "$root/target/aarch64-linux-android/release/loam" "$stage/lib/arm64-v8a/libloam_cli.so"
cp "$git_source/git" "$stage/lib/arm64-v8a/libloam_git_2.54.0.so"
if [ -n "$extra_tools" ]; then
    # Every tool the extra-tools builds produced: curl, Fastfetch, and less and OpenSSH if built.
    cp "$extra_tools"/libloam_*.so "$stage/lib/arm64-v8a/"
    # Git starts this helper by name for https:// remotes; Loam links it as git-remote-https.
    cp "$git_source/git-remote-http" "$stage/lib/arm64-v8a/libloam_git_2.54.0_git-remote-https.so"
fi
if [ -n "$neovim" ]; then
    mkdir "$stage/assets"
    cp "$neovim/nvim" "$stage/lib/arm64-v8a/libloam_nvim_0.11.6.so"
    (cd "$neovim/runtime" && zip -q -r "$stage/assets/nvim-runtime.zip" .)
fi
"$JAVA_HOME/bin/javac" --release 8 -classpath "$android_jar" -d "$stage/classes" \
    "$root/tools/android-smoke/ProbeActivity.java"
"$build_tools/d8" --lib "$android_jar" --min-api 31 --output "$stage" \
    "$stage/classes/org/blacklarch/loam/smoke/"*.class
"$build_tools/aapt2" link -I "$android_jar" --manifest "$root/tools/android-smoke/AndroidManifest.xml" \
    --min-sdk-version 31 --target-sdk-version 36 -o "$stage/unsigned.apk"
(cd "$stage" && zip -q unsigned.apk classes.dex lib/arm64-v8a/*.so)
if [ -n "$neovim" ]; then
    (cd "$stage" && zip -q -0 unsigned.apk assets/nvim-runtime.zip)
fi
"$build_tools/zipalign" -P 16 4 "$stage/unsigned.apk" "$stage/aligned.apk"

key="$out/smoke-debug.jks"
if [ ! -f "$key" ]; then
    (umask 077; "$JAVA_HOME/bin/keytool" -genkeypair -keystore "$key" -storepass android \
        -keypass android -alias loam-smoke -dname "CN=Loam smoke test" -keyalg RSA -validity 30)
fi
"$build_tools/apksigner" sign --ks "$key" --ks-pass pass:android --key-pass pass:android \
    --out "$out/loam-smoke.apk" "$stage/aligned.apk"
"$build_tools/apksigner" verify "$out/loam-smoke.apk"
printf '%s\n' "$out/loam-smoke.apk"
