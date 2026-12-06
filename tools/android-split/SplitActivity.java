// SPDX-License-Identifier: GPL-3.0-only
package org.blacklarch.loam.split;

import android.app.Activity;
import android.app.PendingIntent;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.content.pm.ApplicationInfo;
import android.content.pm.PackageInfo;
import android.content.pm.PackageInstaller;
import android.os.Build;
import android.os.Bundle;
import android.util.Log;
import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.security.MessageDigest;
import java.util.Arrays;

/**
 * Prototype of a Loam marketplace inside an app: installs, removes and checks feature splits
 * that carry tools. Each action is an intent extra, and each result is a logcat line tagged
 * LoamSplit starting with RESULT.
 *
 *   am start -n org.blacklarch.loam.split/.SplitActivity --es action install --es url URL --es sha256 HEX
 *   am start -n org.blacklarch.loam.split/.SplitActivity --es action remove --es split less
 *   am start -n org.blacklarch.loam.split/.SplitActivity --es action update --es url URL,URL --es sha256 HEX,HEX
 *   am start -n org.blacklarch.loam.split/.SplitActivity --es action check
 *
 * url and sha256 take comma-separated lists, to install a base APK and its splits in one session.
 * Add --ez silent true to ask Android to install without a confirmation prompt.
 */
public final class SplitActivity extends Activity {
    private static final String TAG = "LoamSplit";
    private static final String STATUS = "org.blacklarch.loam.split.STATUS";

