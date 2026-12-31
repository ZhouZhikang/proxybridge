import Cocoa
import IOKit.pwr_mgt

// MARK: - 日志
let home = FileManager.default.homeDirectoryForCurrentUser
let logFile = home.appendingPathComponent("Library/Logs/ProxyBridge.log")
let logQueue = DispatchQueue(label: "proxybridge.log")
/// 用环境变量覆盖配置，方便脚本/测试启动独立实例
func envValue(_ key: String) -> String? {
    ProcessInfo.processInfo.environment[key].flatMap { $0.isEmpty ? nil : $0 }
}

var logStdout = false

func log(_ msg: String) {
    let fmt = DateFormatter(); fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
    let line = "[\(fmt.string(from: Date()))] \(msg)\n"
    guard let data = line.data(using: .utf8) else { return }
    if logStdout { FileHandle.standardOutput.write(data) }
    logQueue.async {
        if let h = try? FileHandle(forWritingTo: logFile) {
            h.seekToEndOfFile(); h.write(data); try? h.close()
        } else {
            try? data.write(to: logFile)
        }
    }
}

// MARK: - 配置
// 所有值都能在 defaults / 菜单 / CLI 里改，改完重启 App 生效。
enum Config {
    static var d: UserDefaults { .standard }

    static func port(_ key: String, _ fallback: UInt16) -> UInt16 {
        let v = d.integer(forKey: key)
        return (v > 0 && v < 60000) ? UInt16(v) : fallback
    }

    /// 对外监听端口：设备/手机代理里填 <Mac 局域网 IP>:listenPort
    static var listenPort: UInt16 {
        if let v = envValue("PROXYBRIDGE_LISTEN"), let p = UInt16(v) { return p }
        return port("listenPort", 18080)
    }

    /// 上游 HTTP 代理（通常是本机代理软件的回环端口）
    static var upstreamHost: String { envValue("PROXYBRIDGE_UPSTREAM_HOST") ?? d.string(forKey: "upstreamHost") ?? "127.0.0.1" }
    static var upstreamPort: UInt16 {
        if let v = envValue("PROXYBRIDGE_UPSTREAM_PORT"), let p = UInt16(v) { return p }
        return port("upstreamPort", 15236)
    }
    static var upstream: String { "\(upstreamHost):\(upstreamPort)" }

    /// 自动探测时依次尝试的常见 HTTP 代理端口
    static let candidatePorts: [UInt16] = [7890, 7891, 6152, 6153, 10809, 10808, 2080, 15236, 8888, 8080]

    /// 通过 adb 推送代理设置的目标设备（空 = 不启用该功能）
    static var deviceAddress: String { d.string(forKey: "deviceAddress") ?? "" }
    static var deviceEnabled: Bool { !deviceAddress.isEmpty }

    /// 域名直连分流：这些域名的 CONNECT 请求不再交给上游，直接本机直连。
    /// 用途：国内站点（B站等）走代理反而慢/超时，而它们的国内直连本来就通。
    static var bypassEnabled: Bool {
        d.object(forKey: "bypassEnabled") == nil ? true : d.bool(forKey: "bypassEnabled")
    }
    static var bypassHosts: [String] {
        if let raw = d.string(forKey: "bypassHosts") {
            return raw.split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
        }
        return ["bilibili.com", "hdslb.com", "bilivideo.com", "biliapi.net", "biliapi.com", "aisee.tv"]
    }
}

