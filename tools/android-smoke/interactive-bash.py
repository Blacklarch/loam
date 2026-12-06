# SPDX-License-Identifier: GPL-3.0-only
"""Check interactive Bash in a real PTY on an Android device or emulator.

The chain is: host PTY -> `adb shell -tt` -> `run-as` (the smoke app's UID) -> Loam -> bash.
Run the smoke APK's ProbeActivity once first, so Bash and Git are activated.

    python3 tools/android-smoke/interactive-bash.py SERIAL [TRANSCRIPT_FILE]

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
PROMPT = b"loam-bash$ "


def main():
    serial = sys.argv[1]
    transcript_file = sys.argv[2] if len(sys.argv) > 2 else None
    executable = os.environ.get("ADB") or shutil.which("adb")
    dump = subprocess.run([executable, "-s", serial, "shell", "pm", "dump", PACKAGE],
                          capture_output=True, text=True, check=True).stdout
    tools = next(line.split("=", 1)[1].strip() for line in dump.splitlines()
                 if "legacyNativeLibraryDir=" in line) + "/arm64"
    remote = (
        f"run-as {PACKAGE} sh -c 'umask 077 && cd {DATA}/files && "
        f"export HOME={DATA}/files TMPDIR={DATA}/cache TERM=xterm-256color PS1=\"loam-bash\\$ \" && "
        f"exec {tools}/libloam_cli.so {tools} {DATA}/files/loam run bash --norc --noprofile -i'"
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

    def wait_for(text, seconds=10, start=0):
        end = time.time() + seconds
        while time.time() < end and text not in transcript[start:]:
            read_for(0.2)
        return text in transcript[start:]

    def send(keys, expect, seconds=10):
        start = len(transcript)
        os.write(fd, keys)
        return wait_for(expect, seconds, start)

    checks = {"bash showed its prompt": wait_for(PROMPT, 15)}
    checks["no job control warning"] = b"no job control" not in transcript
    checks["arithmetic"] = send(b"echo result=$((6 * 7))\r", b"result=42")
    # Readline: Tab completes a command name, and Up recalls the previous line.
    # Completion adds a space after "echo", so the echoed line has two. The prompt was already
    # printed, so look for the line itself.
    checks["Tab completes a command"] = send(b"ech\t result=tab\r", b"echo  result=tab")
    checks["Up recalls history"] = send(b"\x1b[A\r", b"echo  result=tab")
    checks["Loam tools are on PATH"] = send(b"git --version\r", b"git version 2.54.0")
    # Ctrl-C stops a foreground command and leaves the shell running.
    os.write(fd, b"sleep 30\r")
    read_for(1.0)
    checks["Ctrl-C interrupts and the shell survives"] = send(b"\x03", PROMPT, 5) and send(
        b"echo after=$?\r", b"after=130")
    checks["background job is listed"] = send(b"sleep 30 &\r", PROMPT) and send(
        b"jobs\r", b"Running") and send(b"kill %1\r", PROMPT)
    # Switch to Android's own shell and come back.
    checks["Android shell starts from bash"] = send(
        b"/system/bin/sh\r", b"$ ") and send(b"echo shell=${KSH_VERSION%% *}\r", b"shell=@(#)MIRBSD")
    checks["exit returns to bash"] = send(b"exit\r", PROMPT) and send(
        b"echo back=${BASH_VERSINFO[0]}\r", b"back=5")
    os.write(fd, b"exit 3\r")
    read_for(3.0)
    done, status = os.waitpid(pid, os.WNOHANG)
    if not done:
        os.kill(pid, 9)
        os.waitpid(pid, 0)
    checks["exit 3 ends bash with status 3"] = bool(done) and os.waitstatus_to_exitcode(status) == 3

    if transcript_file:
        with open(transcript_file, "wb") as out:
            out.write(bytes(transcript))
    for name, passed in checks.items():
        print(("PASS  " if passed else "FAIL  ") + name)
    sys.exit(0 if all(checks.values()) else 1)


if __name__ == "__main__":
    main()
