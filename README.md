# ProxyBridge

**Share your Mac's local HTTP proxy with every device on your LAN — without exposing the proxy itself.**

[English](README.md) · [中文](README.zh-CN.md)

[![build](https://github.com/ZhouZhikang/proxybridge/actions/workflows/build.yml/badge.svg)](https://github.com/ZhouZhikang/proxybridge/actions/workflows/build.yml)
[![license](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

Menubar app · macOS 12+ · ~1,200 lines of Swift · no dependencies, no daemon, no root.

---

## The problem

Most desktop proxy clients (Clash, Surge, V2Ray, Shadowsocks GUI wrappers, corporate VPN agents…) listen **only on `127.0.0.1`**. That is deliberate — an open proxy on your LAN is a security hole. But it also means your TV, console, phone, or a headless box **cannot use the tunnel**, even though the Mac is right there on the same Wi-Fi.

ProxyBridge sits in between:

```
┌─────────────┐        ┌──────────────────────────────┐        ┌────────────────┐
│  TV / phone │  HTTP  │            Mac               │  HTTP  │  proxy client  │
│  192.168.1.x├───────►│ 0.0.0.0:18080 ──► 127.0.0.1:15236 ──────►│ (Clash/Veee/…) │
└─────────────┘        │        ProxyBridge           │        └───────┬────────┘
                       └──────────────────────────────┘                │
                                                                       ▼
                                                                  the internet
```

It is a **transparent TCP forwarder with a menu bar UI**: it accepts connections on `0.0.0.0:18080`, dials the loopback proxy, and pumps bytes both ways. It speaks no proxy protocol of its own — it just relays. Whatever HTTP proxy your client exposes at `127.0.0.1:15236` (the default; configurable) becomes reachable at `192.168.x.x:18080`.

## Features

- **Zero-config start** — launch it and the relay is up; quit it and the port is released. No launchd job, no background daemon.
- **Automatic upstream detection** — probes common local proxy ports (7890, 7891, 6152, 6153, 10809, 10808, 2080, 15236, 8888, 8080) and picks the first one that actually answers as an HTTP proxy.
- **Health checks, not just port checks** — a real HTTP request is sent *through the relay*; the menubar icon is green only when traffic genuinely reaches the internet.
- **Optional device auto-config (adb)** — if you point it at an Android device's IP, ProxyBridge can write `http_proxy` / `global_http_proxy` over adb: apply on start, re-apply when the Mac's LAN IP changes, and clear it on quit so the device falls back to a direct connection.
- **Self-healing** — Android quietly wipes the global proxy on reboot or network switch. A background guard re-reads the device, notices a missing or stale value, and rewrites it. Two intervals: a cheap 30 s re-read and a 10 min full connectivity probe.
- **Per-domain direct bypass** — hostnames on a list (Bilibili family by default: `bilibili.com`, `hdslb.com`, `bilivideo.com`, `biliapi.net`…) skip the upstream and connect directly from this Mac. Chinese sites are usually slower and flakier through an overseas tunnel; this keeps YouTube on the tunnel and Bilibili on the direct path.
- **Live stats** — active / total connections and bytes forwarded, right in the menu.
- **Login item & sleep control** — optional start-at-login and an IOKit assertion to keep the Mac awake while relaying.
- **CLI mode** — every action is scriptable (`--health`, `--detect`, `--device-proxy-on`, …) for cron jobs or shortcuts.

## Requirements

- macOS 12 (Monterey) or later
- Xcode Command Line Tools (`xcode-select --install`)
- A local HTTP proxy to forward to (default `127.0.0.1:15236`)
- *Optional:* `adb` (`brew install android-platform-tools`) for the device auto-config feature

## Build & install

**Option A — prebuilt:** grab `ProxyBridge-1.0.0.zip` from [Releases](https://github.com/ZhouZhikang/proxybridge/releases), unzip, move to `/Applications`, then right-click → Open the first time (the app is ad-hoc signed).

**Option B — from source:**

```bash
git clone https://github.com/ZhouZhikang/proxybridge.git
cd proxybridge

./scripts/build-app.sh              # -> build/ProxyBridge.app
./scripts/build-app.sh --install    # copy to /Applications and launch
```

Or with SwiftPM directly:

```bash
swift build -c release
.build/release/ProxyBridge --menu-preview
```

The app is ad-hoc signed (`codesign --sign -`). First launch on macOS 15+ may require **System Settings → Privacy & Security → Open Anyway**.

## Usage

1. Start your own proxy client and note its **local HTTP** port.
2. Launch ProxyBridge. If the port is unusual, point it there:
   ```bash
   defaults write com.proxybridge.app upstreamPort -int 7890
   ```
   or use **重新探测上游代理 / Detect upstream** in the menu.
3. On the other device, set the HTTP proxy to `<Mac LAN IP>:18080`.

The menu shows the exact address to copy, plus health, stats and device-proxy state.

## Configuration

All settings live in `UserDefaults` (`defaults read com.proxybridge.app`). Restart the app after changing ports; everything else applies live.

| Key | Default | Meaning |
|---|---|---|
| `listenPort` | `18080` | Port exposed to the LAN |
| `upstreamHost` | `127.0.0.1` | Upstream proxy host |
| `upstreamPort` | `15236` | Upstream proxy port |
| `deviceAddress` | *(empty)* | `ip:5555` of an Android device for adb auto-config; empty disables the feature |
| `pushEnabled` | `false` | Enable adb push |
| `autoSyncDevice` | `true` | Re-push when the Mac's LAN IP changes |
| `deviceProxyDesired` | `false` | Whether ProxyBridge should keep the device proxied |
| `autoGuard` | `true` | Re-read / repair the device proxy periodically |
| `guardFastSeconds` | `30` | Device re-read interval (≥5) |
| `guardHealthSeconds` | `600` | Full connectivity probe interval |
| `autoStart` | `false` | Start at login |
| `keepAwake` | `true` | Prevent idle sleep while relaying |

```bash
defaults write com.proxybridge.app upstreamPort -int 7890
defaults write com.proxybridge.app deviceAddress -string "192.168.1.50:5555"
```

## CLI

```bash
ProxyBridge --health                 # healthy / unhealthy (exit code 0/1)
ProxyBridge --upstream               # print configured upstream, test it
ProxyBridge --detect                 # scan common ports, print what it finds
ProxyBridge --menu-preview           # render the menu text to stdout
ProxyBridge --device-proxy-status    # read device proxy + relay health
ProxyBridge --device-proxy-on        # apply device proxy (requires reachable relay)
ProxyBridge --device-proxy-off       # clear device proxy
```

## How it works

- **Relay** — a BSD-socket listener (`SO_REUSEADDR`, `TCP_NODELAY`, `SO_NOSIGPIPE`) with one `DispatchSource` for accepts and two blocking-pump threads per connection. Sockets are explicitly switched back to blocking mode after `accept()`/`connect()`, because non-blocking descriptors make a naive `recv` loop exit immediately with `EAGAIN`.
- **Why not Network.framework** — `NWListener` returned `POSIXError 48 (Address already in use)` for a port that was demonstrably free, and `POSIXError 22 (Invalid argument)` on other ports on the test machine. BSD sockets behave predictably.
- **UI** — AppKit `NSStatusItem`, `LSUIElement` (menubar only, no Dock icon), pure code, no nib.
- **No privileged operations** — nothing is installed outside `~/Library`, the app never runs as root.

## Troubleshooting

| Symptom | Cause / fix |
|---|---|
| `bind 失败: Address already in use` | Another instance is running, or another app holds `18080`. Change `listenPort` or quit the other process. |
| Relay listens, but pages hang | Upstream proxy is down or not an HTTP proxy. `ProxyBridge --detect` / check the proxy client. |
| Icons green, device still can't load | The device bypasses system proxy (some apps use their own network stack), or the app ignores `http_proxy`. |
| Device proxy keeps reverting | Android clears `global http_proxy` on reboot/network change. Leave the guard on (`autoGuard`). |
| `adb: no route to host` | Stale adb server: `adb kill-server && adb start-server`. |

Logs: `~/Library/Logs/ProxyBridge.log`

## Security notes

ProxyBridge opens a **port on your LAN with no authentication** — that is the point of it, and it is also its main risk:

- Anyone on the same network can use your tunnel while it runs. Only run it on networks you trust.
- Bind to a specific interface by changing `listenPort` usage in `RelayServer.start()` if you need to restrict it.
- The adb integration is opt-in and requires USB debugging enabled on the device; the device must authorize the Mac the first time.
- Quitting the app clears the device proxy, so devices are not left pointing at a dead port.

## Roadmap

- Allow-list by client IP
- Per-client bandwidth stats
- LaunchAgent packaging for headless use
- SOCKS5 upstream support

## License

MIT — see [LICENSE](LICENSE).
