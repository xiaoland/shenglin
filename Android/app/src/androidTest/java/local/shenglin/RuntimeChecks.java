package local.shenglin;

import static uniffi.shenglin_core.QuietDemand.*;

import android.app.Activity;
import android.app.ActivityManager;
import android.app.Instrumentation;
import android.content.Context;
import android.content.ContextWrapper;
import android.content.Intent;
import android.content.res.Configuration;
import android.media.AudioManager;
import android.os.Bundle;
import java.io.File;
import java.nio.charset.StandardCharsets;
import java.util.Arrays;
import java.util.Locale;
import uniffi.shenglin_core.RustPairingInitiator;
import uniffi.shenglin_core.RustPairingResponder;
import uniffi.shenglin_core.CoreException;

/** Runs on an installed APK, including the real Rust UniFFI library and Android Keystore. */
public final class RuntimeChecks extends Instrumentation {
    private String mode;
    @Override public void onCreate(Bundle arguments) { super.onCreate(arguments); mode = arguments == null ? null : arguments.getString("mode"); start(); }
    @Override public void onStart() {
        Bundle result = new Bundle();
        try {
            if ("language-picker".equals(mode)) {
                checkLanguagePicker();
                result.putString("stream", "Compose language switching, persistence and reset passed");
                finish(Activity.RESULT_OK, result);
                return;
            }
            if ("localization".equals(mode)) {
                checkLanguage("en-US", "Shenglin", "Settings", "Connected: 1 of 2 paired");
                checkLanguage("zh-CN", "声邻", "设置", "已连接 1 台，共配对 2 台");
                checkLanguage("zh-SG", "声邻", "设置", "已连接 1 台，共配对 2 台");
                checkLanguage("zh-TW", "聲鄰", "設定", "已連線 1 台，共配對 2 台");
                checkLanguage("zh-HK", "聲鄰", "設定", "已連線 1 台，共配對 2 台");
                checkLanguage("fr-FR", "Shenglin", "Settings", "Connected: 1 of 2 paired");
                result.putString("stream", "Language matching and formatted resources passed");
                finish(Activity.RESULT_OK, result);
                return;
            }
            if ("audio-scope".equals(mode)) {
                LinkChecksKt.checkLinks(this, true);
                result.putString("stream", "暂停协同时配对、默认关闭、扬声器独立探测、输入列表与未选输入拒绝通过");
                finish(Activity.RESULT_OK, result);
                return;
            }
            if ("links".equals(mode)) {
                LinkChecksKt.checkLinks(this, false);
                result.putString("stream", "搜索恢复、配对、授权撤销、暂停释放、重连、多设备共用搜索和逐台移除通过\n");
                finish(Activity.RESULT_OK, result);
                return;
            }
            if ("microphone".equals(mode) || "speaker".equals(mode)) {
                AudioRuntimeChecks.run(this, result, "speaker".equals(mode));
                finish(Activity.RESULT_OK, result);
                return;
            }
            Context context = getTargetContext();
            Context isolated = new ContextWrapper(context) {
                @Override public File getNoBackupFilesDir() {
                    File directory = new File(super.getNoBackupFilesDir(), "runtime-check");
                    if (!directory.isDirectory() && !directory.mkdirs()) throw new IllegalStateException("test directory");
                    return directory;
                }
            };
            SecureStore store = new SecureStore(isolated);
            byte[] data = "测试配对密钥记录".getBytes(StandardCharsets.UTF_8);
            store.write(data);
            require(Arrays.equals(data, new SecureStore(isolated).read()), "Keystore round trip");
            File primary = new File(isolated.getNoBackupFilesDir(), "peers.enc");
            File backup = new File(primary.getPath() + ".bak");
            require(primary.renameTo(backup), "simulate interrupted legacy AtomicFile write");
            require(Arrays.equals(data, new SecureStore(isolated).read()), "AtomicFile backup recovery");
            try (var initiator = new RustPairingInitiator("123456", "安卓甲", "android", 100);
                 var responder = new RustPairingResponder(initiator.startFrame(), "123456", "安卓乙", "Android", "android", 100)) {
                var confirm = initiator.receiveOffer(responder.offerFrame(), 101);
                var finish = responder.receiveConfirm(confirm, 102);
                require(Arrays.equals(initiator.receiveFinish(finish, 103), responder.confirmedKey()), "native SPAKE2 round trip");
            }
            android.bluetooth.BluetoothAdapter adapter = context.getSystemService(android.bluetooth.BluetoothManager.class).getAdapter();
            String bluetooth = "无蓝牙适配器";
            if (adapter != null && (android.os.Build.VERSION.SDK_INT < 31 || context.checkSelfPermission(android.Manifest.permission.BLUETOOTH_CONNECT) == android.content.pm.PackageManager.PERMISSION_GRANTED))
                bluetooth = "蓝牙开启=" + adapter.isEnabled() + ", 多广告支持=" + adapter.isMultipleAdvertisementSupported() + ", BLE外设广告器=" + (adapter.getBluetoothLeAdvertiser() != null);
            result.putString("bluetooth", bluetooth);
            AudioManager audio = context.getSystemService(AudioManager.class);
            require(audio.getActiveRecordingConfigurations() != null, "anonymous recording query");
            int originalVolume = audio.getStreamVolume(AudioManager.STREAM_MUSIC);
            VolumeController volume = new VolumeController(context, audio);
            try {
                volume.update(AUTOMATIC, false, 0);
                require(audio.getStreamVolume(AudioManager.STREAM_MUSIC) == 0, "actual media volume reduction: " + volume.result());
            } finally { volume.update(IDLE, false, 0); }
            require(audio.getStreamVolume(AudioManager.STREAM_MUSIC) == originalVolume, "actual media volume recovery");
            Activity activity = startActivitySync(new Intent(context, MainActivity.class).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK));
            runOnMainSync(() -> context.startForegroundService(new Intent(context, PeerService.class)));
            waitForIdleSync();
            require(activity != null && !activity.isFinishing(), "activity launch");
            ActivityManager manager = context.getSystemService(ActivityManager.class);
            require(manager.getAppTasks().stream().map(ActivityManager.AppTask::getTaskInfo)
                    .anyMatch(task -> task.id == activity.getTaskId()
                            && (task.baseIntent.getFlags() & Intent.FLAG_ACTIVITY_EXCLUDE_FROM_RECENTS) != 0),
                    "main task excluded from Recents");
            boolean foreground = false;
            for (int attempt = 0; attempt < 20 && !foreground; attempt++) {
                for (ActivityManager.RunningServiceInfo info : manager.getRunningServices(50))
                    if (info.service.getClassName().equals(PeerService.class.getName()) && info.foreground) foreground = true;
                if (!foreground) android.os.SystemClock.sleep(100);
            }
            require(foreground, "connectedDevice foreground service running");
            android.content.SharedPreferences preferences = context.getSharedPreferences("preferences", Context.MODE_PRIVATE);
            String originalScope = preferences.getString("networkScope", null);
            clickText(activity.getString(R.string.settings));
            if (!"lan".equals(preferences.getString("networkScope", null))) clickText(activity.getString(R.string.same_lan));
            require("lan".equals(preferences.getString("networkScope", null)), "LAN choice saved from Compose UI");
            clickText(activity.getString(R.string.same_wifi));
            require("wifi".equals(preferences.getString("networkScope", null)), "Wi-Fi choice saved independently");
            if ("lan".equals(originalScope)) clickText(activity.getString(R.string.same_lan));
            if (originalScope == null) preferences.edit().remove("networkScope").commit();
            clickText(activity.getString(R.string.home));
            result.putString("stream", bluetooth + "\nKeystore、Rust SPAKE2、匿名录音查询、真实媒体降音量/恢复、Activity/前台服务、Compose 导航与网络条件保存通过\n");
            finish(Activity.RESULT_OK, result);
        } catch (Throwable error) {
            result.putString("stream", android.util.Log.getStackTraceString(error));
            finish(Activity.RESULT_CANCELED, result);
        }
    }
    private void checkLanguagePicker() {
        Context context = getTargetContext();
        AppLanguage original = AppLanguage.current(context);
        Activity activity = startActivitySync(new Intent(context, MainActivity.class).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK));
        String initial = activity.getString(R.string.language);
        clickText(activity.getString(R.string.settings));
        try {
            clickText(initial);
            clickText("English");
            clickText("Language");
            require(AppLanguage.current(context) == AppLanguage.English, "English saved");
            clickText("繁體中文");
            clickText("語言");
            require(AppLanguage.current(context) == AppLanguage.Traditional, "Traditional saved");
            clickText("简体中文");
            clickText("语言");
            require(AppLanguage.current(context) == AppLanguage.Simplified, "Simplified saved");
            clickText("跟随系统");
            require(AppLanguage.current(context) == AppLanguage.System, "system reset");
        } finally {
            if (AppLanguage.current(context) != original) {
                runOnMainSync(() -> original.select(activity));
            }
        }
    }

    private void checkLanguage(String tag, String name, String settings, String summary) {
        Configuration config = new Configuration();
        config.setLocale(Locale.forLanguageTag(tag));
        Context context = getTargetContext().createConfigurationContext(config);
        require(name.equals(context.getString(R.string.app_name)), tag + " app");
        require(settings.equals(context.getString(R.string.settings)), tag + " settings");
        String wrongCode = UiMessageKt.errorText(context, new CoreException.WrongCode(), R.string.try_again);
        require(wrongCode.equals(context.getString(R.string.wrong_code)), tag + " pairing error");
        String actual = context.getString(R.string.connection_summary, 1, 2);
        require(summary.equals(actual), tag + " summary: " + actual);
        require(context.getString(R.string.volume_limit, 25).endsWith("25%"), tag + " volume");
        require(context.getString(R.string.unpair_name, "A%2$s小明").contains("A%2$s小明"), tag + " name");
    }

    private void clickText(String label) {
        for (int attempt = 0; attempt < 25; attempt++) {
            android.view.accessibility.AccessibilityNodeInfo root = getUiAutomation().getRootInActiveWindow();
            if (root != null) {
                for (android.view.accessibility.AccessibilityNodeInfo node : findNodes(root, label)) {
                    android.view.accessibility.AccessibilityNodeInfo target = node;
                    while (target != null && !target.isClickable()) target = target.getParent();
                    if (target != null && target.performAction(android.view.accessibility.AccessibilityNodeInfo.ACTION_CLICK)) {
                        android.os.SystemClock.sleep(300); waitForIdleSync(); return;
                    }
                }
            }
            android.os.SystemClock.sleep(100);
        }
        throw new AssertionError("Compose action not found: " + label + " tree=" + describe(getUiAutomation().getRootInActiveWindow()));
    }
    private String describe(android.view.accessibility.AccessibilityNodeInfo node) {
        if (node == null) return "null";
        StringBuilder text = new StringBuilder("[" + node.getText() + "," + node.getContentDescription() + ",click=" + node.isClickable() + "]");
        for (int i = 0; i < node.getChildCount(); i++) text.append(describe(node.getChild(i)));
        return text.toString();
    }
    private java.util.List<android.view.accessibility.AccessibilityNodeInfo> findNodes(android.view.accessibility.AccessibilityNodeInfo node, String label) {
        java.util.List<android.view.accessibility.AccessibilityNodeInfo> result = new java.util.ArrayList<>();
        if (node.getText() != null && node.getText().toString().contains(label)) result.add(node);
        for (int index = 0; index < node.getChildCount(); index++) {
            android.view.accessibility.AccessibilityNodeInfo child = node.getChild(index);
            if (child != null) result.addAll(findNodes(child, label));
        }
        return result;
    }
    private static void require(boolean value, String message) { if (!value) throw new AssertionError(message); }
}
