package io.github.iamwilmar.mhriseport;

import android.content.Context;
import android.content.SharedPreferences;

/** Opt-in LAN diagnostics, collected only while the game activity is foregrounded. */
final class RiseLanDiagnosticsModule extends RiseOptionalModules.Module {
    private static final String PREF_ENABLED = "lan_diagnostics_enabled";
    private SharedPreferences prefs;
    private LanDiagnosticsProbe probe;
    private boolean enabled, foreground, closed;

    @Override void load(SharedPreferences prefs) {
        this.prefs = prefs;
        enabled = prefs.getBoolean(PREF_ENABLED, false);
    }

    @Override void attach(Context context) {
        if (closed) return;
        if (probe != null) probe.close();
        Context app = context.getApplicationContext();
        probe = new LanDiagnosticsProbe(app);
        updateCollection();
    }

    @Override void settings(RiseOptionalModules.Menu ui, int page) {
        if (page != 11) return;
        ui.toggle(ui.tr("LAN diagnostics", "局域网诊断日志"),
                ui.tr("Record Wi-Fi and network connectivity/activity to the app-private lan-diagnostics.log while the game is in the foreground.",
                        "游戏在前台时，将 Wi-Fi、网络连接和流量活动记录到应用私有文件 lan-diagnostics.log。"),
                () -> enabled ? 1 : 0, value -> {
                    enabled = value != 0;
                    if (prefs != null) prefs.edit().putBoolean(PREF_ENABLED, enabled).apply();
                    updateCollection();
                });
    }

    @Override void foreground(boolean active) {
        foreground = active;
        updateCollection();
    }

    @Override void restoreDefaults() {
        enabled = false;
        if (prefs != null) prefs.edit().putBoolean(PREF_ENABLED, false).apply();
        updateCollection();
    }

    @Override void close() {
        foreground = false;
        closed = true;
        if (probe != null) probe.close();
        probe = null;
    }

    private void updateCollection() {
        if (probe == null || closed) return;
        if (enabled && foreground) probe.start();
        else probe.stop();
    }
}