/// 判断某个本地端口是不是 HTTP 代理：发一条绝对 URI 的 GET，能收到 "HTTP/" 开头就算。
/// 这一步只看"对方会不会说 HTTP 代理协议"，不要求真的能出网（很多代理此刻链路是断的）。
func probeHTTPProxy(host: String, port: UInt16, timeout: Double = 1.2) -> Bool {
    guard let fd = tcpConnect(host, port, timeout: timeout) else { return false }
    defer { close(fd) }
    var tv = timeval(tv_sec: 2, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    let req = "GET http://www.gstatic.com/generate_204 HTTP/1.1\r\nHost: www.gstatic.com\r\nProxy-Connection: close\r\nUser-Agent: ProxyBridge\r\n\r\n"
    _ = req.withCString { send(fd, $0, strlen($0), 0) }
    var buf = [UInt8](repeating: 0, count: 64)
    let n = recv(fd, &buf, 64, 0)
    guard n > 0 else { return false }
    return String(decoding: buf[0..<Int(n)], as: UTF8.self).hasPrefix("HTTP/")
}

/// 在常见端口里找第一个会讲 HTTP 代理协议的
func detectUpstreamPort() -> UInt16? {
    for p in Config.candidatePorts where probeHTTPProxy(host: Config.upstreamHost, port: p) {
        return p
    }
    return nil
}

// MARK: - 进程与 adb 工具（GUI 与命令行共用）
@discardableResult
func runProcess(_ path: String, _ args: [String]) -> (Int32, String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    do { try p.run() } catch { return (-1, "launch failed") }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
}

func adbPath() -> String? {
    ["/opt/homebrew/bin/adb", "/usr/local/bin/adb", "/usr/bin/adb"]
        .first { FileManager.default.isExecutableFile(atPath: $0) }
}

func deviceAddressString() -> String {
    Config.deviceAddress
}

/// 看起来像一个合法的代理值（``host:port`` / ``:0`` / ``null``），用来把 adb 的报错文本挡在外面
func looksLikeProxyValue(_ s: String) -> Bool {
    let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
    if t == ":0" || t == "null" { return true }
    let parts = t.split(separator: ":")
    guard parts.count == 2, let port = Int(parts[1]), port > 0, port <= 65535 else { return false }
    let host = parts[0]
    guard !host.isEmpty, host.allSatisfy({ $0.isNumber || $0 == "." }) else { return false }
    return !t.lowercased().contains("adb")
}

/// 确保 adb 可用、设备处于 device 状态。adb server 久置会僵（报 no route to host / offline），
/// 此时自动 `kill-server` + `start-server` + 重新 `connect`。
func ensureADBConnection(allowRestart: Bool = true) -> String? {
    guard !Config.deviceAddress.isEmpty else { return nil }
    guard let adb = adbPath() else { return nil }
    let addr = deviceAddressString()
    func state() -> String {
        let (_, out) = runProcess(adb, ["-s", addr, "get-state"])
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    if state() == "device" { return adb }
    _ = runProcess(adb, ["connect", addr])
    if state() == "device" { return adb }
    guard allowRestart else { return nil }
    _ = runProcess(adb, ["kill-server"])
    _ = runProcess(adb, ["start-server"])
    _ = runProcess(adb, ["connect", addr])
    if state() == "device" {
        log("adb 连接已重建：\(addr)")
        return adb
    }
    return nil
}

/// 经自己的中继端口做一次真实 HTTP 探测：通了才算健康（只看端口活着不够）
func probeRelayHealth(timeout: String = "4") -> Bool {
    let (code, out) = runProcess("/usr/bin/curl", [
        "-s", "-o", "/dev/null", "-m", timeout,
        "-x", "http://127.0.0.1:\(Config.listenPort)",
        "-w", "%{http_code}",
        "http://connect.rom.miui.com/generate_204"
    ])
    let body = out.trimmingCharacters(in: .whitespacesAndNewlines)
    if code == 0 && (body == "204" || body == "200") { return true }
    let (c2, o2) = runProcess("/usr/bin/curl", [
        "-s", "-o", "/dev/null", "-m", timeout,
        "-x", "http://127.0.0.1:\(Config.listenPort)",
        "-w", "%{http_code}", "http://www.baidu.com"
    ])
    return c2 == 0 && o2.trimmingCharacters(in: .whitespacesAndNewlines) == "200"
}

func readDeviceProxy() -> String {
    guard !Config.deviceAddress.isEmpty else { return "no-device" }
    guard let adb = ensureADBConnection() else { return "no-adb" }
    func read() -> String {
        let (_, out) = runProcess(adb, ["-s", deviceAddressString(), "shell", "settings", "get", "global", "http_proxy"])
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    var v = read()
    if !looksLikeProxyValue(v) {
        _ = runProcess(adb, ["connect", deviceAddressString()])
        v = read()
    }
    return looksLikeProxyValue(v) ? v : "null"
}

/// 设备当前是否真的挂着代理（读到 adb 异常/空/``:0`` 都算没开）
func isProxyOn(_ v: String) -> Bool {
    looksLikeProxyValue(v) && v != ":0" && v != "null"
}

/// value 为空表示关闭代理
@discardableResult
func writeDeviceProxy(_ value: String) -> Bool {
    guard !Config.deviceAddress.isEmpty else { return false }
    guard let adb = ensureADBConnection() else { return false }
    if value.isEmpty {
        let (c, _) = runProcess(adb, ["-s", deviceAddressString(), "shell", "settings", "put", "global", "http_proxy", ":0"])
        _ = runProcess(adb, ["-s", deviceAddressString(), "shell", "settings", "delete", "global", "http_proxy_host"])
        _ = runProcess(adb, ["-s", deviceAddressString(), "shell", "settings", "delete", "global", "http_proxy_port"])
        return c == 0
    }
    var (c, _) = runProcess(adb, ["-s", deviceAddressString(), "shell", "settings", "put", "global", "http_proxy", value])
    if c != 0 {
        // 命令失败通常意味着 adb 链路已断：重建一次再重试
        if let adb2 = ensureADBConnection() {
            (c, _) = runProcess(adb2, ["-s", deviceAddressString(), "shell", "settings", "put", "global", "http_proxy", value])
        }
    }
    return c == 0
}

// MARK: - 局域网 IP
func lanIPv4() -> String {
    var addrs: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&addrs) == 0, let first = addrs else { return "127.0.0.1" }
    defer { freeifaddrs(addrs) }
    var best = "127.0.0.1"
    var p = first
    while true {
        let ifa = p.pointee
        if let sa = ifa.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) {
            let name = String(cString: ifa.ifa_name)
            if name.hasPrefix("en") {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(cString: host)
                    if !ip.hasPrefix("127.") && !ip.hasPrefix("169.254") { best = ip }
                }
            }
        }
        guard let next = ifa.ifa_next else { break }
        p = next
    }
    return best
}

// MARK: - 转发服务（BSD socket 实现）
func setBlocking(_ fd: Int32) {
    let flags = fcntl(fd, F_GETFL, 0)
    if flags >= 0 { _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK) }
}

func tcpConnect(_ host: String, _ port: UInt16, timeout: Double) -> Int32? {
    var addr = sockaddr_in()
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = port.bigEndian
    addr.sin_addr.s_addr = inet_addr(host)

    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }

    var yes: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
    _ = fcntl(fd, F_SETFL, O_NONBLOCK)

    var sa = addr
    let r = withUnsafePointer(to: &sa) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    if r != 0 && errno != EINPROGRESS { close(fd); return nil }

    if r != 0 {
        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let pr = poll(&pfd, 1, Int32(timeout * 1000))
        if pr <= 0 { close(fd); return nil }
        var err: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len)
        if err != 0 { close(fd); return nil }
    }

    var one: Int32 = 1
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
    setBlocking(fd)
    return fd
}

