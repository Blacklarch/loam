#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-only
# Builds Bash, less (with ncurses) and the OpenSSH client for Android ARM64. Run
# build-android-extra-tools.sh first: OpenSSH links the OpenSSL it leaves in target/android-extra-tools/deps.
set -eu

if [ "$#" -ne 1 ]; then
    printf '%s\n' "Usage: sh tools/build-android-terminal-tools.sh SOURCES_DIR" >&2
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
out="$root/target/android-extra-tools"
deps="$out/deps"
if [ ! -f "$deps/lib/libcrypto.a" ]; then
    printf '%s\n' "Run tools/build-android-extra-tools.sh first." >&2
    exit 2
fi

verify_archive() {
    if [ "$(shasum -a 256 "$sources/$1" | cut -d ' ' -f 1)" != "$2" ]; then
        printf '%s\n' "$1 does not match the pinned digest." >&2
        exit 2
    fi
}
# OpenSSH matches the SHA-256 in its release notes. ncurses matches on ftp.gnu.org and invisible-island.net.
verify_archive ncurses-6.6.tar.gz 355b4cbbed880b0381a04c46617b7656e362585d52e9cf84a67e2009b749ff11
verify_archive less-710.tar.gz d1008fb78dcae1323ddab664bcb352a61f022b1b131bd8018548e021d975ec7a
verify_archive openssh-10.6p2.tar.gz 9ae44872090cf2f06b3cf9ff147e7f16f309671340763ed2f99248398ae29d5b
# Bash and its official patches match on ftp.gnu.org and mirrors.kernel.org.
verify_archive bash-5.3.tar.gz 0d5cd86965f869a26cf64f4b71be7b96f90a3ba8b3d74e27e8e9d9d5550f31ba
(cd "$sources/bash-5.3-patches" && shasum -a 256 -c -s "$root/tools/bash-5.3-patches.sha256") || {
    printf '%s\n' "The Bash 5.3 patches do not match tools/bash-5.3-patches.sha256." >&2
    exit 2
}

stage=$(mktemp -d "$out/stage.XXXXXX")
trap 'rm -rf -- "$stage"' EXIT
# Keep build-machine paths, which include the builder's username, out of the binaries.
path_maps="-ffile-prefix-map=$stage=/loam/build -ffile-prefix-map=$sources=/loam/src -ffile-prefix-map=$ANDROID_NDK_HOME=/loam/ndk"
for archive in ncurses-6.6 less-710 openssh-10.6p2 bash-5.3; do
    tar -xzf "$sources/$archive.tar.gz" -C "$stage"
done
android_env() {
    env CC="$cc" AR="$ndk/llvm-ar" RANLIB="$ndk/llvm-ranlib" STRIP="$ndk/llvm-strip" \
        CFLAGS="-O2 -fPIE $path_maps" LDFLAGS="-pie -Wl,-z,max-page-size=16384" "$@"
}

# Android has no terminfo database, so ncurses compiles these descriptions in. Generating them
# needs this ncurses version's own tic and infocmp, built for the host first.
terminals=xterm-256color,xterm,screen-256color,screen,tmux-256color,tmux,linux,vt100,dumb
mkdir "$stage/ncurses-host" "$stage/ncurses-android" "$stage/terminfo"
(
    cd "$stage/ncurses-host"
    "$stage/ncurses-6.6/configure" --without-shared --without-cxx --without-cxx-binding --without-ada \
        --without-tests --without-manpages --enable-widec
    make -j "$jobs" libs
    make -C progs tic infocmp
    TERMINFO="$stage/terminfo" ./progs/tic -x -e "$terminals" "$stage/ncurses-6.6/misc/terminfo.src"
)
(
    cd "$stage/ncurses-android"
    TERMINFO="$stage/terminfo" android_env "$stage/ncurses-6.6/configure" --host=aarch64-linux-android \
        --prefix=/loam/ncurses --without-shared --without-cxx --without-cxx-binding --without-ada \
        --without-progs --without-tests --without-manpages --enable-widec --disable-database \
        --disable-home-terminfo --with-fallbacks="$terminals" \
        --with-tic-path="$stage/ncurses-host/progs/tic" --with-infocmp-path="$stage/ncurses-host/progs/infocmp"
    TERMINFO="$stage/terminfo" make -j "$jobs" libs
    make install.libs install.includes DESTDIR="$stage/ncurses-dest"
)
cp -R "$stage/ncurses-dest/loam/ncurses/include/." "$deps/include/"
cp "$stage/ncurses-dest/loam/ncurses/lib/libncursesw.a" "$deps/lib/"

