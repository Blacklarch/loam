// SPDX-License-Identifier: GPL-3.0-only
package org.blacklarch.loam.smoke;

import android.app.Activity;
import android.os.Bundle;
import android.util.Log;
import android.widget.TextView;
import java.io.ByteArrayOutputStream;
import java.io.BufferedReader;
import java.io.File;
import java.io.IOException;
import java.io.InputStream;
import java.io.InputStreamReader;
import java.net.InetAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import java.util.Locale;
import java.util.zip.ZipEntry;
import java.util.zip.ZipInputStream;

public final class ProbeActivity extends Activity {
    private static final String TAG = "LoamSmoke";

    @Override protected void onCreate(Bundle state) {
        super.onCreate(state);
        TextView result = new TextView(this);
        setContentView(result);
        new Thread(() -> {
            try {
                String report = checkTools();
                Log.i(TAG, report);
                runOnUiThread(() -> result.setText(report));
            } catch (Exception error) {
                Log.e(TAG, "FAIL", error);
                runOnUiThread(() -> result.setText(error.toString()));
            }
        }, "loam-smoke").start();
    }

    private String checkTools() throws Exception {
        File tools = new File(getApplicationInfo().nativeLibraryDir);
        File state = new File(getFilesDir(), "loam");
        File repository = Files.createTempDirectory(getCacheDir().toPath(), "loam-git-").toFile();
        run(tools, state, repository, "activate", "git", "2.54.0");
        String version = run(tools, state, repository, "run", "git", "--version").trim();
        if (!version.equals("git version 2.54.0")) throw new IOException("Unexpected " + version);
        run(tools, state, repository, "run", "git", "init", "--quiet", "--template=");
        Files.write(new File(repository, "proof.txt").toPath(), "loam\n".getBytes(StandardCharsets.UTF_8));
        run(tools, state, repository, "run", "git", "add", "proof.txt");
        run(tools, state, repository, "run", "git", "-c", "user.name=Loam Smoke",
            "-c", "user.email=smoke@example.invalid", "commit", "--quiet", "-m", "Loam Android smoke");
        String subject = run(tools, state, repository, "run", "git", "log", "-1", "--format=%s").trim();
        if (!subject.equals("Loam Android smoke")) throw new IOException("Unexpected commit: " + subject);
        String report = "PASS uid=" + android.os.Process.myUid() + " " + version + " commit=" + subject;
        if (new File(tools, "libloam_curl_8.23.0.so").exists()) {
            report += checkExtraTools(tools, state, repository);
        }
        if (new File(tools, "libloam_git_2.54.0_git-remote-https.so").exists()) {
            report += checkHttps(tools, state);
        }
        if (new File(tools, "libloam_bash_5.3.20.so").exists()) {
            report += checkBash(tools, state, repository);
        }
        if (new File(tools, "libloam_less_710.so").exists()) {
            report += checkLess(tools, state, repository);
        }
        if (new File(tools, "libloam_ssh_10.6.2.so").exists()) {
            report += checkSsh(tools, state);
        }
        if (new File(tools, "libloam_nvim_0.11.6.so").exists()) {
            report += checkNeovim(tools, state, repository);
        }
        return report;
    }

    private String checkNeovim(File tools, File state, File cwd) throws Exception {
        Path runtime = new File(cwd, "nvim-runtime").toPath();
        Files.createDirectory(runtime);
        try (ZipInputStream zip = new ZipInputStream(getAssets().open("nvim-runtime.zip"))) {
            for (ZipEntry entry; (entry = zip.getNextEntry()) != null;) {
                Path file = runtime.resolve(entry.getName()).normalize();
                if (!file.startsWith(runtime)) throw new IOException("Invalid Neovim runtime path");
                if (entry.isDirectory()) {
                    Files.createDirectories(file);
                } else {
                    Files.createDirectories(file.getParent());
                    Files.copy(zip, file);
                }
            }
        }
        run(tools, state, cwd, "activate", "nvim", "0.11.6");
        String version = run(tools, state, cwd, "run", "nvim", "--version");
        if (!version.startsWith("NVIM v0.11.6")) throw new IOException("Unexpected Neovim build: " + version);
        run(tools, state, cwd, "run", "nvim", "--headless", "-u", "NONE", "-i", "NONE", "-n", "edit.lua",
            "-c", "lua assert(#vim.api.nvim_get_runtime_file('syntax/lua.vim', false) > 0)",
            "-c", "lua vim.api.nvim_buf_set_lines(0, 0, -1, false, {'loam neovim ok'})",
            "-c", "write", "-c", "quit");
        String actual = new String(Files.readAllBytes(new File(cwd, "edit.lua").toPath()), StandardCharsets.UTF_8);
        if (!actual.equals("loam neovim ok\n")) throw new IOException("Neovim did not write the expected file");
        return " nvim=0.11.6 runtime=PASS edit=PASS";
    }