    // Android delivers installer results to this receiver. A PendingIntent for an activity would
    // be a background activity launch, which Android 16 blocks.
    private final BroadcastReceiver statusReceiver = new BroadcastReceiver() {
        @Override
        public void onReceive(Context context, Intent intent) {
            onStatus(intent);
        }
    };

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        registerReceiver(statusReceiver, new IntentFilter(STATUS), Context.RECEIVER_NOT_EXPORTED);
        Log.i(TAG, "started pid=" + android.os.Process.myPid());
        handle(getIntent());
    }

    @Override
    protected void onDestroy() {
        unregisterReceiver(statusReceiver);
        super.onDestroy();
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        handle(intent);
    }

    private void handle(Intent intent) {
        String action = intent.getStringExtra("action");
        if (action == null) return;
        new Thread(() -> {
            try {
                switch (action) {
                    case "install":
                        commit(intent, PackageInstaller.SessionParams.MODE_INHERIT_EXISTING, null);
                        break;
                    case "update":
                        commit(intent, PackageInstaller.SessionParams.MODE_FULL_INSTALL, null);
                        break;
                    case "remove":
                        commit(intent, PackageInstaller.SessionParams.MODE_INHERIT_EXISTING,
                            intent.getStringExtra("split"));
                        break;
                    case "check":
                        check();
                        break;
                    default:
                        Log.e(TAG, "RESULT FAIL unknown action " + action);
                }
            } catch (Exception error) {
                Log.e(TAG, "RESULT FAIL " + action + ": " + error, error);
            }
        }).start();
    }

    /** Downloads and verifies an APK, then installs it into this app, or removes a split. */
    private void commit(Intent intent, int mode, String removeSplit) throws Exception {
        PackageInstaller installer = getPackageManager().getPackageInstaller();
        PackageInstaller.SessionParams params = new PackageInstaller.SessionParams(mode);
        params.setAppPackageName(getPackageName());
        if (intent.getBooleanExtra("silent", false)) {
            params.setRequireUserAction(PackageInstaller.SessionParams.USER_ACTION_NOT_REQUIRED);
        }
        if (Build.VERSION.SDK_INT >= 34 && mode == PackageInstaller.SessionParams.MODE_INHERIT_EXISTING) {
            // Adding or removing a split need not restart the app that asked for it.
            params.setDontKillApp(true);
        }
        int id = installer.createSession(params);
        try (PackageInstaller.Session session = installer.openSession(id)) {
            if (removeSplit != null) {
                session.removeSplit(removeSplit);
            } else {
                String[] urls = intent.getStringExtra("url").split(",");
                String[] digests = intent.getStringExtra("sha256").split(",");
                for (int index = 0; index < urls.length; index++) {
                    byte[] apk = download(urls[index], digests[index]);
                    try (OutputStream out = session.openWrite("package-" + index + ".apk", 0, apk.length)) {
                        out.write(apk);
                        session.fsync(out);
                    }
                }
            }
            Intent status = new Intent(STATUS).setPackage(getPackageName());
            PendingIntent pending = PendingIntent.getBroadcast(this, id, status,
                PendingIntent.FLAG_MUTABLE | PendingIntent.FLAG_UPDATE_CURRENT);
            session.commit(pending.getIntentSender());
            Log.i(TAG, "committed session " + id);
        }
    }

    private void onStatus(Intent intent) {
        int status = intent.getIntExtra(PackageInstaller.EXTRA_STATUS, Integer.MIN_VALUE);
        String message = intent.getStringExtra(PackageInstaller.EXTRA_STATUS_MESSAGE);
        if (status == PackageInstaller.STATUS_PENDING_USER_ACTION) {
            Log.i(TAG, "PROMPT Android asks the user to confirm");
            Intent confirm = intent.getParcelableExtra(Intent.EXTRA_INTENT);
            startActivity(confirm.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK));
        } else if (status == PackageInstaller.STATUS_SUCCESS) {
            Log.i(TAG, "RESULT SUCCESS");
        } else {
            Log.e(TAG, "RESULT FAIL status=" + status + " " + message);
        }
    }

    private static byte[] download(String url, String sha256) throws Exception {
        HttpURLConnection connection = (HttpURLConnection) new URL(url).openConnection();
        ByteArrayOutputStream data = new ByteArrayOutputStream();
        try (InputStream in = connection.getInputStream()) {
            byte[] buffer = new byte[65536];
            for (int size; (size = in.read(buffer)) != -1;) data.write(buffer, 0, size);
        } finally {
            connection.disconnect();
        }
        byte[] apk = data.toByteArray();
        String digest = hex(MessageDigest.getInstance("SHA-256").digest(apk));
        if (!digest.equals(sha256)) throw new SecurityException("SHA-256 " + digest + " does not match the catalog");
        return apk;
    }

    /** Reports the installed splits and the tools Loam can run from them. */
    private void check() throws Exception {
        PackageInfo info = getPackageManager().getPackageInfo(getPackageName(), 0);
        ApplicationInfo app = info.applicationInfo;
        File tools = new File(app.nativeLibraryDir);
        String[] files = tools.list();
        if (files != null) Arrays.sort(files);
        String report = "versionCode=" + info.getLongVersionCode()
            + " splits=" + Arrays.toString(info.splitNames)
            + " toolDir=" + tools + " files=" + Arrays.toString(files)
            + " pid=" + android.os.Process.myPid();
        // As the app would on every start: relink if the app moved, and drop removed tools.
        File state = new File(getFilesDir(), "loam");
        File record = new File(state, ".tool-dir");
        boolean moved = record.exists()
            && !new String(java.nio.file.Files.readAllBytes(record.toPath()), "UTF-8").equals(tools.getPath());
        String refresh = run(tools, state, "refresh").trim().replace('\n', ',');
        report += " moved=" + moved + " refresh=[" + refresh + "]";
        boolean active = new File(state, "less.active").exists();
        if (new File(tools, "libloam_less_710.so").exists()) {
            if (!active) run(tools, state, "activate", "less", "710");
            report += " lessWasActive=" + active
                + " less=" + run(tools, state, "run", "less", "--version").split("\n")[0];
        }
        Log.i(TAG, "RESULT CHECK " + report);
    }

    private String run(File tools, File state, String... args) throws Exception {
        String[] command = new String[args.length + 3];
        command[0] = new File(tools, "libloam_cli.so").getPath();
        command[1] = tools.getPath();
        command[2] = state.getPath();
        System.arraycopy(args, 0, command, 3, args.length);
        Process child = new ProcessBuilder(command).redirectErrorStream(true).start();
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        try (InputStream in = child.getInputStream()) {
            byte[] buffer = new byte[4096];
            for (int size; (size = in.read(buffer)) != -1;) out.write(buffer, 0, size);
        }
        int status = child.waitFor();
        if (status != 0) throw new Exception(Arrays.toString(args) + " exited " + status + ": " + out);
        return out.toString("UTF-8");
    }

    private static String hex(byte[] bytes) {
        StringBuilder text = new StringBuilder();
        for (byte value : bytes) text.append(String.format("%02x", value));
        return text.toString();
    }
}
