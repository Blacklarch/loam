# SPDX-License-Identifier: GPL-3.0-only
"""Drive Neovim through a real PTY on an Android device or emulator.

The chain is: host PTY -> `adb shell -tt` -> `run-as` (the smoke app's UID) -> Loam -> nvim.
Run the smoke APK's ProbeActivity once first, so Loam has activated nvim and the runtime is unpacked.

    python3 tools/android-smoke/interactive-neovim.py SERIAL [TRANSCRIPT_FILE]

Set ADB to the adb executable if it is not on PATH. Exits non-zero if any check fails.
"""
import fcntl
import os
import pty
import re
import select
import shutil
import struct
import subprocess
import sys
import termios
import time

PACKAGE = "org.blacklarch.loam.smoke"
DATA = f"/data/user/0/{PACKAGE}"
SAVED = 'local greeting = "loam"\nprint(greeting)\n\n'  # the last Enter adds an empty line


def adb(serial, *args, stdin=None):
    executable = os.environ.get("ADB") or shutil.which("adb")
    return subprocess.run([executable, "-s", serial, *args], input=stdin, capture_output=True, text=True,
                          check=True).stdout


def tool_directory(serial):
    for line in adb(serial, "shell", "pm", "dump", PACKAGE).splitlines():
        if "legacyNativeLibraryDir=" in line:
            # Split on the first "=" only: Android's install paths contain "==".
            return line.split("=", 1)[1].strip() + "/arm64"
    raise SystemExit(f"{PACKAGE} is not installed")


def main():
    serial = sys.argv[1]
    transcript_file = sys.argv[2] if len(sys.argv) > 2 else None
    tools = tool_directory(serial)
    # `run-as` starts with umask 000; use the app's usual 077. Use export, not env: env would read
    # Android's "==" paths as variable assignments.
    remote = (
        f"run-as {PACKAGE} sh -c 'umask 077 && cd {DATA}/cache && rm -f interactive.lua && "
        f"R=$(ls -d {DATA}/cache/*/nvim-runtime | head -1) && "
        f"export HOME={DATA}/files TMPDIR={DATA}/cache VIMRUNTIME=$R SHELL=/system/bin/sh TERM=xterm-256color && "
        f"exec {tools}/libloam_cli.so {tools} {DATA}/files/loam run nvim -u NONE -i NONE -n "
        f"--cmd \"syntax on\" interactive.lua'"
    )
    executable = os.environ.get("ADB") or shutil.which("adb")
    pid, fd = pty.fork()
    if pid == 0:
        os.execv(executable, [executable, "-s", serial, "shell", "-tt", remote])

    def resize(rows, columns):
        fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", rows, columns, 0, 0))

    transcript = bytearray()

    def read_for(seconds):
        end = time.time() + seconds
        while time.time() < end:
            ready, _, _ = select.select([fd], [], [], 0.1)
            if ready:
                try:
                    data = os.read(fd, 65536)
                except OSError:
                    return False
                if not data:
                    return False
                transcript.extend(data)
        return True

    def wait_for(pattern, seconds):
        end = time.time() + seconds
        while time.time() < end:
            read_for(0.2)
            if re.search(pattern, bytes(transcript)):
                return True
        return False

    def send(keys, pause=0.4):
        os.write(fd, keys if isinstance(keys, bytes) else keys.encode())
        read_for(pause)

    resize(30, 100)
    checks = {"nvim opened the alternate screen": wait_for(rb"\x1b\[\?1049h", 20)}
    if checks["nvim opened the alternate screen"]:
        read_for(1.5)
        checks["status line names the file"] = b"interactive.lua" in transcript

        send("i")
        for key in 'local greeting = "loam"\rprint(greeting)\r':
            send(key, 0.03)
        send(b"\x1b", 0.5)
        send("u", 0.8)       # undo the insert
        send(b"\x12", 0.8)   # Ctrl-R: redo it
        checks["colors in the output"] = bool(re.search(rb"\x1b\[[0-9;]*(38;5;|38;2;|3[0-7]m|9[0-7]m)",
                                                         bytes(transcript)))

        resize(40, 120)
        read_for(1.5)
        mark = len(transcript)
        send(":echo &columns .. 'x' .. &lines\r", 1.0)
        checks["nvim saw the resize to 120x40"] = b"120x40" in transcript[mark:]

        mark = len(transcript)
        send(":terminal echo loam-term-$((6*7))\r", 3.0)
        checks[":terminal ran a shell in a PTY"] = b"loam-term-42" in transcript[mark:]
        send(":bdelete!\r", 1.0)

        send(":wq\r", 2.0)
        read_for(3.0)
    done, _ = os.waitpid(pid, os.WNOHANG)
    if not done:
        os.kill(pid, 9)
        os.waitpid(pid, 0)
    checks["nvim exited after :wq"] = bool(done)
    saved = adb(serial, "shell", "run-as", PACKAGE, "sh", stdin=f"cat {DATA}/cache/interactive.lua\n")
    checks["saved file matches the typed text"] = saved == SAVED
    mode = adb(serial, "shell", "run-as", PACKAGE, "sh", stdin=f"ls -ln {DATA}/cache/interactive.lua\n")
    checks["saved file is private (0600)"] = mode.startswith("-rw-------")

    if transcript_file:
        with open(transcript_file, "wb") as out:
            out.write(bytes(transcript))
    for name, passed in checks.items():
        print(("PASS  " if passed else "FAIL  ") + name)
    sys.exit(0 if all(checks.values()) else 1)


if __name__ == "__main__":
    main()
