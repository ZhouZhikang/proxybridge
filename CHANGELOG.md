# Changelog

## 1.0.0

First public release.

- Menubar TCP relay: `0.0.0.0:18080` → local HTTP proxy (`127.0.0.1:15236` by default).
- Upstream auto-detection across common proxy ports.
- Real HTTP health probe through the relay (green only when the tunnel works).
- Optional adb device auto-config: push, re-push on LAN IP change, clear on quit.
- Self-healing guard for the device proxy (fast re-read + slow full probe).
- Live connection/byte statistics.
- CLI mode for scripting.
- Login item and sleep-prevention toggles.
