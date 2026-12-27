# LAN diagnostics

## Implemented

- Collection is opt-in through **Debug → LAN diagnostics** and runs only while the game activity is resumed and focused. Pause/focus loss stops it; resume/focus regain restarts it without changing the saved switch.
- Generic input resets (including touch release and menu opening) do not turn diagnostics off. **Restore default settings** explicitly disables the switch and stops collection.
- The Java probe records Wi-Fi state and signal changes, connectivity capabilities and link changes, and app-UID traffic deltas. It writes to app-private `files/lan-diagnostics.log` and rotates one backup at 1 MiB.
- `LanDiagnosticsProbe.nativeRecord(boolean)` is the JNI entrypoint in `runtime/src/nnsdk/ldn.cpp`. It records live LDN state, active link count, host peer joins/leaves, station disconnect reason, and aggregate LDN DATA packets and payload bytes. The diagnostics worker samples every 10 seconds and ends native collection on stop.
- Native records contain state labels and aggregate counts only; they omit IP/MAC addresses, ports, player names, and game packet contents. Network threads update aggregates only and do not perform file I/O. Java diagnostics omit raw SSID/BSSID and IP addresses.
- Both report entry points include `lan-diagnostics.log` and `.1` only while the optional module is present and its switch is enabled. Turning it off, restoring defaults, or removing the module excludes LAN history from new reports without deleting the app-private history. Reports are saved to Downloads.

## Host regression coverage

Local checks cover log sanitization, rotation, size limits, write failures, and log preservation. They verify that reports include logs only when the module is present and enabled.

## Unverified

- The host check does not exercise JNI on a device, Android network callbacks or live LDN event counts.
- Java app-UID traffic totals include all app traffic. Native byte totals count LDN DATA payloads aggregated per successful send/delivery.