// MARK: - 域名直连分流（CONNECT 目标直连）
/// 把域名解析成 IPv4 字面量
func resolveIPv4(_ host: String) -> String? {
    // 已经是 IPv4 字面量就直接用
    if inet_addr(host) != INADDR_NONE { return host }
    var hints = addrinfo(ai_flags: 0, ai_family: AF_INET, ai_socktype: SOCK_STREAM,
                         ai_protocol: 0, ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
    var res: UnsafeMutablePointer<addrinfo>?
    guard getaddrinfo(host, nil, &hints, &res) == 0, let list = res else { return nil }
    defer { freeaddrinfo(list) }
    var p: UnsafeMutablePointer<addrinfo>? = list
    while let cur = p {
        if let sa = cur.pointee.ai_addr {
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            let sin = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            var addr = sin.sin_addr
            if inet_ntop(AF_INET, &addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                return String(cString: buf)
            }
        }
        p = cur.pointee.ai_next
    }
    return nil
}

func tcpConnectHost(_ host: String, _ port: UInt16, timeout: Double) -> Int32? {
    guard let ip = resolveIPv4(host) else { return nil }
    return tcpConnect(ip, port, timeout: timeout)
}

/// 读出客户端首包（读到 HTTP 头结束 \r\n\r\n 为止，最多等 timeout 秒）
func readRequestHead(_ fd: Int32, limit: Int = 16384, timeout: Double = 0.6) -> [UInt8] {
    var tv = timeval(tv_sec: 0, tv_usec: suseconds_t(timeout * 1_000_000))
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    defer {
        var zero = timeval(tv_sec: 0, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &zero, socklen_t(MemoryLayout<timeval>.size))
    }
    let sig: [UInt8] = [13, 10, 13, 10]
    var out: [UInt8] = []
    var buf = [UInt8](repeating: 0, count: 4096)
    while out.count < limit {
        let n = recv(fd, &buf, buf.count, 0)
        if n > 0 {
            out.append(contentsOf: buf[0..<n])
            if out.count >= 4 {
                for i in stride(from: out.count - 4, through: 0, by: -1) where Array(out[i..<(i + 4)]) == sig {
                    return out
                }
            }
            continue
        }
        break
    }
    return out
}

/// 找到头结束位置（含 \r\n\r\n），找不到就返回整体长度
func headerEndIndex(_ buf: [UInt8]) -> Int {
    let sig: [UInt8] = [13, 10, 13, 10]
    guard buf.count >= 4 else { return buf.count }
    for i in 0...(buf.count - 4) where Array(buf[i..<(i + 4)]) == sig {
        return i + 4
    }
    return buf.count
}

/// 解析 CONNECT 目标：`CONNECT host:port HTTP/1.1`
func parseConnectTarget(_ head: [UInt8]) -> (host: String, port: UInt16)? {
    guard !head.isEmpty else { return nil }
    let text = String(decoding: head, as: UTF8.self)
    guard let firstLine = text.components(separatedBy: "\r\n").first else { return nil }
    let parts = firstLine.split(separator: " ")
    guard parts.count >= 2, parts[0].uppercased() == "CONNECT" else { return nil }
    let comps = String(parts[1]).split(separator: ":")
    guard let h = comps.first, !h.isEmpty else { return nil }
    let port = comps.count > 1 ? (UInt16(comps[1]) ?? 443) : 443
    return (String(h), port)
}

func hostMatchesBypass(_ host: String) -> Bool {
    guard Config.bypassEnabled else { return false }
    let h = host.lowercased()
    for suffix in Config.bypassHosts {
        let s = suffix.lowercased()
        if h == s || h.hasSuffix("." + s) { return true }
    }
    return false
}

@discardableResult
func writeAll(_ fd: Int32, _ bytes: [UInt8]) -> Bool {
    var off = 0
    while off < bytes.count {
        let w = bytes.withUnsafeBytes { send(fd, $0.baseAddress!.advanced(by: off), bytes.count - off, 0) }
        if w > 0 { off += w; continue }
        if w < 0 && errno == EINTR { continue }
        return false
    }
    return true
}

final class RelayServer {
    enum State { case starting, ready, failed(String), stopped }

    private let queue = DispatchQueue(label: "veee.relay.listener", attributes: .concurrent)
    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private var source: DispatchSourceRead?
    private var conns: [ObjectIdentifier: Conn] = [:]
    var onState: ((State) -> Void)?
    // 每次 start() 都从配置现读，改完重启中继即生效
    var listenPort: UInt16 { Config.listenPort }
    var upstreamPort: UInt16 { Config.upstreamPort }
    private(set) var isReady = false

    // 运行统计（菜单里展示）
    private(set) var activeCount = 0
    private(set) var totalConnections = 0
    private(set) var totalBytes = 0

    private func didOpen() {
        lock.lock(); activeCount += 1; totalConnections += 1; lock.unlock()
    }
    private func didClose() {
        lock.lock(); activeCount = max(0, activeCount - 1); lock.unlock()
    }
    private func didTransfer(_ n: Int) {
        lock.lock(); totalBytes += n; lock.unlock()
    }

    final class Conn {
        let client: Int32
        let upstream: Int32
        private var finished = 0
        private var closed = false
        private let lock = NSLock()

        init(client: Int32, upstream: Int32) {
            self.client = client
            self.upstream = upstream
        }

        func finishedOne() -> Bool {
            lock.lock(); defer { lock.unlock() }
            finished += 1
            return finished >= 2
        }

        func closeAll() {
            lock.lock(); defer { lock.unlock() }
            if closed { return }
            closed = true
            Darwin.close(client)
            Darwin.close(upstream)
        }
    }

    func start() {
        stop()
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { fail("socket() 失败: \(String(cString: strerror(errno)))"); return }

        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = listenPort.bigEndian
        addr.sin_addr.s_addr = INADDR_ANY

        let br = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard br == 0 else {
            let msg = String(cString: strerror(errno))
            close(fd)
            fail("bind 失败: \(msg)")
            return
        }
        guard listen(fd, 128) == 0 else {
            let msg = String(cString: strerror(errno))
            close(fd)
            fail("listen 失败: \(msg)")
            return
        }
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        listenFD = fd

        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        src.setEventHandler { [weak self] in self?.acceptLoop() }
        src.resume()
        source = src

        isReady = true
        log("中继已就绪: 0.0.0.0:\(listenPort) -> \(Config.upstream)")
        onState?(.ready)
    }

    func stop() {
        source?.cancel()
        source = nil
        if listenFD >= 0 { close(listenFD); listenFD = -1 }
        lock.lock()
        let all = conns
        conns.removeAll()
        lock.unlock()
        for (_, c) in all { c.closeAll() }
        isReady = false
        onState?(.stopped)
    }

    private func fail(_ msg: String) {
        isReady = false
        log("监听失败: \(msg)")
        onState?(.failed(msg))
    }

    private func acceptLoop() {
        let fd = listenFD
        guard fd >= 0 else { return }
        var addr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        while true {
            let c = withUnsafeMutablePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    accept(fd, $0, &len)
                }
            }
            if c < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK { break }
                if errno == EINTR { continue }
                break
            }
            setBlocking(c)
            var yes: Int32 = 1
            setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(c, IPPROTO_TCP, TCP_NODELAY, &yes, socklen_t(MemoryLayout<Int32>.size))
            queue.async { [weak self] in self?.handle(client: c) }
        }
    }

    private func handle(client: Int32) {
        // 先看首包：CONNECT 目标命中分流名单就本机直连，不再交给上游
        let head = readRequestHead(client)
        if let target = parseConnectTarget(head), hostMatchesBypass(target.host),
           let direct = tcpConnectHost(target.host, target.port, timeout: 5) {
            log("直连分流: \(target.host):\(target.port)")
            _ = writeAll(client, Array("HTTP/1.1 200 Connection Established\r\n\r\n".utf8))
            let end = headerEndIndex(head)
            if end < head.count { _ = writeAll(direct, Array(head[end...])) }
            startPumps(client: client, upstream: direct)
            return
        }

        guard let up = tcpConnect(Config.upstreamHost, upstreamPort, timeout: 5) else {
            log("上游连接失败: \(Config.upstream) errno=\(errno)")
            close(client)
            return
        }
        if !head.isEmpty && !writeAll(up, head) {
            log("首包转发失败: client=\(client)")
        }
        log("新连接: client=\(client) upstream=\(up)")
        startPumps(client: client, upstream: up)
    }

    private func startPumps(client: Int32, upstream: Int32) {
        let conn = Conn(client: client, upstream: upstream)
        lock.lock(); conns[ObjectIdentifier(conn)] = conn; lock.unlock()
        didOpen()

        DispatchQueue.global().async { [weak self] in
            self?.pump(from: client, to: upstream, conn: conn)
        }
        DispatchQueue.global().async { [weak self] in
            self?.pump(from: upstream, to: client, conn: conn)
        }
    }

    private func pump(from src: Int32, to dst: Int32, conn: Conn) {
        var buf = [UInt8](repeating: 0, count: 65536)
        let n = buf.count
        var alive = true
        while alive {
            let r = buf.withUnsafeMutableBytes { recv(src, $0.baseAddress, n, 0) }
            if r > 0 {
                didTransfer(r)
                var off = 0
                while off < r {
                    let w = buf.withUnsafeBytes {
                        send(dst, $0.baseAddress!.advanced(by: off), r - off, 0)
                    }
                    if w > 0 { off += w; continue }
                    if w < 0 && errno == EINTR { continue }
                    alive = false
                    break
                }
            } else if r == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                break
            }
        }
        log("管道结束: \(src) -> \(dst) errno=\(errno)")
        shutdown(dst, SHUT_WR)
        if conn.finishedOne() {
            lock.lock(); conns.removeValue(forKey: ObjectIdentifier(conn)); lock.unlock()
            conn.closeAll()
            didClose()
        }
    }
}

