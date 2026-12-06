#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-only
# Builds the split APK prototype: a base app that can install tools into itself as feature
# splits. Run build-android-terminal-tools.sh first; the less split uses its build. Set
# LOAM_SPLIT_DEBUGGABLE=false for a base app that is not debuggable.
set -eu

: "${ANDROID_HOME:?Set ANDROID_HOME to your Android SDK}"
: "${ANDROID_NDK_HOME:?Set ANDROID_NDK_HOME to your Android NDK}"
: "${JAVA_HOME:?Set JAVA_HOME to your JDK}"
case "$(uname -s)" in
    Darwin) host=darwin-x86_64 ;;
    Linux) host=linux-x86_64 ;;
    *) printf '%s\n' "This script supports macOS and Linux." >&2; exit 2 ;;
esac
root=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
less="$root/target/android-extra-tools/libloam_less_710.so"
if [ ! -f "$less" ]; then
    printf '%s\n' "Run tools/build-android-terminal-tools.sh first." >&2
    exit 2
fi
build_tools="$ANDROID_HOME/build-tools/36.0.0"
android_jar="$ANDROID_HOME/platforms/android-36/android.jar"
src="$root/tools/android-split"
out="$root/target/android-split"
mkdir -p "$out"
stage=$(mktemp -d "$out/stage.XXXXXX")
trap 'rm -rf -- "$stage"' EXIT

export CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER="$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/$host/bin/aarch64-linux-android31-clang"
export CARGO_TARGET_DIR="$root/target"
(cd "$root" && cargo build --locked --target aarch64-linux-android --release)

# Throwaway test keys. A split must be signed with the base app's key; "other" checks that
# Android refuses one that is not.
for name in prototype other; do
    if [ ! -f "$out/$name.jks" ]; then
        (umask 077; "$JAVA_HOME/bin/keytool" -genkeypair -keystore "$out/$name.jks" -storepass android \
            -keypass android -alias "$name" -dname "CN=Loam split $name" -keyalg RSA -validity 30)
    fi
done
sign() { # KEY INPUT OUTPUT
    "$build_tools/zipalign" -f -P 16 4 "$2" "$2.aligned"
    "$build_tools/apksigner" sign --ks "$out/$1.jks" --ks-pass pass:android --key-pass pass:android \
        --out "$3" "$2.aligned"
}

mkdir -p "$stage/classes" "$stage/base/lib/arm64-v8a" "$stage/less/lib/arm64-v8a"
"$JAVA_HOME/bin/javac" --release 8 -classpath "$android_jar" -d "$stage/classes" "$src/SplitActivity.java"
"$build_tools/d8" --lib "$android_jar" --min-api 31 --output "$stage/base" \
    "$stage/classes/org/blacklarch/loam/split/"*.class
cp "$root/target/aarch64-linux-android/release/loam" "$stage/base/lib/arm64-v8a/libloam_cli.so"
cp "$less" "$stage/less/lib/arm64-v8a/libloam_less_710.so"

for version in 1 2; do
    sed -e "s/VERSION_CODE/$version/g" -e "s/DEBUGGABLE/${LOAM_SPLIT_DEBUGGABLE:-true}/" "$src/AndroidManifest.xml" > "$stage/base-$version.xml"
    "$build_tools/aapt2" link -I "$android_jar" --manifest "$stage/base-$version.xml" \
        --min-sdk-version 31 --target-sdk-version 36 -o "$stage/base-$version.apk"
    (cd "$stage/base" && zip -q "$stage/base-$version.apk" classes.dex lib/arm64-v8a/*.so)
    sign prototype "$stage/base-$version.apk" "$out/base-v$version.apk"

    sed -e "s/VERSION_CODE/$version/g" -e "s/SPLIT_NAME/less/" "$src/split-manifest.xml" > "$stage/less-$version.xml"
    "$build_tools/aapt2" link -I "$android_jar" --manifest "$stage/less-$version.xml" \
        --min-sdk-version 31 --target-sdk-version 36 -o "$stage/less-$version.apk"
    (cd "$stage/less" && zip -q "$stage/less-$version.apk" lib/arm64-v8a/*.so)
    sign prototype "$stage/less-$version.apk" "$out/less-v$version.apk"
done
sign other "$stage/less-1.apk" "$out/less-v1-other-key.apk"
(cd "$out" && shasum -a 256 *.apk)
