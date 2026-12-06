# SPDX-License-Identifier: GPL-3.0-only
"""Check that Git pages through less in a real PTY on an Android device or emulator.

The chain is: host PTY -> `adb shell -tt` -> `run-as` (the smoke app's UID) -> Loam -> git -> less.
Run the smoke APK's ProbeActivity once first, so Git and less are activated and a repository exists.
The newest repository the probe created is used.

    python3 tools/android-smoke/interactive-less.py SERIAL [TRANSCRIPT_FILE]

Set ADB to the adb executable if it is not on PATH. Exits non-zero if any check fails.
"""
import fcntl
import os
import pty
import select
import shutil
import struct
import subprocess
import sys
import termios
import time

PACKAGE = "org.blacklarch.loam.smoke"
DATA = f"/data/user/0/{PACKAGE}"


def main():
    serial = sys.argv[1]
    transcript_file = sys.argv[2] if len(sys.argv) > 2 else None
    executable = os.environ.get("ADB") or shutil.which("adb")
    dump = subprocess.run([executable, "-s", serial, "shell", "pm", "dump", PACKAGE],
                          capture_output=True, text=True, check=True).stdout
    tools = next(line.split("=", 1)[1].strip() for line in dump.splitlines()
                 if "legacyNativeLibraryDir=" in line) + "/arm64"
    # LESS=R keeps less open at the end of short output, so the test can see its prompt.
    remote = (
        f"run-as {PACKAGE} sh -c 'umask 077 && cd $(ls -td {DATA}/cache/loam-git-* | head -1) && "
        f"export HOME={DATA}/files TERM=xterm-256color LESS=R && "
        f"exec {tools}/libloam_cli.so {tools} {DATA}/files/loam run git log'"
    )
    pid, fd = pty.fork()
    if pid == 0:
        os.execv(executable, [executable, "-s", serial, "shell", "-tt", remote])
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 30, 100, 0, 0))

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

    def wait_for(text, seconds):
        end = time.time() + seconds
        while time.time() < end and text not in transcript:
            read_for(0.2)
        return text in transcript

    checks = {"less showed the end-of-file prompt": wait_for(b"(END)", 15)}
    checks["the page shows the commit"] = b"Loam Android smoke" in transcript
    checks["less found the terminal's capabilities"] = b"not fully functional" not in transcript
    checks["less used the alternate screen or cleared it"] = b"\x1b[" in transcript
    try:
        os.write(fd, b"q")
    except OSError:
        pass  # The session already ended; the exit status check reports it.
    read_for(3.0)
    done, status = os.waitpid(pid, os.WNOHANG)
    if not done:
        os.kill(pid, 9)
        os.waitpid(pid, 0)
    checks["q quit less and git exited 0"] = bool(done) and os.waitstatus_to_exitcode(status) == 0

    if transcript_file:
        with open(transcript_file, "wb") as out:
            out.write(bytes(transcript))
    for name, passed in checks.items():
        print(("PASS  " if passed else "FAIL  ") + name)
    sys.exit(0 if all(checks.values()) else 1)


if __name__ == "__main__":
    main()