    private String checkExtraTools(File tools, File state, File cwd) throws Exception {
        run(tools, state, cwd, "activate", "curl", "8.23.0");
        run(tools, state, cwd, "activate", "fastfetch", "2.54.0");

        String curl = run(tools, state, cwd, "run", "curl", "--version");
        if (!curl.startsWith("curl 8.23.0 ") || !curl.contains("OpenSSL")) {
            throw new IOException("Unexpected curl build: " + curl);
        }
        try (ServerSocket server = new ServerSocket(0, 1, InetAddress.getByName("127.0.0.1"))) {
            server.setSoTimeout(6000);
            Thread fixture = new Thread(() -> replyToCurl(server), "loam-http-fixture");
            fixture.start();
            String address = "http://127.0.0.1:" + server.getLocalPort() + "/";
            String response = run(tools, state, cwd, "run", "curl", "--noproxy", "*",
                "--fail", "--silent", "--show-error", "--max-time", "5", address);
            if (!response.equals("loam curl ok")) throw new IOException("Unexpected curl response: " + response);
            fixture.join(1000);
        }

        String fastfetch = run(tools, state, cwd, "run", "fastfetch", "--version");
        if (!fastfetch.contains("2.54.0")) throw new IOException("Unexpected Fastfetch build: " + fastfetch);
        String os = run(tools, state, cwd, "run", "fastfetch", "--format", "json", "--structure", "OS");
        if (!os.toLowerCase(Locale.ROOT).contains("android")) {
            throw new IOException("Fastfetch did not detect Android: " + os);
        }
        run(tools, state, cwd, "run", "git", "log", "-1", "--format=%s");
        return " curl=8.23.0 loopback=PASS fastfetch=2.54.0 android=PASS";
    }

    /** Needs network access to github.com. */
    private String checkHttps(File tools, File state) throws Exception {
        File cwd = Files.createTempDirectory(getCacheDir().toPath(), "loam-https-").toFile();
        String bundle = run(tools, state, cwd, "certificates").trim();
        String pem = new String(Files.readAllBytes(new File(bundle).toPath()), StandardCharsets.US_ASCII);
        int certificates = pem.split("-----BEGIN CERTIFICATE-----", -1).length - 1;
        if (certificates < 50) throw new IOException("Only " + certificates + " certificates in " + bundle);
        if (!new File(state, "bin/git-remote-https").exists()) throw new IOException("git-remote-https is not linked");

        String code = run(tools, state, cwd, "run", "curl", "--silent", "--show-error", "--max-time", "30",
            "--output", "/dev/null", "--write-out", "%{http_code}", "https://github.com").trim();
        if (!code.equals("200")) throw new IOException("curl https://github.com returned " + code);
        String remote = "https://github.com/octocat/Hello-World.git";
        String head = run(tools, state, cwd, "run", "git", "ls-remote", remote, "HEAD");
        if (!head.matches("[0-9a-f]{40}\tHEAD\n")) throw new IOException("Unexpected ls-remote: " + head);
        run(tools, state, cwd, "run", "git", "clone", "--quiet", "--depth", "1", remote, "hello");
        if (!new File(cwd, "hello/README").isFile()) throw new IOException("Clone has no README");

        // Verification must be enforced: with no trusted certificates both tools refuse.
        File empty = new File(cwd, "empty.pem");
        Files.write(empty.toPath(), new byte[0]);
        Result curl = execute(empty, tools, state, cwd, "run", "curl", "--silent", "--max-time", "30",
            "--output", "/dev/null", "https://github.com");
        if (curl.status != 60 && curl.status != 77) {
            throw new IOException("curl with no trusted certificates exited " + curl.status);
        }
        Result git = execute(empty, tools, state, cwd, "run", "git", "ls-remote", remote, "HEAD");
        if (git.status == 0 || !git.text.contains("certificate")) {
            throw new IOException("git with no trusted certificates: " + git.status + " " + git.text);
        }
        return " https: certificates=" + certificates + " curl=200 ls-remote=PASS clone=PASS untrusted=REJECTED";
    }

