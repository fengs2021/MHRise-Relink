package io.github.iamwilmar.mhriseport;

import android.content.Context;
import android.net.ConnectivityManager;
import android.net.LinkProperties;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.net.NetworkRequest;
import android.net.TrafficStats;
import android.net.wifi.SupplicantState;
import android.net.wifi.WifiInfo;
import android.net.wifi.WifiManager;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.Process;
import android.util.Log;
import java.io.File;
import java.util.HashMap;
import java.util.Map;

/** Samples Wi-Fi, connectivity, and LDN activity without changing game networking. */
final class LanDiagnosticsProbe {
    private static final String TAG = "LanDiagnostics";
    private static final long SAMPLE_INTERVAL_MS = 10_000;
    private static native String nativeRecord(boolean active);
    private final ConnectivityManager connectivity;
    private final WifiManager wifi;
    private final LanDiagnosticsLog log;
    private final Map<String, Integer> accessPoints = new HashMap<>();
    private volatile boolean running;
    private volatile long session;
    private HandlerThread thread;
    private Handler handler;
    private ConnectivityManager.NetworkCallback wifiCallback;
    private ConnectivityManager.NetworkCallback defaultCallback;
    private boolean registeredWifi, registeredDefault;
    private String lastWifi;
    private int lastRssi = -127, lastLinkSpeed = Integer.MIN_VALUE;
    private long lastRx = -1, lastTx = -1;
    private boolean trafficUnavailable, logUnavailable, nativeActive, nativeUnavailable;

    LanDiagnosticsProbe(Context context) {
        Context app = context.getApplicationContext();
        connectivity = (ConnectivityManager) app.getSystemService(Context.CONNECTIVITY_SERVICE);
        wifi = (WifiManager) app.getSystemService(Context.WIFI_SERVICE);
        log = new LanDiagnosticsLog(new File(app.getFilesDir(), "lan-diagnostics.log"));
    }

    synchronized void start() {
        if (running) return;
        running = true;
        long currentSession = ++session;
        lastWifi = null;
        lastRssi = -127;
        lastLinkSpeed = Integer.MIN_VALUE;
        lastRx = lastTx = -1;
        trafficUnavailable = false;
        nativeActive = nativeUnavailable = false;
        accessPoints.clear();
        thread = new HandlerThread("LAN diagnostics");
        thread.start();
        handler = new Handler(thread.getLooper());
        append("diagnostics started");
        if (connectivity == null) {
            append("connectivity service unavailable");
        } else {
            defaultCallback = new NetworkEvents("default", currentSession);
            wifiCallback = new NetworkEvents("wifi", currentSession);
            try {
                connectivity.registerDefaultNetworkCallback(defaultCallback, handler);
                registeredDefault = true;
            } catch (RuntimeException error) {
                append("default network callback registration failed: " + error.getClass().getSimpleName());
            }
            try {
                NetworkRequest request = new NetworkRequest.Builder()
                        .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
                        .removeCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                        .build();
                connectivity.registerNetworkCallback(request, wifiCallback, handler);
                registeredWifi = true;
            } catch (RuntimeException error) {
                append("Wi-Fi network callback registration failed: " + error.getClass().getSimpleName());
            }
        }
        Runnable sample = new Runnable() {
            @Override public void run() {
                if (!isCurrent(currentSession)) return;
                sampleWifi(currentSession);
                sampleTraffic(currentSession);
                synchronized (LanDiagnosticsProbe.this) {
                    if (!isCurrent(currentSession)) return;
                    if (!nativeActive && !nativeUnavailable) {
                        try {
                            System.loadLibrary("nnsdk");
                            nativeActive = appendNative(true);
                        } catch (LinkageError | RuntimeException error) {
                            append("native LDN diagnostics unavailable: " + error.getClass().getSimpleName());
                            nativeUnavailable = true;
                        }
                    } else if (nativeActive) appendNative(true);
                    if (isCurrent(currentSession)) handler.postDelayed(this, SAMPLE_INTERVAL_MS);
                }
            }
        };
        handler.post(sample);
    }