(
    cd "$stage/less-710"
    android_env CPPFLAGS="-I$deps/include -I$deps/include/ncursesw" LIBS="-L$deps/lib -lncursesw" \
        ./configure --host=aarch64-linux-android --prefix=/loam/less --with-regex=posix
    make -j "$jobs" less
)

# Bash 5.3 at patch level 20 is version 5.3.20. Bash's own malloc relies on sbrk; use Bionic's.
(
    cd "$stage/bash-5.3"
    for patch in $(cut -d ' ' -f 3 "$root/tools/bash-5.3-patches.sha256"); do
        patch -p0 -s < "$sources/bash-5.3-patches/$patch"
    done
    # Android has no /bin or /usr/bin. Use its system directories for the PATH Bash sets when
    # none is inherited, and for `command -p`.
    sed -e 's|"/usr/local/bin:/usr/local/sbin:/usr/bin:/usr/sbin:/bin:/sbin:."|"/system/bin:/system/xbin:/vendor/bin"|' \
        -e 's|"/bin:/usr/bin:/sbin:/usr/sbin"|"/system/bin:/system/xbin"|' config-top.h > config-top.h.tmp
    mv config-top.h.tmp config-top.h
    grep -q '"/system/bin:/system/xbin:/vendor/bin"' config-top.h
    # configure cannot run tests when cross-compiling, and guesses wrong for Android. Bionic's
    # getcwd allocates its buffer; Bash's fallback walks parent directories apps cannot read.
    android_env CPPFLAGS="-I$deps/include -I$deps/include/ncursesw" LIBS="-L$deps/lib -lncursesw" \
        bash_cv_getcwd_malloc=yes bash_cv_sys_named_pipes=present bash_cv_wexitstatus_offset=8 \
        bash_cv_unusable_rtsigs=no \
        ./configure --host=aarch64-linux-android --prefix=/loam/bash --without-bash-malloc \
        --with-curses --disable-nls
    make -j "$jobs" bash
)

# scp and sftp start ssh through PATH, which Loam points at the active version, instead of
# a fixed install path. The other paths are fixed names that do not exist on Android.
(
    cd "$stage/openssh-10.6p2"
    for patch in getrrsetbyname home; do
        patch -p1 < "$root/tools/patches/openssh-android-$patch.patch"
    done
    # OpenSSH defines __sentinel__ away except on OpenBSD, which breaks Bionic's unistd.h.
    # Bionic's bzero is an inline function behind a macro, but OpenSSH takes its address. Remove
    # the macro and let OpenSSH's compatibility library supply a real bzero. The home patch
    # supplies loam_getpwuid, which reports $HOME as the current user's home directory.
    printf '%s\n' '#include <stddef.h>' '#include <strings.h>' '#include <sys/types.h>' '#include <pwd.h>' \
        '#undef bzero' 'void bzero(void *, size_t);' \
        'struct passwd *loam_getpwuid(uid_t);' '#define getpwuid loam_getpwuid' > "$stage/android-compat.h"
    android_env CPPFLAGS="-DHAVE_ATTRIBUTE__SENTINEL__=1 -include $stage/android-compat.h" \
        ac_cv_func_bzero=no ./configure --host=aarch64-linux-android --prefix=/loam/openssh \
        --sysconfdir=/loam/openssh/etc --with-ssl-dir="$deps" --with-privsep-path=/loam/openssh/empty \
        --with-pid-dir=/loam/openssh/run --without-pam --without-selinux --without-kerberos5 \
        --without-libedit --without-security-key-builtin --disable-strip \
        --disable-lastlog --disable-utmp --disable-utmpx --disable-wtmp --disable-wtmpx
    make -j "$jobs" ssh ssh-keygen ssh-add ssh-agent scp sftp SSH_PROGRAM=ssh
)

cp "$stage/bash-5.3/bash" "$out/libloam_bash_5.3.20.so"
cp "$stage/less-710/less" "$out/libloam_less_710.so"
cp "$stage/openssh-10.6p2/ssh" "$out/libloam_ssh_10.6.2.so"
for command in ssh-keygen ssh-add ssh-agent scp sftp; do
    cp "$stage/openssh-10.6p2/$command" "$out/libloam_ssh_10.6.2_$command.so"
done
printf '%s\n' "$out"