    private String checkBash(File tools, File state, File cwd) throws Exception {
        run(tools, state, cwd, "activate", "bash", "5.3.20");
        String version = run(tools, state, cwd, "run", "bash", "--version");
        if (!version.startsWith("GNU bash, version 5.3.20(")) throw new IOException("Unexpected bash: " + version);
        // A here-document larger than a pipe buffer goes through a temporary file in TMPDIR.
        StringBuilder big = new StringBuilder();
        for (int line = 0; line < 2000; line++) big.append("loam here-document line ").append(line % 10).append("0123456789\n");
        String script = "set -euo pipefail\n"
            + "export TMPDIR=\"$1\"\n"
            + "declare -A colours=([leaf]=green)\n"
            + "words=(alpha beta)\n"
            + "[[ ${colours[leaf]} == green && ${#words[@]} -eq 2 ]]\n"
            + "read -r line < <(printf 'loam\\n')\n"
            + "[[ $line == loam ]]\n"
            + "home=~\n"
            + "[[ $home == \"$HOME\" ]] || { echo \"tilde=$home\"; exit 1; }\n"
            + "[[ $(command -pv ls) == /system/bin/ls ]] || { echo \"command -p: $(command -pv ls)\"; exit 1; }\n"
            + "big=$(cat <<'EOF'\n" + big + "EOF\n)\n"
            + "[[ ${#big} -eq " + (big.length() - 1) + " ]] || { echo \"here-document=${#big}\"; exit 1; }\n"
            + "git --version > /dev/null\n"
            + "printf 'bash ok %s\\n' \"$BASH_VERSION\"\n";
        Files.write(new File(cwd, "check.bash").toPath(), script.getBytes(StandardCharsets.UTF_8));
        String result = run(tools, state, cwd, "run", "bash", "check.bash", getCacheDir().getAbsolutePath()).trim();
        if (!result.equals("bash ok 5.3.20(1)-release")) throw new IOException("bash script: " + result);
        return " bash=5.3.20 script=PASS";
    }

    private String checkLess(File tools, File state, File cwd) throws Exception {
        run(tools, state, cwd, "activate", "less", "710");
        String version = run(tools, state, cwd, "run", "less", "--version");
        if (!version.startsWith("less 710")) throw new IOException("Unexpected less: " + version);
        // Without a terminal on stdout, less copies its input like cat.
        Files.write(new File(cwd, "page.txt").toPath(), "loam less ok\n".getBytes(StandardCharsets.UTF_8));
        String page = run(tools, state, cwd, "run", "less", "page.txt");
        if (!page.equals("loam less ok\n")) throw new IOException("Unexpected less output: " + page);
        return " less=710";
    }

    /** Needs network access to github.com on port 22. */
    private String checkSsh(File tools, File state) throws Exception {
        File cwd = Files.createTempDirectory(getCacheDir().toPath(), "loam-ssh-").toFile();
        run(tools, state, cwd, "activate", "ssh", "10.6.2");
        for (String command : new String[] {"ssh", "ssh-keygen", "ssh-add", "ssh-agent", "scp", "sftp"}) {
            if (!new File(state, "bin/" + command).exists()) throw new IOException(command + " is not linked");
        }
        String version = run(tools, state, cwd, "run", "ssh", "-V").trim();
        if (!version.startsWith("OpenSSH_10.6p2")) throw new IOException("Unexpected ssh: " + version);

        run(tools, state, cwd, "run", "ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", "loam-smoke", "-f", "key");
        String publicKey = new String(Files.readAllBytes(new File(cwd, "key.pub").toPath()), StandardCharsets.US_ASCII);
        if (!publicKey.startsWith("ssh-ed25519 ")) throw new IOException("Unexpected public key: " + publicKey);
        String mode = java.nio.file.attribute.PosixFilePermissions.toString(
            Files.getPosixFilePermissions(new File(cwd, "key").toPath()));
        if (!mode.equals("rw-------")) throw new IOException("Private key mode is " + mode);

        // ~ must mean $HOME. Bionic's passwd entry for an app has a different home directory.
        String home = getFilesDir().getAbsolutePath();
        String config = run(tools, state, cwd, "run", "ssh", "-G", "example.invalid");
        if (!config.contains("userknownhostsfile " + home + "/.ssh/known_hosts ")) {
            throw new IOException("ssh does not use $HOME: " + config);
        }

        // A full handshake with github.com: the throwaway key is not registered, so the server
        // must refuse it after key exchange and host key checks.
        String key = new File(cwd, "key").getAbsolutePath();
        String options = "-o BatchMode=yes -o ConnectTimeout=20 -o StrictHostKeyChecking=accept-new -i " + key;
        Result ssh = execute(null, tools, state, cwd, "run", "ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=20",
            "-o", "StrictHostKeyChecking=accept-new", "-i", key, "-T", "git@github.com");
        if (ssh.status != 255 || !ssh.text.contains("Permission denied (publickey)")) {
            throw new IOException("ssh git@github.com: " + ssh.status + " " + ssh.text);
        }
        String knownHosts = new String(Files.readAllBytes(new File(home, ".ssh/known_hosts").toPath()),
            StandardCharsets.US_ASCII);
        if (!knownHosts.contains("github.com")) throw new IOException("github.com was not added to known_hosts");
        // Git and scp both start ssh by name through PATH.
        Result git = execute(null, tools, state, cwd, "run", "git", "-c", "core.sshCommand=ssh " + options,
            "ls-remote", "git@github.com:octocat/Hello-World.git");
        if (git.status == 0 || !git.text.contains("Permission denied (publickey)")) {
            throw new IOException("git over ssh: " + git.status + " " + git.text);
        }
        Result scp = execute(null, tools, state, cwd, "run", "scp", "-o", "BatchMode=yes", "-o", "ConnectTimeout=20",
            "-i", key, "key.pub", "git@github.com:loam-smoke");
        if (scp.status == 0 || !scp.text.contains("Permission denied (publickey)")) {
            throw new IOException("scp: " + scp.status + " " + scp.text);
        }
        return " ssh=10.6p2 keygen=PASS home=PASS github-handshake=PASS git-ssh=PASS scp=PASS";
    }

