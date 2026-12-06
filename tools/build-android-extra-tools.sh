#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-only
set -eu

if [ "$#" -ne 1 ]; then
    printf '%s\n' "Usage: sh tools/build-android-extra-tools.sh SOURCES_DIR" >&2
    exit 2
fi
: "${ANDROID_NDK_HOME:?Set ANDROID_NDK_HOME to your Android NDK}"
root=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
sources=$(CDPATH= cd -- "$1" && pwd)
case "$(uname -s)" in
    Darwin) host=darwin-x86_64 ;;
    Linux) host=linux-x86_64 ;;
    *) printf '%s\n' "This script supports macOS and Linux." >&2; exit 2 ;;
esac
ndk="$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/$host/bin"
cc="$ndk/aarch64-linux-android31-clang"
jobs=${LOAM_BUILD_JOBS:-4}
cmake=${CMAKE:-cmake}
out="$root/target/android-extra-tools"
# Static OpenSSL and libcurl for other builds, such as Git's HTTPS helper.
deps="$out/deps"
mkdir -p "$out"
rm -rf -- "$deps"

verify_source() {
    if [ "$(git -C "$sources/$1" rev-parse HEAD)" != "$2" ] ||
       ! git -C "$sources/$1" diff --quiet HEAD; then
        printf '%s\n' "Use a clean $1 checkout at $2." >&2
        exit 2
    fi
}

verify_source openssl 67b5686b4419b4cb8caa502711c41815f5279751
verify_source fastfetch 46c4a71ba30a7c3c1abdf95d4aa91028a93908ae
archive="$sources/curl-8.23.0.tar.xz"
curl_hash=8dadd7d2536a314f982ad05a651b713f426bf7d02cc2c76cffb9796f2218e6c5
if [ "$(shasum -a 256 "$archive" | cut -d ' ' -f 1)" != "$curl_hash" ]; then
    printf '%s\n' "The curl 8.23.0 archive does not match the pinned digest." >&2
    exit 2
fi

stage=$(mktemp -d "$out/stage.XXXXXX")
trap 'rm -rf -- "$stage"' EXIT
# Keep build-machine paths, which include the builder's username, out of the binaries.
path_maps="-ffile-prefix-map=$stage=/loam/build -ffile-prefix-map=$sources=/loam/src -ffile-prefix-map=$ANDROID_NDK_HOME=/loam/ndk"
mkdir "$stage/openssl-build" "$stage/curl-build" "$stage/fastfetch"
tar -xf "$archive" -C "$stage"
git -C "$sources/fastfetch" archive --format=tar --output="$stage/fastfetch.tar" HEAD
tar -xf "$stage/fastfetch.tar" -C "$stage/fastfetch"

(
    cd "$stage/openssl-build"
    export ANDROID_NDK_ROOT="$ANDROID_NDK_HOME" PATH="$ndk:$PATH"
    # OpenSSL compiles its install paths in; use fixed ones that do not exist on Android.
    "$sources/openssl/Configure" android-arm64 -D__ANDROID_API__=31 no-shared no-tests no-apps \
        --prefix=/loam/openssl --openssldir=/loam/openssl/ssl --libdir=lib $path_maps
    # OpenSSL records its compiler command line, which names build-machine paths. Record the
    # platform with a fixed description instead.
    make crypto/buildinf.h
    SOURCE_DATE_EPOCH=0 perl "$sources/openssl/util/mkbuildinf.pl" "clang (Android NDK r29)" android-arm64 \
        > crypto/buildinf.h
    make -j "$jobs" build_libs
    make install_dev DESTDIR="$stage/openssl-dest"
)
mkdir -p "$deps"
cp -R "$stage/openssl-dest/loam/openssl/include" "$stage/openssl-dest/loam/openssl/lib" "$deps/"
# Its pkg-config files name the fixed prefix, so let curl use the directory directly.
rm -rf -- "$deps/lib/pkgconfig" "$deps/lib/cmake"
# Android names its certificate files by OpenSSL's old subject hash, which OpenSSL 3 cannot look
# up, so curl uses OpenSSL's defaults. Loam points SSL_CERT_FILE at a bundle built from Android's store.
(
    cd "$stage/curl-build"
    CC="$cc" AR="$ndk/llvm-ar" RANLIB="$ndk/llvm-ranlib" \
        CFLAGS="-O2 -fPIE $path_maps" LDFLAGS="-pie -Wl,-z,max-page-size=16384" \
        "$stage/curl-8.23.0/configure" --host=aarch64-linux-android --disable-shared --enable-static \
        --prefix="$deps" --with-openssl="$deps" \
        --without-ca-bundle --without-ca-path --with-ca-fallback \
        --without-libidn2 --without-libpsl --without-libssh2 --without-nghttp2 --without-brotli \
        --without-zstd --disable-docs --disable-manual
    make -j "$jobs"
    make install
)

# The Android NDK provides EGL headers, while the upstream fallback also requires desktop GL.
opengl="$stage/fastfetch/src/detection/opengl/opengl_linux.c"
sed 's/__has_include(<EGL\/egl.h>)/__has_include(<EGL\/egl.h>) \&\& __has_include(<GL\/gl.h>)/' \
    "$opengl" > "$opengl.tmp"
mv "$opengl.tmp" "$opengl"
"$cmake" -S "$stage/fastfetch" -B "$stage/fastfetch-build" \
    -DCMAKE_TOOLCHAIN_FILE="$ANDROID_NDK_HOME/build/cmake/android.toolchain.cmake" \
    -DANDROID_ABI=arm64-v8a -DANDROID_PLATFORM=android-31 -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_C_FLAGS="$path_maps" \
    -DENABLE_LTO=OFF -DENABLE_GLX=OFF -DENABLE_EGL=OFF -DBUILD_FLASHFETCH=OFF -DSET_TWEAK=OFF
"$cmake" --build "$stage/fastfetch-build" --target fastfetch --parallel "$jobs"

cp "$stage/curl-build/src/curl" "$out/libloam_curl_8.23.0.so"
cp "$stage/fastfetch-build/fastfetch" "$out/libloam_fastfetch_2.54.0.so"
printf '%s\n' "$out"