    synchronized void stop() {
        if (!running) return;
        running = false;
        ++session;
        if (nativeActive) {
            nativeActive = false;
            appendNative(false);
        }
        Handler oldHandler = handler;
        if (oldHandler != null) oldHandler.removeCallbacksAndMessages(null);
        if (connectivity != null) {
            if (registeredWifi) unregister(wifiCallback, "Wi-Fi");
            if (registeredDefault) unregister(defaultCallback, "default");
        }
        registeredWifi = registeredDefault = false;
        wifiCallback = defaultCallback = null;
        accessPoints.clear();
        append("diagnostics stopped");
        HandlerThread oldThread = thread;
        handler = null;
        thread = null;
        if (oldThread != null) oldThread.quitSafely();
    }

    void close() { stop(); }

    private void unregister(ConnectivityManager.NetworkCallback callback, String scope) {
        try {
            connectivity.unregisterNetworkCallback(callback);
        } catch (RuntimeException error) {
            append(scope + " network callback unregister failed: " + error.getClass().getSimpleName());
        }
    }

    private boolean isCurrent(long expected) { return running && session == expected; }

    private boolean appendNative(boolean active) {
        try {
            String record = nativeRecord(active);
            if (record != null && !record.isEmpty()) append(record);
            return true;
        } catch (LinkageError | RuntimeException error) {
            append("native LDN diagnostics unavailable: " + error.getClass().getSimpleName());
            nativeUnavailable = true;
            nativeActive = false;
            return false;
        }
    }

    private void sampleWifi(long currentSession) {
        if (!isCurrent(currentSession)) return;
        try {
            if (wifi == null) {
                wifiUnavailable(currentSession, "service unavailable");
                return;
            }
            int state = wifi.getWifiState();
            WifiInfo info = wifi.getConnectionInfo();
            if (info == null) {
                wifiUnavailable(currentSession, "connection information unavailable");
                return;
            }
            String bssid;
            try { bssid = info.getBSSID(); }
            catch (SecurityException redacted) { bssid = null; }
            String ap = apId(bssid, currentSession);
            SupplicantState supplicant = info.getSupplicantState();
            int frequency = info.getFrequency();
            int rssi = info.getRssi();
            int linkSpeed = info.getLinkSpeed();
            String key = wifiStateName(state) + "|" + String.valueOf(supplicant) + "|" + ap + "|" + frequency;
            synchronized (this) {
                if (!isCurrent(currentSession)) return;
                if (!key.equals(lastWifi) || Math.abs(rssi - lastRssi) >= 8 || linkSpeed != lastLinkSpeed) {
                    append("wifi state=" + wifiStateName(state)
                            + " supplicant=" + String.valueOf(supplicant) + " ap=" + ap + " mhz=" + frequency
                            + " rssi_dbm=" + rssi + " link_mbps=" + linkSpeed);
                    lastWifi = key;
                    lastRssi = rssi;
                    lastLinkSpeed = linkSpeed;
                }
            }
        } catch (RuntimeException error) {
            wifiUnavailable(currentSession, error.getClass().getSimpleName());
        }
    }

    private synchronized void wifiUnavailable(long currentSession, String reason) {
        if (isCurrent(currentSession) && !("unavailable|" + reason).equals(lastWifi)) {
            append("Wi-Fi status unavailable: " + reason);
            lastWifi = "unavailable|" + reason;
        }
    }

    private synchronized String apId(String bssid, long currentSession) {
        if (!isCurrent(currentSession)) return "unavailable";
        if (bssid == null || bssid.isEmpty() || "02:00:00:00:00:00".equalsIgnoreCase(bssid)) return "unavailable";
        Integer id = accessPoints.get(bssid);
        if (id == null) {
            id = accessPoints.size() + 1;
            accessPoints.put(bssid, id);
        }
        return Integer.toString(id);
    }

    private static String wifiStateName(int state) {
        switch (state) {
            case WifiManager.WIFI_STATE_DISABLED: return "DISABLED";
            case WifiManager.WIFI_STATE_DISABLING: return "DISABLING";
            case WifiManager.WIFI_STATE_ENABLED: return "ENABLED";
            case WifiManager.WIFI_STATE_ENABLING: return "ENABLING";
            default: return "UNKNOWN";
        }
    }

