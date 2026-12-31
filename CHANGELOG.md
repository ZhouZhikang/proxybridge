# Changelog

## 1.1.1

- **adb self-healing**: when the adb server goes stale (`no route to host` / `offline`),
  `ensureADBConnection()` now transparently runs `kill-server` → `start-server` → `connect`
  and retries the operation once. The device guard recovers on its own after a TV sleep or a
  Mac IP change without manual intervention.
- `readDeviceProxy()` no longer mistakes adb error text for a proxy value; only `host:port`,
  `:0` and `null` are accepted.

## 1.1.0

- **Per-domain direct bypass**: `CONNECT` targets matching `bypassHosts` are dialed directly
  instead of being handed to the upstream proxy. Fixes Chinese sites (Bilibili, …) that load
  poorly or time out through an overseas tunnel while keeping everything else on the tunnel.
  Toggle from the menu (`域名直连分流`); list is configurable.
- `--serve` CLI mode: run the relay headless in the foreground (handy for containers/tests).
- `PROXYBRIDGE_LISTEN` / `PROXYBRIDGE_UPSTREAM_HOST` / `PROXYBRIDGE_UPSTREAM_PORT` env overrides.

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
