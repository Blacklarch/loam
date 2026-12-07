# Loam

Loam is a Rust package manager in development for Android-native command-line tools. The first goal is to make Git available inside Vireo's local Android terminal.

## Current status

The Rust library and command-line tool can activate an executable that is already present in a trusted tool directory. Activation checks the executable and atomically records the chosen version in a separate state directory. Each launch resolves one version and passes the arguments directly to that executable.

Loam starts with executables the Android package manager extracts from an APK. The current CLI expects Android to have already installed the executable into that directory. The Android smoke app bundles Loam and upstream Git 2.54.0 so it can exercise that path under an ordinary app UID. [Android executable storage rules](https://developer.android.com/about/versions/10/behavior-changes-10#execute-permission)

## Develop locally

Use Rust 1.89 or newer on macOS or Linux.

```sh
cargo build --locked
cargo test --locked
cargo run --locked -- --help
```

A tool named `git` with version `2.54.0` has the filename `libloam_git_2.54.0.so` in the tool directory. The `.so` suffix is for APK native file packaging. The packaged tool must be an executable for the target platform.

```sh
loam /path/to/tools /path/to/state activate git 2.54.0
loam /path/to/tools /path/to/state resolve git
loam /path/to/tools /path/to/state run git --version
```

These commands require a Git executable already installed at the indicated path.

A tool version can also ship extra commands as `libloam_NAME_VERSION_COMMAND.so`. Git's HTTPS helper, for example, is `libloam_git_2.54.0_git-remote-https.so`. Activation links every command of the chosen version into `STATE/bin` and removes commands that only the previous version provided. Activations take a lock in the state directory, so the links and the recorded version always agree. `loam run` accepts any linked command, such as `loam TOOLS STATE run git-remote-https`, and checks that its link still points into the tool directory. It puts `STATE/bin` first on `PATH`, so a tool that starts helpers by name, as Git does, gets the matching version. A terminal can put `STATE/bin` on its own `PATH` to offer the commands directly.

### Moving tool directories

Android installs an app at a new `/data/app/~~.../` path on every update or split change, so the command links in `STATE/bin` point at the old tool directory afterwards. Loam records the tool directory it linked against in `STATE/.tool-dir`. `loam TOOL_DIR STATE_DIR refresh` relinks every active tool into the current directory and removes links no active tool provides. It also deactivates any tool whose selected version is no longer installed, for example after its split was removed, and prints `deactivated NAME` for each. An app should run it on every start. `activate` and `run` also refresh first when the recorded directory differs.

### Trusted certificates

Android stores its trusted root certificates as one file per certificate, named by OpenSSL's old subject hash. OpenSSL 3 looks certificates up by the new hash, so it cannot use that directory as is. Loam instead writes a PEM bundle of Android's trusted system certificates to `STATE/ca-certificates.pem`, from the Conscrypt store that Android 14 and newer update (`/apex/com.android.conscrypt/cacerts`), or from `/system/etc/security/cacerts` on older releases. The bundle is rebuilt when the store changes. User-installed certificates are not included, matching Android's default for apps.

`loam run` sets `SSL_CERT_FILE` to the bundle unless the caller already set it. curl is built to use OpenSSL's defaults, which read `SSL_CERT_FILE`, so curl and Git's HTTPS helper both use it. `loam TOOL_DIR STATE_DIR certificates` refreshes the bundle and prints its path, for a terminal that runs tools directly.

## Test Git on Android

The smoke test requires JDK 17, Android SDK Platform 36 and Build Tools 36.0.0, NDK 29.0.14206865, and the Rust `aarch64-linux-android` target. Set `JAVA_HOME`, `ANDROID_HOME`, and `ANDROID_NDK_HOME` to those installations. Run from the Loam checkout.

```sh
git clone --depth 1 --branch v2.54.0 https://github.com/git/git.git ../git-v2.54.0
rustup target add aarch64-linux-android
sh tools/build-android-smoke.sh ../git-v2.54.0
adb install -r target/android-smoke/loam-smoke.apk
adb shell am start -W -n org.blacklarch.loam.smoke/.ProbeActivity
adb logcat -d -s LoamSmoke:I
```

A passing run reports the app UID, `git version 2.54.0`, and a commit created through Loam. The same smoke APK passed on ARM64 Android 12 and Android 16 emulators. Built this way, without the extra tools, Git covers local repository operations. The next section adds HTTPS.

The script expects the pinned [Git v2.54.0 revision](https://github.com/git/git/commit/94f057755b7941b321fd11fec1b2e3ca5313a4e0). Upstream Git code carries its own license. [Git license](https://github.com/git/git/blob/v2.54.0/COPYING)

## Test curl and Fastfetch alongside Git

The expanded smoke APK activates curl 8.23.0 and Fastfetch 2.54.0 alongside Git. It verifies curl against an on-device loopback HTTP server, checks that Fastfetch identifies Android, and launches Git again after activating both tools. curl and Git's HTTPS helper link the same static OpenSSL 3.5.5 and libcurl, which the extra-tools build keeps in `target/android-extra-tools/deps`.

With the extra tools, Git also builds its HTTPS helper. The probe then needs network access to github.com. It checks that the certificate bundle exists, fetches `https://github.com` with curl, and runs `git ls-remote` and a shallow `git clone` of the public `octocat/Hello-World` repository. Finally it points `SSL_CERT_FILE` at an empty file and checks that curl and Git both refuse the connection. Plain `http://` Git remotes are not supported.

Install CMake 3.31, GNU Make, and Perl for these additional builds. Run from the Loam checkout with the Android SDK and NDK set up as above.

```sh
mkdir -p ../loam-package-sources
curl -fL https://curl.se/download/curl-8.23.0.tar.xz -o ../loam-package-sources/curl-8.23.0.tar.xz
git clone --depth 1 --branch openssl-3.5.5 https://github.com/openssl/openssl.git ../loam-package-sources/openssl
git clone --depth 1 --branch 2.54.0 https://github.com/fastfetch-cli/fastfetch.git ../loam-package-sources/fastfetch
sh tools/build-android-extra-tools.sh ../loam-package-sources
sh tools/build-android-smoke.sh ../git-v2.54.0 target/android-extra-tools
adb install -r target/android-smoke/loam-smoke.apk
adb shell am start -W -n org.blacklarch.loam.smoke/.ProbeActivity
adb logcat -d -s LoamSmoke:I
```

The expanded APK, including the HTTPS checks, passed on ARM64 Android 12 and 16 emulators.

These builds map build-machine paths to fixed `/loam/...` names, and give OpenSSL a fixed compiler description, so the binaries do not record the builder's directories or username. Git is built with `NO_GECOS_IN_PWENT`: Bionic's passwd entries have a null `pw_gecos`, and Git would crash reading it whenever `user.name` is unset.

The smoke builder also accepts an optional third argument with an Android ARM64 Neovim 0.11.6 executable named `nvim` and its `runtime/` directory. With these inputs, the APK activates Neovim through Loam, loads its Lua syntax runtime, and verifies a headless file edit. This four-tool APK passed on ARM64 Android 12 and 16 emulators.

### Building Git and Neovim for Vireo

Vireo ships Git and Neovim as tool splits, built by two scripts. Run `build-android-extra-tools.sh` first, because Git's HTTPS helper links its static libcurl and OpenSSL.

```sh
sh tools/build-android-git.sh ../git-v2.54.0
git clone --branch v0.11.6 https://github.com/neovim/neovim.git ../loam-package-sources/neovim
sh tools/build-android-neovim.sh ../loam-package-sources
```

`build-android-git.sh` builds from a copy of a clean v2.54.0 checkout and writes `libloam_git_2.54.0.so`, `libloam_git_2.54.0_git-remote-https.so`, Git's license files in `git-licenses/` and its templates for new repositories in `git-templates/`, all in `target/android-extra-tools`. The templates leave out the sample hooks, whose `#!/bin/sh` does not exist on Android. Vireo sets `GIT_TEMPLATE_DIR` to them.

`build-android-neovim.sh` needs a clean v0.11.6 checkout, CMake 3.16 or newer (set `CMAKE` to use another executable), a host C compiler and network access: Neovim's dependency build downloads its pinned libraries and checks their SHA-256. Neovim generates code with Lua while it builds, so the script first builds the generators for the host, then cross-compiles with `tools/patches/neovim-android.patch`, which lets the Android build run those host generators and builds LuaJIT and libuv for Android. Gettext is left out, so messages are in English. It writes `libloam_nvim_0.11.6.so`, the runtime in `nvim-runtime/`, the tree-sitter parsers Neovim bundles in `nvim-parsers/` and the license files of Neovim, its parsers and the libraries it links in `nvim-licenses/`. Both scripts refuse to finish if a binary still contains the build directories, the NDK path, `$HOME` or the username.

Known issue: the Android build of Neovim crashed (SIGSEGV in `msg_puts_len`, called from `do_dialog`) when a command was typed at the "-- More --" prompt of the swap-file warning. Answering the dialog works. The same keys did not crash the macOS build, and the cause is not known yet.

### Bash, less and the OpenSSH client

`tools/build-android-terminal-tools.sh` builds Bash 5.3 with its 20 official patches (tool `bash` version `5.3.20`), less 710 with ncurses 6.6, and the OpenSSH 10.6p2 client. OpenSSH links the static OpenSSL from the extra-tools build, so run that build first. Android has no terminfo database, so ncurses compiles in descriptions for `xterm-256color`, `xterm`, `screen-256color`, `screen`, `tmux-256color`, `tmux`, `linux`, `vt100` and `dumb`. OpenSSH ships as tool `ssh` version `10.6.2`, with `ssh-keygen`, `ssh-add`, `ssh-agent`, `scp` and `sftp` as extra commands. scp and sftp start `ssh` through `PATH`.

Bash's fallback `PATH` and `command -p` point at `/system/bin` and `/system/xbin`, because Android has no `/bin` or `/usr/bin`. configure cannot test the target when cross-compiling, so the build states what holds on Android. Without that, Bash used its own `getcwd`, which reads parent directories an app cannot open, and printed errors on every start. Set `TMPDIR` to an app directory: Bash writes large here-documents there, and Android has no `/tmp`. Scripts that start with `#!/bin/bash` or `#!/usr/bin/env` do not run directly, because Android has neither path. Run them as `bash script`.

Two patches in `tools/patches` adapt OpenSSH to Bionic. DNS host key lookups (`VerifyHostKeyDNS`, off by default) need resolver internals Bionic keeps private, so they report failure. Bionic's passwd entry gives an app `/data` as its home directory, which it cannot write, so OpenSSH uses `$HOME` for the current user instead. Set `HOME` to a directory the app owns. No `sshd` is built.

```sh
curl -fL https://ftp.gnu.org/gnu/bash/bash-5.3.tar.gz -o ../loam-package-sources/bash-5.3.tar.gz
mkdir -p ../loam-package-sources/bash-5.3-patches
for n in $(seq -w 1 20); do curl -fL https://ftp.gnu.org/gnu/bash/bash-5.3-patches/bash53-0$n -o ../loam-package-sources/bash-5.3-patches/bash53-0$n; done
curl -fL https://invisible-island.net/archives/ncurses/ncurses-6.6.tar.gz -o ../loam-package-sources/ncurses-6.6.tar.gz
curl -fL https://www.greenwoodsoftware.com/less/less-710.tar.gz -o ../loam-package-sources/less-710.tar.gz
curl -fL https://cdn.openbsd.org/pub/OpenBSD/OpenSSH/portable/openssh-10.6p2.tar.gz -o ../loam-package-sources/openssh-10.6p2.tar.gz
sh tools/build-android-terminal-tools.sh ../loam-package-sources
```

The script checks each archive against a pinned SHA-256 digest, and the Bash patches against `tools/bash-5.3-patches.sha256`. Rebuild the smoke APK afterward. The probe then runs a Bash script that uses associative arrays, process substitution, `~`, `command -p`, a here-document larger than a pipe buffer, and Git through `PATH`. It checks less, generates an Ed25519 key with `ssh-keygen`, and checks the key's permissions and that `~` means `$HOME`. It then needs github.com on port 22. ssh, Git over SSH, and scp each complete a handshake with GitHub, accept its host key into `$HOME/.ssh/known_hosts`, and are refused the unregistered key. `tools/android-smoke/interactive-bash.py SERIAL` starts interactive Bash in a real PTY. It checks job control, Tab completion, history, Ctrl-C, background jobs, starting Android's `/system/bin/sh` and exiting back to Bash, and the exit status. `tools/android-smoke/interactive-less.py SERIAL` runs `git log` through less in a real PTY and checks that it pages with colour and quits on `q`. All of these passed on ARM64 Android 12 and 16 emulators. One Android 12 run timed out on GitHub's SSH banner and passed when rerun.

### Interactive Neovim

`tools/android-smoke/interactive-neovim.py` drives Neovim through a real PTY: a host PTY, `adb shell -tt`, `run-as` with the smoke app's UID, then Loam. Run the probe activity once first so Neovim is activated and its runtime unpacked. The script needs Python 3 and adb (set `ADB` if adb is not on `PATH`).

```sh
python3 tools/android-smoke/interactive-neovim.py emulator-5560
```

It types Lua into a buffer key by key, undoes and redoes, resizes the terminal, runs a shell through `:terminal`, and saves with `:wq`. It then checks that the saved file matches what was typed and is private to the app. All checks passed on ARM64 Android 12 and 16 emulators. Physical devices and Vireo's own PTY are not covered yet.

Android's install paths contain `==`, so `env NAME=value /data/app/.../tool` reads the tool path as another assignment. Set variables with `export` before `exec` instead.

### Staging tools for Vireo

`tools/stage-vireo-tools.sh OUTPUT_DIR SOURCES_DIR` collects what Vireo's build needs, after the extra-tools and terminal-tools builds:

- `OUTPUT_DIR/libloam_cli.so` and `libloam_bash_5.3.20.so`, which Vireo puts in its APK.
- `OUTPUT_DIR/splits/NAME/`, one directory per optional tool that Vireo builds into a feature split: the tool's `libloam_*.so` executables, the license files for everything in them, and a `split.json` with its title, summary, Loam tool name and version, and license notices. It stages `curl`, `fastfetch`, `git` (with its HTTPS helper), `less` (with ncurses), `nvim` and `ssh` (the OpenSSH client). A split can also carry data files under `share/` and an `env` object in `split.json` naming environment variables with paths relative to the unpacked data. The `nvim` split carries its runtime in `share/nvim/runtime` and sets `VIMRUNTIME` to it. The `git` split does the same for `GIT_TEMPLATE_DIR`. Android runs no code from app data, so libraries a program loads at run time go with the executables as `lib*.so` files, and a `NAME.loamlink` file under `share/` holds the library's file name. Vireo makes each a link to the library in its native library directory and renews the links on every start. Neovim's tree-sitter parsers for C, Lua, Markdown, queries, Vim script and Vim help ship this way, as `libnvim-parser-LANG.so`.

Run every build script above first. The license files come from the same archives and checkouts in `SOURCES_DIR` that the builds verified, and from the license directories the Git and Neovim builds write. Point Vireo's `LOAM_TOOLS` at `OUTPUT_DIR`.

## Split APK prototype

Vireo may deliver optional tools as feature splits that it installs into itself. `tools/build-android-split-prototype.sh` builds a small base app, `org.blacklarch.loam.split`, with only the Loam CLI, plus less as a feature split named `less`. It also builds versionCode 1 and 2 variants and a split signed with another key. Run `build-android-terminal-tools.sh` first. `tools/android-split/SplitActivity.java` downloads an APK, checks its SHA-256, and installs, updates or removes splits through `PackageInstaller` sessions on the app itself. Its header documents the `am start` commands.

Results on ARM64 Android 12 and 16 emulators with Google Play system images:

- A feature split with only native libraries works. Android extracts its executables into the base app's `nativeLibraryDir`, and Loam activates and runs them.
- Android refuses a split signed with a different key, and one whose versionCode differs from the base app's.
- Updating the base app on its own removes installed splits. Installing the base app and its splits together keeps them.
- Every install moves the app to a new `/data/app/~~.../` directory, so links into the old tool directory break. `loam refresh` relinks them. The prototype runs it on each check. After an added split, a reinstall that moved the directory, and a base update that dropped the split, it relinked or deactivated less correctly on both versions.
- Each install, update or removal the app starts shows Android's "Do you want to update this app?" prompt. With Play Protect on, as shipped, **Google Play Protect rejected every one** after confirmation with `INSTALL_FAILED_VERIFICATION_FAILURE`. That included split removal and a non-debuggable build. The emulators had no Google account. adb installs are not checked this way.
- With Play Protect turned off on the test emulators (and restored afterwards), the app's own sessions worked on both versions:
  - It installed the less split into itself, and Loam ran less from the new directory at once. On Android 16, `setDontKillApp` kept the app running. Android 12 has no such option, so the app restarted.
  - It removed the split. The app restarted on both versions, so the installer's result never reached it, and the app has to check its splits when it starts.
  - It updated the base app and the split together in one session, and the tool stayed installed.
  - After that, the app was its own installer of record. Asking for `USER_ACTION_NOT_REQUIRED` still showed the prompt, for installs and removals alike.
- Installer results go to a broadcast receiver. A `PendingIntent` for an activity is a background activity launch, which Android 16 blocks.

Not yet tested: whether Play Protect rejects these installs on a phone signed in to a Google account, or shows its usual warning instead. Vireo's Settings › Tools builds on this prototype; its `BUILDING.md` records how it behaved.

## Continuous integration

`.github/workflows/ci.yml` checks formatting, runs Clippy with warnings as errors and runs the tests on Linux, and cross-compiles the CLI for Android ARM64. The tool builds need large source downloads and an emulator to test, so they run on a maintainer's machine.

## Releasing

A Loam release is a tag on `main`, `vX.Y.Z`, matching `version` in `Cargo.toml`. Vireo builds the CLI from this repository and ships the tools staged by `stage-vireo-tools.sh`, so a Vireo release records the Loam commit it used. Every binary Vireo distributes is built from the pinned sources above, and the GPL and LGPL components (Bash, Git, less, unibilium) need their corresponding source offered alongside the binaries. The source archives and checkouts named in this README, with the patches in `tools/patches`, are that source.

## License

Loam is licensed under the [GNU General Public License v3.0 only](LICENSE).
