# ProxyBridge

**把 Mac 上那个只监听 `127.0.0.1` 的 HTTP 代理，共享给整个局域网 —— 而不必把代理本身暴露出去。**

[English](README.md) · [中文](README.zh-CN.md)

[![build](https://github.com/ZhouZhikang/proxybridge/actions/workflows/build.yml/badge.svg)](https://github.com/ZhouZhikang/proxybridge/actions/workflows/build.yml)
[![license](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

菜单栏应用 · macOS 12+ · 约 1200 行 Swift · 零依赖、无守护进程、不需要 root

---

## 要解决的问题

绝大多数桌面代理客户端（Clash、Surge、V2Ray、各家的 GUI 客户端、公司 VPN agent……）都**只监听 `127.0.0.1`**。这是有意为之——一个对局域网开放的代理就是个安全漏洞。但代价是：你的电视、游戏机、手机、树莓派**用不了这条隧道**，哪怕 Mac 就摆在同一个 Wi-Fi 下。

ProxyBridge 卡在中间：

```
┌─────────────┐        ┌──────────────────────────────┐        ┌────────────────┐
│ 电视 / 手机 │  HTTP  │             Mac              │  HTTP  │    代理客户端   │
│  192.168.1.x├───────►│ 0.0.0.0:18080 ──► 127.0.0.1:15236 ──────►│ (Clash/Veee/…) │
└─────────────┘        │        ProxyBridge           │        └───────┬────────┘
                       └──────────────────────────────┘                │
                                                                       ▼
                                                                   互联网
```

它本质是一个**带菜单栏界面的 TCP 转发器**：在 `0.0.0.0:18080` 上接受连接，回连到本地环回代理，然后双向搬字节。它自己**不实现任何代理协议**，只做转发。于是你代理客户端在 `127.0.0.1:15236`（默认值，可改）上提供的能力，在 `192.168.x.x:18080` 上同样可用。

## 功能

- **开箱即用** —— 启动即监听，退出即释放端口。没有 launchd 常驻、没有后台守护进程。
- **上游自动探测** —— 依次试探常见本地代理端口（7890 / 7891 / 6152 / 6153 / 10809 / 10808 / 2080 / 15236 / 8888 / 8080），挑第一个"真的会说 HTTP 代理协议"的。
- **真体检，不是只探端口** —— 经中继发一个真实 HTTP 请求出去，只有流量真能到外网时菜单栏图标才是绿色。
- **可选的设备自动配置（adb）** —— 填上 Android 设备的 IP，ProxyBridge 就能通过 adb 写 `http_proxy`：启动时写入、Mac 的局域网 IP 变化后重写、退出时清除（让设备回到直连）。
- **自愈** —— Android 会在重启或切换网络时悄悄清掉全局代理。后台看护会重新读取设备状态，发现代理缺失或地址过期就补写。两级节奏：30 秒一次廉价回读，10 分钟一次完整连通性体检。
- **域名直连分流** —— 命中名单的站点（默认 B站系：`bilibili.com` / `hdslb.com` / `bilivideo.com` / `biliapi.net` 等）不走上游，直接由本机连出去。国内站点经代理往往更慢、更容易超时，这样 YouTube 走隧道、B站 走直连，两边都干净。
- **实时统计** —— 菜单里直接看到进行中 / 累计连接数与已转发流量。
- **登录自启 & 防睡眠** —— 可选的登录启动，以及阻止 Mac 空闲睡眠的 IOKit 断言。
- **命令行模式** —— 所有动作都能脚本化（`--health`、`--detect`、`--device-proxy-on`……），方便放进 cron 或快捷指令。

## 系统要求

- macOS 12（Monterey）及以上
- Xcode Command Line Tools（`xcode-select --install`）
- 一个本地 HTTP 代理（默认 `127.0.0.1:15236`）
- *可选：* `adb`（`brew install android-platform-tools`），只有设备自动配置功能需要

## 安装

**方式 A —— 用现成的包：** 从 [Releases](https://github.com/ZhouZhikang/proxybridge/releases) 下载 `ProxyBridge-1.0.0.zip`，解压后拖进 `/Applications`。因为是 ad-hoc 签名，第一次打开需要**右键 › 打开**（或在「系统设置 › 隐私与安全性」里点「仍要打开」）。

**方式 B —— 从源码构建：**

```bash
git clone https://github.com/ZhouZhikang/proxybridge.git
cd proxybridge

./scripts/build-app.sh              # 产物：build/ProxyBridge.app
./scripts/build-app.sh --install    # 顺便装到 /Applications 并启动
```

也可以直接用 SwiftPM：

```bash
swift build -c release
.build/release/ProxyBridge --menu-preview
```

## 使用

1. 先启动你自己的代理客户端，记下它的**本地 HTTP 端口**。
2. 启动 ProxyBridge。端口不常见就告诉它：
   ```bash
   defaults write com.proxybridge.app upstreamPort -int 7890
   ```
   或者点菜单里的 **「重新探测上游代理」**。
3. 在另一台设备上，把 HTTP 代理设成 `<Mac 的局域网 IP>:18080`。

菜单里会显示可一键复制的准确地址，以及健康状态、统计和设备代理状态。

### 让 Android 设备自动走代理（可选）

前提：设备已开启「USB 调试 / 网络调试」，且首次连接时在设备上点了「允许」。

```bash
defaults write com.proxybridge.app deviceAddress -string "192.168.1.50:5555"
```

之后：
- App 启动 → 体检通过才写入设备代理
- Mac 换 IP → 自动把新地址推给设备
- 链路连续异常 → 自动撤掉设备代理（避免设备对着死端口转圈）
- 退出 App → 撤掉代理，设备恢复直连

## 配置项

所有设置都在 `UserDefaults` 里（`defaults read com.proxybridge.app`）。**改端口要重启 App**，其余即时生效。

| 键 | 默认值 | 含义 |
|---|---|---|
| `listenPort` | `18080` | 对局域网暴露的端口 |
| `upstreamHost` | `127.0.0.1` | 上游代理主机 |
| `upstreamPort` | `15236` | 上游代理端口 |
| `bypassEnabled` | `true` | 是否启用域名直连分流 |
| `bypassHosts` | `bilibili.com,hdslb.com,bilivideo.com,biliapi.net,biliapi.com,aisee.tv` | 直连分流的域名后缀，逗号分隔（子域自动命中） |
| `deviceAddress` | *（空）* | 用于 adb 自动配置的 Android 设备 `ip:5555`；留空 = 关闭该功能 |
| `deviceProxyDesired` | `false` | 是否持续让设备走代理 |
| `autoSyncDevice` | `true` | Mac 换 IP 时自动重推 |
| `autoGuard` | `true` | 周期性回读 / 修复设备代理 |
| `guardFastSeconds` | `30` | 设备回读间隔（≥5） |
| `guardHealthSeconds` | `600` | 完整连通性体检间隔 |
| `autoStart` | `false` | 登录时启动 |
| `keepAwake` | `true` | 转发期间阻止空闲睡眠 |

```bash
defaults write com.proxybridge.app upstreamPort -int 7890
defaults write com.proxybridge.app deviceAddress -string "192.168.1.50:5555"
defaults write com.proxybridge.app guardFastSeconds -int 60
defaults write com.proxybridge.app bypassHosts -string "bilibili.com,hdslb.com,qq.com,taobao.com"
```

## 命令行

```bash
ProxyBridge --health                 # healthy / unhealthy（退出码 0/1）
ProxyBridge --upstream               # 打印当前上游配置并测试
ProxyBridge --detect                 # 扫描常见端口，输出探测结果
ProxyBridge --menu-preview           # 把菜单内容打到 stdout
ProxyBridge --device-proxy-status    # 读设备代理 + 中继健康状态
ProxyBridge --device-proxy-on        # 写入设备代理（要求中继可达）
ProxyBridge --device-proxy-off       # 清除设备代理
```

## 实现细节

- **中继** —— BSD socket 监听（`SO_REUSEADDR`、`TCP_NODELAY`、`SO_NOSIGPIPE`），一个 `DispatchSource` 负责 accept，每条连接两个阻塞泵线程。`accept()`/`connect()` 之后会**显式把描述符切回阻塞模式**——否则一个朴素的 `recv` 循环会因为 `EAGAIN` 立即退出（这个坑踩过，表现为 `curl` 报 `Recv failure: Connection reset by peer`）。
- **为什么不用 Network.framework** —— `NWListener` 在一个确认空闲的端口上返回 `POSIXError 48 (Address already in use)`，换别的端口又报 `POSIXError 22 (Invalid argument)`。BSD socket 的行为可预测得多。
- **界面** —— AppKit `NSStatusItem` + `LSUIElement`（只有菜单栏，没有 Dock 图标），全代码构建，没有 nib。
- **不做任何特权操作** —— 除了 `~/Library` 下的日志和登录项，不往系统里装东西，从不以 root 运行。

## 域名直连分流是怎么判断的

代理协议里的 HTTPS 请求长这样：

```
CONNECT i0.hdslb.com:443 HTTP/1.1
Host: i0.hdslb.com
```

目标域名是**明文**，所以在转发前读一眼首包就能判断。命中 `bypassHosts` 的：

1. 本机直接 `connect()` 到 `i0.hdslb.com:443`（本机 DNS + 本机出口）；
2. 回给客户端 `HTTP/1.1 200 Connection Established`；
3. 之后正常双向转发。

没命中的照旧转给上游。只有在 `bypassEnabled` 打开时才做这一步，关闭后首包也会原样转发，行为与普通转发器一致。

## 排障

| 现象 | 原因 / 处理 |
|---|---|
| `bind 失败: Address already in use` | 已有一个实例在跑，或别的程序占着 `18080`。改 `listenPort`，或先退出占用者。 |
| 中继在监听，但网页一直转圈 | 上游代理没起来，或者它不是 HTTP 代理。跑 `ProxyBridge --detect`，检查代理客户端。 |
| 图标是绿的，设备却打不开网页 | 该应用绕过了系统代理（有的 App 自带网络栈），或者它根本不认 `http_proxy`。 |
| 设备代理反复被还原 | Android 在重启/切网时会清 `global http_proxy`。保持看护开启（`autoGuard`）。 |
| `adb: no route to host` | adb server 僵了：`adb kill-server && adb start-server`。 |

日志：`~/Library/Logs/ProxyBridge.log`

## 安全说明

ProxyBridge 会在局域网上开一个**没有任何认证**的端口——这正是它的用途，也是它最大的风险：

- 只要它在跑，同一网络里的任何人（以及被入侵的设备）都能借用你的隧道。只在可信网络里运行。
- 需要限制来源时，把 `RelayServer.start()` 里的 `INADDR_ANY` 改成指定网卡的地址。
- adb 功能是可选的，需要设备开启调试，首次连接必须在设备上授权。
- 退出 App 会清除设备代理，不会把设备留在指向死端口的状态。

## 后续计划

- 按客户端 IP 白名单
- 每个客户端的独立流量统计
- 打包 LaunchAgent 以支持无界面运行
- 支持 SOCKS5 上游

## 许可证

MIT —— 见 [LICENSE](LICENSE)。