// MARK: - App
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let relay = RelayServer()
    private var sleepAssertion: IOPMAssertionID = 0
    private var healthTimer: Timer?
    private var upstreamUp = false
    private var relayState: RelayServer.State = .stopped
    private var retryCount = 0
    private var ipTimer: Timer?
    private var lastIP = ""
    private var guardTimer: Timer?
    private var healthOK = false
    private var proxyOnDevice = false
    private var deviceProxyValue = ""
    private var failStreak = 0
    private var guardTicks = 0
    private var proxyWriteFailLogged = false

    private var deviceProxyDesired: Bool {
        get { UserDefaults.standard.object(forKey: "deviceProxyDesired") as? Bool ?? false }
        set { UserDefaults.standard.set(newValue, forKey: "deviceProxyDesired") }
    }
    // 快周期：只回读设备代理（adb，约 0.3 秒，不产生外网流量）。默认 30 秒
    private var guardFastInterval: Double {
        let v = UserDefaults.standard.double(forKey: "guardFastSeconds")
        return v >= 5 ? v : 30
    }
    // 慢周期：真正的外网体检（走中继 curl）。默认 10 分钟，必须是快周期的整数倍以上
    private var guardHealthInterval: Double {
        let h = UserDefaults.standard.double(forKey: "guardHealthSeconds")
        if h >= guardFastInterval { return h }
        let legacy = UserDefaults.standard.double(forKey: "guardIntervalSeconds")
        if legacy >= guardFastInterval { return legacy }   // 兼容旧键
        return 600
    }
    // 距上次体检已走过的快节拍数
    private var ticksSinceHealth = 0

    private var autoGuard: Bool {
        get { UserDefaults.standard.object(forKey: "autoGuard") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "autoGuard") }
    }

    private var autoSyncDevice: Bool {
        get { UserDefaults.standard.object(forKey: "autoSyncDevice") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "autoSyncDevice") }
    }
    private var deviceAddress: String {
        get { Config.deviceAddress }
        set { UserDefaults.standard.set(newValue, forKey: "deviceAddress") }
    }
    private var storedIP: String {
        get { UserDefaults.standard.string(forKey: "lastKnownIP") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "lastKnownIP") }
    }

    private var keepAwake: Bool {
        get { UserDefaults.standard.object(forKey: "keepAwake") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "keepAwake"); applySleepAssertion() }
    }
    private var autoStart: Bool {
        get { UserDefaults.standard.object(forKey: "autoStart") as? Bool ?? false }
        set { UserDefaults.standard.set(newValue, forKey: "autoStart"); syncLoginItem(newValue) }
    }

    private var appPath: String { Bundle.main.bundlePath }

    func applicationDidFinishLaunching(_ note: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let glyph = NSImage(named: "MenuBarIcon") {
            glyph.isTemplate = true
            let h: CGFloat = 16
            let ratio = glyph.size.width / max(glyph.size.height, 1)
            glyph.size = NSSize(width: h * ratio, height: h)
            statusItem.button?.image = glyph
            log("菜单栏图标：自定义字形")
        } else {
            statusItem.button?.image = NSImage(systemSymbolName: "network", accessibilityDescription: "中继")
            statusItem.button?.image?.isTemplate = true
            log("菜单栏图标：系统符号（未找到 MenuBarIcon 资源）")
        }

        relay.onState = { [weak self] st in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.relayState = st
                if case .failed = st {
                    self.scheduleRetry()
                } else if case .ready = st {
                    self.retryCount = 0
                }
                self.rebuildMenu()
                self.updateIcon()
            }
        }
        relay.start()
        applySleepAssertion()
        probeUpstream()
        healthTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            self?.probeUpstream()
            self?.updateIcon()
        }
        if autoStart { syncLoginItem(true) }
        rebuildMenu()

        lastIP = lanIPv4()
        if !storedIP.isEmpty, storedIP != lastIP {
            log("检测到 IP 已变化：\(storedIP) → \(lastIP)")
            if autoSyncDevice { pushProxyToTV(lastIP) }
        }
        storedIP = lastIP
        ipTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            self?.watchIP()
        }

        // 命令行改了代理后发通知过来，立刻刷新，不用等下一轮
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.proxybridge.app.deviceProxyChanged"),
            object: nil, queue: .main
        ) { [weak self] _ in
            self?.refreshTVProxyState()
            self?.refreshHealth()
        }

        // 设备代理看护：启动时先读一次真实状态，之后每 20 秒体检一次
        refreshTVProxyState(adopt: true)
        refreshHealth()
        guardTimer = Timer.scheduledTimer(withTimeInterval: guardFastInterval, repeats: true) { [weak self] _ in
            self?.guardTick()
        }
        log("设备代理看护：回读每 \(Int(guardFastInterval)) 秒，外网体检每 \(Int(guardHealthInterval)) 秒")
        log("App 启动，中继已开启")
    }

    func applicationWillTerminate(_ note: Notification) {
        healthTimer?.invalidate()
        ipTimer?.invalidate()
        guardTimer?.invalidate()
        // 中继要停了，设备再指着这个端口就是黑屏，退出前先把代理撤掉
        if proxyOnDevice {
            _ = writeDeviceProxy("")
            log("App 退出，已把设备恢复直连")
        }
        relay.stop()
        releaseSleepAssertion()
        log("App 退出，中继已停止")
    }

    // 点击窗口关闭按钮不退出（本 App 无窗口），CMD+Q 退出
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    // 端口被占用等启动失败时自动重试
    private func scheduleRetry() {
        guard retryCount < 20 else { return }
        retryCount += 1
        let delay = min(3.0 * Double(retryCount), 30.0)
        log("中继启动失败，\(Int(delay)) 秒后重试（第 \(retryCount) 次）")
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self = self else { return }
            if case .failed = self.relayState { self.relay.start() }
        }
    }

    /// 给 `--menu-preview` 用：同步读一遍真实状态（不启动中继、不改系统）
    func loadStateForPreview() {
        autoGuard = (UserDefaults.standard.object(forKey: "autoGuard") as? Bool) ?? true
        let cur = readDeviceProxy()
        deviceProxyValue = cur
        proxyOnDevice = isProxyOn(cur)

        let fd = tcpConnect(Config.upstreamHost, Config.upstreamPort, timeout: 1.0)
        if let f = fd { close(f) }
        upstreamUp = fd != nil
        healthOK = probeRelayHealth()

        let lfd = tcpConnect("127.0.0.1", Config.listenPort, timeout: 1.0)
        if let f = lfd { close(f) }
        relayState = lfd != nil ? .ready : .stopped
    }

    // MARK: 上游代理健康检查
    private func probeUpstream() {
        DispatchQueue.global().async { [weak self] in
            let fd = tcpConnect(Config.upstreamHost, Config.upstreamPort, timeout: 1.0)
            if let f = fd { close(f) }
            let ok = fd != nil
            DispatchQueue.main.async {
                guard let self = self else { return }
                if self.upstreamUp != ok {
                    self.upstreamUp = ok
                    log(ok ? "检测到上游代理可用" : "检测到上游代理不可用")
                    self.rebuildMenu()
                }
            }
        }
    }


    // MARK: 菜单
    private var menuItems: [String: NSMenuItem] = [:]
    private var mainMenu: NSMenu?

    private func rebuildMenu() {
        if mainMenu == nil { buildMenuOnce() }
        updateMenuItems()
        updateIcon()
    }

    private func buildMenuOnce() {
        let menu = NSMenu()
        menu.delegate = self

        func addDisabled(_ key: String, _ title: String) {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
            menuItems[key] = item
        }

        addDisabled("header", "ProxyBridge")
        addDisabled("relay", "")
        addDisabled("veee", "")

        let detectItem = NSMenuItem(title: "重新探测上游代理", action: #selector(detectUpstream), keyEquivalent: "d")
        detectItem.target = self
        menu.addItem(detectItem)
        menuItems["detect"] = detectItem

        menu.addItem(.separator())

        let healthItem = NSMenuItem(title: "", action: #selector(recheckHealth), keyEquivalent: "")
        healthItem.target = self
        menu.addItem(healthItem)
        menuItems["health"] = healthItem

        addDisabled("proxy", "")

        let copy = NSMenuItem(title: "", action: #selector(copyAddress), keyEquivalent: "c")
        copy.target = self
        menu.addItem(copy)
        menuItems["copy"] = copy

        let onItem = NSMenuItem(title: "", action: #selector(enableTVProxy), keyEquivalent: "")
        onItem.target = self
        menu.addItem(onItem)
        menuItems["on"] = onItem

        let offItem = NSMenuItem(title: "关闭设备代理（设备恢复直连）", action: #selector(disableTVProxy), keyEquivalent: "")
        offItem.target = self
        menu.addItem(offItem)
        menuItems["off"] = offItem

        let syncNowItem = NSMenuItem(title: "立即同步到设备（重写代理设置）", action: #selector(syncNow), keyEquivalent: "s")
        syncNowItem.target = self
        menu.addItem(syncNowItem)

        let guardItem = NSMenuItem(title: "自动看护（链路异常时自动关代理）", action: #selector(toggleAutoGuard), keyEquivalent: "")
        guardItem.target = self
        menu.addItem(guardItem)
        menuItems["guard"] = guardItem

        let bypass = NSMenuItem(title: "域名直连分流（B站等免走代理）", action: #selector(toggleBypass), keyEquivalent: "")
        bypass.target = self
        menu.addItem(bypass)
        menuItems["bypass"] = bypass

        addDisabled("stats", "")

        let restart = NSMenuItem(title: "重启中继", action: #selector(restartRelay), keyEquivalent: "r")
        restart.target = self
        menu.addItem(restart)

        menu.addItem(.separator())

        let login = NSMenuItem(title: "登录时自动启动", action: #selector(toggleAutoStart), keyEquivalent: "")
        login.target = self
        menu.addItem(login)
        menuItems["login"] = login

        let sleep = NSMenuItem(title: "防止 Mac 睡眠", action: #selector(toggleKeepAwake), keyEquivalent: "")
        sleep.target = self
        menu.addItem(sleep)
        menuItems["sleep"] = sleep

        let sync = NSMenuItem(title: "", action: #selector(toggleAutoSync), keyEquivalent: "")
        sync.target = self
        menu.addItem(sync)
        menuItems["sync"] = sync

        menu.addItem(.separator())

        let quit = NSMenuItem(title: "退出（关闭中继）", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)

        statusItem.menu = menu
        mainMenu = menu
    }

    private func updateMenuItems() {
        let ip = lanIPv4()

        menuItems["header"]?.title = "ProxyBridge｜设备代理" + (proxyOnDevice ? "：已开启" : "：未开启")

        switch relayState {
        case .ready: menuItems["relay"]?.title = "中继：运行中（0.0.0.0:\(Config.listenPort) → \(Config.upstream)）"
        case .starting: menuItems["relay"]?.title = "中继：正在启动…"
        case .failed(let e): menuItems["relay"]?.title = "中继：启动失败 \(e)"
        case .stopped: menuItems["relay"]?.title = "中继：已停止"
        }

        menuItems["veee"]?.title = "上游代理：\(Config.upstream)" + (upstreamUp ? "（可用）" : "（不可用）")

        let active = relay.activeCount
        let total = relay.totalConnections
        let bytes = relay.totalBytes
        let human: String
        switch bytes {
        case 0..<1024: human = "\(bytes) B"
        case 1024..<(1024*1024): human = String(format: "%.1f KB", Double(bytes)/1024)
        case (1024*1024)..<(1024*1024*1024): human = String(format: "%.1f MB", Double(bytes)/1024/1024)
        default: human = String(format: "%.2f GB", Double(bytes)/1024/1024/1024)
        }
        menuItems["stats"]?.title = "统计：进行中 \(active) 条 · 累计 \(total) 条 · 已转发 \(human)"

        menuItems["health"]?.title = healthOK
            ? "链路体检：正常（经中继可访问外网）"
            : "链路体检：未通过（点按重测）"

        menuItems["proxy"]?.title = proxyOnDevice
            ? "设备代理：已开启 → \(ip):\(Config.listenPort)"
            : "设备代理：未开启（设备走直连）"

        menuItems["copy"]?.title = "复制设备代理地址 \(ip):\(Config.listenPort)"

        // 开关合成一个更直观：想开就"开启"，开着就给"关闭"
        if let onItem = menuItems["on"] {
            onItem.title = proxyOnDevice ? "设备代理已开启" : "开启设备代理（先体检，不通不设）"
            onItem.isEnabled = !proxyOnDevice
        }
        menuItems["off"]?.isEnabled = proxyOnDevice
        menuItems["guard"]?.state = autoGuard ? .on : .off
        menuItems["bypass"]?.state = Config.bypassEnabled ? .on : .off
        menuItems["login"]?.state = autoStart ? .on : .off
        menuItems["sleep"]?.state = keepAwake ? .on : .off
        menuItems["sync"]?.title = "IP 变化时自动同步设备（\(Config.deviceAddress)）"
        menuItems["sync"]?.state = autoSyncDevice ? .on : .off
    }

    // 每次展开菜单都重新体检 + 回读设备真实状态，避免看到过期信息
    func menuWillOpen(_ menu: NSMenu) {
        // 同步回读一次（adb 约 0.2–0.4s），保证展开瞬间显示的就是设备真实状态
        let cur = readDeviceProxy()
        deviceProxyValue = cur
        proxyOnDevice = isProxyOn(cur)
        updateMenuItems()
        updateIcon()
        refreshHealth()
    }

    private func updateIcon() {
        let button = statusItem.button
        if relay.isReady && upstreamUp && proxyOnDevice {
            button?.contentTintColor = .systemGreen
        } else if relay.isReady && upstreamUp {
            button?.contentTintColor = .systemTeal
        } else if relay.isReady {
            button?.contentTintColor = .systemOrange
        } else {
            button?.contentTintColor = .systemRed
        }

        // 图标右侧直接标 TV：代理开着时不用点开菜单也知道
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 9, weight: .semibold),
            .baselineOffset: 1.0,
            .foregroundColor: (proxyOnDevice && healthOK) ? NSColor.systemGreen : NSColor.labelColor
        ]
        let badge = proxyOnDevice ? (healthOK ? "TV" : "TV!") : ""
        button?.attributedTitle = NSAttributedString(string: badge, attributes: attrs)
        button?.toolTip = [
            "中继：" + (relay.isReady ? "运行中" : "未运行"),
            "上游代理：" + (upstreamUp ? "可用 \(Config.upstream)" : "不可用"),
            "链路：" + (healthOK ? "正常" : "未验证或异常"),
            "设备代理：" + (proxyOnDevice ? "已开启 \(lanIPv4()):\(Config.listenPort)" : "未开启")
        ].joined(separator: "\n")
    }

    @objc private func copyAddress() {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString("\(lanIPv4()):\(Config.listenPort)", forType: .string)
    }

    @objc private func restartRelay() {
        log("手动重启中继")
        relay.start()
        rebuildMenu()
    }

    @objc private func toggleAutoStart() {
        autoStart = !autoStart
        rebuildMenu()
    }

    @objc private func toggleKeepAwake() {
        keepAwake = !keepAwake
        rebuildMenu()
    }

    @objc private func toggleAutoSync() {
        autoSyncDevice = !autoSyncDevice
        log(autoSyncDevice ? "已开启设备代理自动同步" : "已关闭设备代理自动同步")
        if autoSyncDevice { pushProxyToTV(lanIPv4()) }
        rebuildMenu()
    }

    // MARK: 局域网 IP 监视
    private func watchIP() {
        let ip = lanIPv4()
        guard !ip.isEmpty, ip != lastIP else { return }
        let old = lastIP
        lastIP = ip
        storedIP = ip
        log("局域网 IP 变化：\(old) → \(ip)")
        rebuildMenu()
        if autoSyncDevice { pushProxyToTV(ip) }   // pushProxyToTV 内部会跳过未配置的设备
    }

    // MARK: 链路体检 / 设备代理
    private func refreshHealth(_ done: ((Bool) -> Void)? = nil) {
        DispatchQueue.global().async { [weak self] in
            let ok = probeRelayHealth()
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.healthOK = ok
                done?(ok)
                self.rebuildMenu()
                self.updateIcon()
            }
        }
    }

    private func refreshTVProxyState(adopt: Bool = false, _ done: (() -> Void)? = nil) {
        DispatchQueue.global().async { [weak self] in
            let cur = readDeviceProxy()
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.deviceProxyValue = cur
                self.proxyOnDevice = isProxyOn(cur)
                if adopt, self.proxyOnDevice, !self.deviceProxyDesired {
                    self.deviceProxyDesired = true
                    log("设备代理已在运行（\(cur)），已接管看护")
                }
                done?()
                self.rebuildMenu()
                self.updateIcon()
            }
        }
    }

    @objc private func detectUpstream() {
        log("开始探测上游 HTTP 代理…")
        DispatchQueue.global().async { [weak self] in
            guard let self = self else { return }
            let found = detectUpstreamPort()
            DispatchQueue.main.async {
                guard let p = found else {
                    log("未发现可用的 HTTP 代理（试过 \(Config.candidatePorts.map { String($0) }.joined(separator: ","))）")
                    return
                }
                UserDefaults.standard.set(Int(p), forKey: "upstreamPort")
                log("探测到上游代理：\(Config.upstreamHost):\(p)，重启中继生效")
                self.relay.start()   // start() 内部先 stop()，会按新配置重新绑定
                self.probeUpstream()
                self.rebuildMenu()
            }
        }
    }

    @objc private func recheckHealth() {
        log("手动链路体检…")
        refreshHealth { ok in
            log(ok ? "链路体检：正常" : "链路体检：未通过")
        }
    }

    @objc private func enableTVProxy() {
        log("请求开启设备代理，先做链路体检…")
        refreshHealth { [weak self] ok in
            guard let self = self else { return }
            guard ok else {
                log("链路体检未通过，已跳过设置设备代理")
                self.deviceProxyDesired = false
                return
            }
            let addr = "\(lanIPv4()):\(Config.listenPort)"
            self.deviceProxyDesired = true
            DispatchQueue.global().async {
                let ok2 = writeDeviceProxy(addr)
                DispatchQueue.main.async {
                    log(ok2 ? "已开启设备代理：\(addr)" : "开启设备代理失败")
                    self.refreshTVProxyState()
                }
            }
        }
    }

    @objc private func disableTVProxy() {
        deviceProxyDesired = false
        DispatchQueue.global().async { [weak self] in
            let ok = writeDeviceProxy("")
            DispatchQueue.main.async {
                guard let self = self else { return }
                log(ok ? "已关闭设备代理" : "关闭设备代理失败")
                self.refreshTVProxyState()
            }
        }
    }

    // 菜单「立即同步到设备」：不等 20 秒的看护节拍，马上体检 + 重写
    @objc private func syncNow() {
        log("手动同步设备代理…")
        let want = "\(lanIPv4()):\(Config.listenPort)"
        refreshHealth { [weak self] ok in
            guard let self = self else { return }
            guard ok else {
                log("链路体检未通过，已跳过（先确认上游代理和中继）")
                return
            }
            self.deviceProxyDesired = true
            DispatchQueue.global().async {
                let okWrite = writeDeviceProxy(want)
                DispatchQueue.main.async {
                    if okWrite {
                        self.proxyWriteFailLogged = false
                        log("已把代理写入设备：\(want)")
                    } else {
                        log("写入设备失败（设备不在线或 USB 调试被关？）")
                    }
                    self.refreshTVProxyState()
                }
            }
        }
    }

    @objc private func toggleBypass() {
        let v = !Config.bypassEnabled
        Config.d.set(v, forKey: "bypassEnabled")
        log("域名直连分流：\(v ? "开启" : "关闭")（\(Config.bypassHosts.joined(separator: ", "))）")
        updateMenuItems()
    }

    @objc private func toggleAutoGuard() {
        autoGuard = !autoGuard
        log(autoGuard ? "已开启自动看护" : "已关闭自动看护")
        rebuildMenu()
    }

    // 快慢分离：每 30 秒回读一次设备代理（便宜），每 10 分钟才做一次真实外网体检（有流量）
    private func guardTick() {
        guard autoGuard else { return }
        guard !Config.deviceAddress.isEmpty else { return }   // 没配设备就不看护
        guardTicks += 1
        refreshTVProxyState { [weak self] in
            guard let self = self else { return }
            guard self.deviceProxyDesired || self.proxyOnDevice else { return }

            let want = "\(lanIPv4()):\(Config.listenPort)"
            let was = self.deviceProxyValue
            let wrong = self.deviceProxyDesired && (isProxyOn(was) ? was : "") != want

            self.ticksSinceHealth += 1
            let due = Double(self.ticksSinceHealth) * self.guardFastInterval >= self.guardHealthInterval
            if due { self.ticksSinceHealth = 0 }

            // 代理不对 → 立刻体检（只在此刻才有额外 curl），通了就写回
            // 到点 → 常规体检，处理“链路死了要撤代理”这条慢路径
            guard wrong || due else { return }
            self.refreshHealth { ok in
                if ok {
                    self.failStreak = 0
                    guard wrong, self.deviceProxyDesired else { return }
                    DispatchQueue.global().async {
                        let okWrite = writeDeviceProxy(want)
                        DispatchQueue.main.async {
                            if okWrite {
                                self.proxyWriteFailLogged = false
                                log(isProxyOn(was)
                                    ? "设备代理地址不对（\(was)），已改为 \(want)"
                                    : "设备代理被清空，已自动恢复：\(want)")
                                self.refreshTVProxyState()
                            } else if !self.proxyWriteFailLogged {
                                self.proxyWriteFailLogged = true   // 设备离线时避免反复刷同一条日志
                                log("恢复设备代理失败（设备不在线？）")
                            }
                        }
                    }
                } else {
                    self.failStreak += 1
                    // 体检失败说明可能真断了：下一拍（30 秒后）立刻复查，不等 10 分钟
                    self.ticksSinceHealth = max(0, Int(ceil(self.guardHealthInterval / self.guardFastInterval)) - 1)
                    if self.failStreak >= 2 && self.proxyOnDevice {
                        DispatchQueue.global().async {
                            _ = writeDeviceProxy("")
                            DispatchQueue.main.async {
                                log("链路连续 \(self.failStreak) 次异常，已自动关闭设备代理")
                                self.refreshTVProxyState()
                            }
                        }
                    }
                }
            }
        }
    }

    // 通过 adb 直接把新地址写进设备的系统代理设置（先体检，不通就不动设备）
    private func pushProxyToTV(_ ip: String) {
        guard !ip.isEmpty, !Config.deviceAddress.isEmpty else { return }
        refreshHealth { [weak self] ok in
            guard let self = self else { return }
            guard ok else {
                log("链路体检未通过，跳过设备代理同步")
                return
            }
            let addr = "\(ip):\(Config.listenPort)"
            DispatchQueue.global().async {
                if writeDeviceProxy(addr) {
                    DispatchQueue.main.async {
                        log("已把新地址同步到设备：\(addr)")
                        self.refreshTVProxyState()
                    }
                } else {
                    DispatchQueue.main.async { log("同步设备失败") }
                }
            }
        }
    }

    // MARK: 睡眠抑制
    private func applySleepAssertion() {
        if keepAwake { acquireSleepAssertion() } else { releaseSleepAssertion() }
    }

    private func acquireSleepAssertion() {
        guard sleepAssertion == 0 else { return }
        var id: IOPMAssertionID = 0
        let reason = "ProxyBridge需要保持网络连通" as CFString
        let r = IOPMAssertionCreateWithName(kIOPMAssertPreventUserIdleSystemSleep as CFString,
                                            IOPMAssertionLevel(kIOPMAssertionLevelOn), reason, &id)
        if r == kIOReturnSuccess { sleepAssertion = id }
    }

    private func releaseSleepAssertion() {
        guard sleepAssertion != 0 else { return }
        IOPMAssertionRelease(sleepAssertion)
        sleepAssertion = 0
    }

    // MARK: 登录项
    private func syncLoginItem(_ enable: Bool) {
        let dir = home.appendingPathComponent("Library/LaunchAgents")
        let plist = dir.appendingPathComponent("com.proxybridge.app.login.plist")
        let uid = getuid()
        if enable {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let xml = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0"><dict>
              <key>Label</key><string>com.proxybridge.app.login</string>
              <key>ProgramArguments</key><array><string>/usr/bin/open</string><string>-a</string><string>\(appPath)</string></array>
              <key>RunAtLoad</key><true/>
            </dict></plist>
            """
            try? xml.write(to: plist, atomically: true, encoding: .utf8)
            shell("/bin/launchctl", ["bootout", "gui/\(uid)/com.proxybridge.app.login"])
            shell("/bin/launchctl", ["bootstrap", "gui/\(uid)", plist.path])
            log("已开启登录自启")
        } else {
            shell("/bin/launchctl", ["bootout", "gui/\(uid)/com.proxybridge.app.login"])
            try? FileManager.default.removeItem(at: plist)
            log("已关闭登录自启")
        }
    }

    @discardableResult
    private func runCapture(_ path: String, _ args: [String]) -> (Int32, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return (-1, "launch failed") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }

    private func shell(_ path: String, _ args: [String]) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        try? p.run()
        p.waitUntilExit()
    }
}

// MARK: - 命令行模式（给脚本/自动化用，不启动 GUI）
let cliArgs = Array(CommandLine.arguments.dropFirst())
if let cmd = cliArgs.first, cmd.hasPrefix("--") {
    switch cmd {
    case "--health":
        let ok = probeRelayHealth()
        print(ok ? "healthy" : "unhealthy")
        exit(ok ? 0 : 1)

    case "--menu-preview":
        let d = AppDelegate()
        d.loadStateForPreview()
        for (title, enabled) in d.menuSnapshot() {
            print((enabled ? "  [可点] " : "        ") + title)
        }
        exit(0)

    case "--upstream":
        let ok = probeHTTPProxy(host: Config.upstreamHost, port: Config.upstreamPort)
        print("upstream=\(Config.upstream) listen=0.0.0.0:\(Config.listenPort) http_proxy=\(ok ? "yes" : "no")")
        exit(ok ? 0 : 1)

    case "--serve":
        logStdout = true
        let relay = RelayServer()
        relay.onState = { st in log("中继状态: \(st)") }
        relay.start()
        log("监听 0.0.0.0:\(Config.listenPort) → 上游 \(Config.upstream)"
            + "；直连分流：\(Config.bypassEnabled ? Config.bypassHosts.joined(separator: ",") : "关闭")")
        RunLoop.main.run()

    case "--detect":
        if let p = detectUpstreamPort() {
            print("found=\(Config.upstreamHost):\(p)")
            exit(0)
        }
        print("not-found (tried \(Config.candidatePorts.map { String($0) }.joined(separator: ",")))")
        exit(1)

    case "--device-proxy-status":
        let cur = readDeviceProxy()
        let ok = probeRelayHealth()
        print("device_proxy=\(cur) relay_health=\(ok ? "ok" : "fail")")
        exit(0)

    case "--device-proxy-on":
        guard !Config.deviceAddress.isEmpty else {
            print("未配置设备地址（defaults write com.proxybridge.app deviceAddress <ip:5555>）")
            exit(2)
        }
        guard probeRelayHealth() else {
            print("链路异常，未设置设备代理")
            exit(2)
        }
        let addr = "\(lanIPv4()):\(Config.listenPort)"
        guard writeDeviceProxy(addr) else {
            print("写入设备代理失败")
            exit(3)
        }
        UserDefaults.standard.set(true, forKey: "deviceProxyDesired")
        DistributedNotificationCenter.default().post(name: Notification.Name("com.proxybridge.app.deviceProxyChanged"), object: nil)
        print("已设置设备代理：\(addr)")
        exit(0)

    case "--device-proxy-off":
        guard writeDeviceProxy("") else {
            print("清除设备代理失败")
            exit(3)
        }
        UserDefaults.standard.set(false, forKey: "deviceProxyDesired")
        DistributedNotificationCenter.default().post(name: Notification.Name("com.proxybridge.app.deviceProxyChanged"), object: nil)
        print("已关闭设备代理")
        exit(0)

    default:
        print("未知参数：\(cmd)")
        print("可用：--health --upstream --detect --menu-preview --device-proxy-status --device-proxy-on --device-proxy-off")
        exit(64)
    }
}

// MARK: - 入口
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()

extension AppDelegate {
    /// 菜单当前应有的样子（GUI 与 `--menu-preview` 共用同一份逻辑，避免两边不一致）
    func menuSnapshot() -> [(String, Bool)] {
        let ip = lanIPv4()
        var rows: [(String, Bool)] = []
        rows.append(("ProxyBridge · 设备代理" + (proxyOnDevice ? " 已开启" : " 未开启"), false))
        switch relayState {
        case .ready: rows.append(("中继：运行中 · 0.0.0.0:\(Config.listenPort) → \(Config.upstream)", false))
        case .starting: rows.append(("中继：正在启动…", false))
        case .failed(let e): rows.append(("中继：启动失败 \(e)", false))
        case .stopped: rows.append(("中继：已停止", false))
        }
        rows.append((upstreamUp ? "上游代理：可用" : "上游代理：不可用（检查代理软件是否在运行）", false))
        rows.append((healthOK ? "链路体检：正常（经中继可访问外网）" : "链路体检：未通过（点按重测）", true))
        rows.append((proxyOnDevice ? "设备代理：已开启 → \(ip):\(Config.listenPort)" : "设备代理：未开启（设备直连）", false))
        rows.append(("复制设备代理地址 \(ip):\(Config.listenPort)", true))
        rows.append(("重新探测上游代理", true))
        rows.append(("开启设备代理", !proxyOnDevice))
        rows.append(("关闭设备代理", proxyOnDevice))
        rows.append(("立即同步到设备（重写代理设置）", true))
        rows.append(("自动看护：链路异常时自动关闭设备代理" + (autoGuard ? "（已开）" : "（已关）"), true))
        return rows
    }
}