    private static void replyToCurl(ServerSocket server) {
        try (Socket connection = server.accept()) {
            connection.setSoTimeout(5000);
            BufferedReader reader = new BufferedReader(new InputStreamReader(
                connection.getInputStream(), StandardCharsets.US_ASCII));
            for (String line; (line = reader.readLine()) != null && !line.isEmpty();) {
                // Read through the request headers before returning the fixture body.
            }
            String response = "HTTP/1.1 200 OK\r\nContent-Length: 12\r\nConnection: close\r\n\r\nloam curl ok";
            connection.getOutputStream().write(response.getBytes(StandardCharsets.US_ASCII));
        } catch (IOException error) {
            Log.e(TAG, "Loopback fixture failed", error);
        }
    }

    private static final class Result {
        final int status;
        final String text;

        Result(int status, String text) {
            this.status = status;
            this.text = text;
        }
    }

    private String run(File tools, File state, File cwd, String... args) throws Exception {
        Result result = execute(null, tools, state, cwd, args);
        if (result.status != 0) {
            throw new IOException(Arrays.toString(args) + " exited " + result.status + "\n" + result.text);
        }
        return result.text;
    }

    /** Runs Loam; a non-null certificate file replaces the bundle Loam would choose. */
    private Result execute(File certificates, File tools, File state, File cwd, String... args) throws Exception {
        List<String> command = new ArrayList<>(Arrays.asList(
            new File(tools, "libloam_cli.so").getAbsolutePath(), tools.getAbsolutePath(), state.getAbsolutePath()));
        command.addAll(Arrays.asList(args));
        ProcessBuilder builder = new ProcessBuilder(command).directory(cwd).redirectErrorStream(true);
        builder.environment().put("HOME", getFilesDir().getAbsolutePath());
        File runtime = new File(cwd, "nvim-runtime");
        if (runtime.isDirectory()) {
            builder.environment().put("VIMRUNTIME", runtime.getAbsolutePath());
            builder.environment().put("TMPDIR", getCacheDir().getAbsolutePath());
            builder.environment().put("SHELL", "/system/bin/sh");
            builder.environment().put("TERM", "xterm-256color");
        }
        builder.environment().put("GIT_TERMINAL_PROMPT", "0");
        if (certificates != null) builder.environment().put("SSL_CERT_FILE", certificates.getAbsolutePath());
        Process child = builder.start();
        try (InputStream output = child.getInputStream()) {
            ByteArrayOutputStream collected = new ByteArrayOutputStream();
            byte[] buffer = new byte[4096];
            for (int size; (size = output.read(buffer)) != -1;) collected.write(buffer, 0, size);
            return new Result(child.waitFor(), collected.toString("UTF-8"));
        } finally {
            child.destroy();
        }
    }
}