    private void sampleTraffic(long currentSession) {
        if (!isCurrent(currentSession)) return;
        long rx, tx;
        try {
            rx = TrafficStats.getUidRxBytes(Process.myUid());
            tx = TrafficStats.getUidTxBytes(Process.myUid());
        } catch (RuntimeException error) {
            synchronized (this) {
                if (!isCurrent(currentSession)) return;
                if (!trafficUnavailable) append("UID traffic counters unavailable: " + error.getClass().getSimpleName());
                trafficUnavailable = true;
                lastRx = lastTx = -1;
            }
            return;
        }
        if (rx < 0 || tx < 0) {
            synchronized (this) {
                if (!isCurrent(currentSession)) return;
                if (!trafficUnavailable) append("UID traffic counters unavailable");
                trafficUnavailable = true;
                lastRx = lastTx = -1;
            }
            return;
        }
        synchronized (this) {
            if (!isCurrent(currentSession)) return;
            if (trafficUnavailable) append("UID traffic counters available");
            trafficUnavailable = false;
            if (lastRx >= 0 && lastTx >= 0) {
                long received = rx >= lastRx ? rx - lastRx : -1;
                long sent = tx >= lastTx ? tx - lastTx : -1;
                if (received < 0 || sent < 0) append("UID traffic counters reset");
                else if (received != 0 || sent != 0)
                    append("traffic uid_rx_delta_bytes=" + received + " uid_tx_delta_bytes=" + sent);
            }
            lastRx = rx;
            lastTx = tx;
        }
    }

    private final class NetworkEvents extends ConnectivityManager.NetworkCallback {
        private final String scope;
        private final long ownerSession;
        NetworkEvents(String scope, long ownerSession) { this.scope = scope; this.ownerSession = ownerSession; }
        @Override public void onAvailable(Network network) {
            event(network, "event=available");
        }
        @Override public void onCapabilitiesChanged(Network network, NetworkCapabilities caps) {
            event(network, "event=capabilities transports=" + transports(caps)
                    + " internet=" + caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                    + " validated=" + caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)
                    + " not_metered=" + caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED)
                    + " up_kbps=" + caps.getLinkUpstreamBandwidthKbps()
                    + " down_kbps=" + caps.getLinkDownstreamBandwidthKbps());
        }
        @Override public void onLinkPropertiesChanged(Network network, LinkProperties properties) {
            event(network, "event=link interface=" + clean(properties.getInterfaceName()) + " mtu=" + properties.getMtu());
        }
        @Override public void onLost(Network network) { event(network, "event=lost"); }
        private void event(Network network, String details) {
            appendIfCurrent(ownerSession, "network scope=" + scope + " id=" + network.getNetworkHandle() + " " + details);
        }
    }

    private static String transports(NetworkCapabilities caps) {
        StringBuilder out = new StringBuilder();
        addTransport(out, caps, NetworkCapabilities.TRANSPORT_WIFI, "wifi");
        addTransport(out, caps, NetworkCapabilities.TRANSPORT_CELLULAR, "cellular");
        addTransport(out, caps, NetworkCapabilities.TRANSPORT_ETHERNET, "ethernet");
        addTransport(out, caps, NetworkCapabilities.TRANSPORT_BLUETOOTH, "bluetooth");
        addTransport(out, caps, NetworkCapabilities.TRANSPORT_VPN, "vpn");
        return out.length() == 0 ? "other" : out.toString();
    }

    private static void addTransport(StringBuilder out, NetworkCapabilities caps, int type, String name) {
        if (!caps.hasTransport(type)) return;
        if (out.length() != 0) out.append(',');
        out.append(name);
    }

    private static String clean(String value) {
        return value == null || value.isEmpty() ? "unavailable" : value.replace('\r', '_').replace('\n', '_');
    }

    private synchronized void appendIfCurrent(long expected, String message) {
        if (isCurrent(expected)) append(message);
    }

    private synchronized void append(String message) {
        try {
            log.append(message);
            if (logUnavailable) Log.i(TAG, "LAN diagnostics logging resumed");
            logUnavailable = false;
        } catch (java.io.IOException | SecurityException error) {
            if (!logUnavailable) Log.w(TAG, "Cannot append diagnostics log", error);
            logUnavailable = true;
        }
    }
}
