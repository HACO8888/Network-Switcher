// DNS Switcher 特權助手
//
// 以 root 常駐(LaunchDaemon),透過 unix socket 接受選單列 App 的指令。
// 只認四個固定模式,不接受任意參數 — 沒有指令注入面。

import Foundation

// MARK: - 模式定義

struct Mode {
    let id: String
    let label: String
    /// 空陣列代表交還 DHCP。
    let servers: [String]
}

let modes: [Mode] = [
    Mode(id: "campus", label: "校內解析器", servers: ["192.0.2.1", "192.0.2.2"]),
    Mode(id: "tunnel", label: "挖地道", servers: ["127.0.0.1"]),
    Mode(id: "outside", label: "牆外的世界", servers: ["127.0.0.2"]),
    Mode(id: "default", label: "原始狀態", servers: []),
]

let socketPath = "/var/run/tw.haco.dnsswitcher.sock"

// MARK: - 找出目前上網用的網路服務

/// 回傳擁有預設路由的介面對應的網路服務名稱(例如 "Wi-Fi")。
///
/// 不寫死 Wi-Fi — 這台機器平常走 USB 乙太網路。
func activeService() -> String? {
    let route = run("/sbin/route", ["-n", "get", "default"]).out
    guard let line = route.split(separator: "\n").first(where: { $0.contains("interface:") }),
          let dev = line.split(separator: ":").last?.trimmingCharacters(in: .whitespaces)
    else { return nil }

    let order = run("/usr/sbin/networksetup", ["-listnetworkserviceorder"]).out
    // 格式:"(1) Wi-Fi" 後面接 "(Hardware Port: Wi-Fi, Device: en0)"
    var pendingName: String?
    for raw in order.split(separator: "\n") {
        let line = String(raw)
        if line.hasPrefix("("), let close = line.firstIndex(of: ")") {
            let name = line[line.index(after: close)...].trimmingCharacters(in: .whitespaces)
            if !name.isEmpty, !line.contains("Hardware Port:") { pendingName = name }
        }
        if line.contains("Device: \(dev))"), let name = pendingName {
            return name
        }
    }
    return nil
}

// MARK: - 讀寫 DNS

func currentServers(service: String) -> [String] {
    let out = run("/usr/sbin/networksetup", ["-getdnsservers", service]).out
    if out.contains("aren't any DNS Servers set") { return [] }
    return out.split(separator: "\n")
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty }
}

func currentMode(service: String) -> String {
    let now = Set(currentServers(service: service))
    for mode in modes where Set(mode.servers) == now { return mode.id }
    return "custom"
}

func flushSystemCache() {
    run("/usr/bin/dscacheutil", ["-flushcache"])
    run("/usr/bin/killall", ["-HUP", "mDNSResponder"])
}

/// 127.0.0.2 預設不存在,轉發器要靠它才能綁定。
func ensureLoopbackAlias() {
    let out = run("/sbin/ifconfig", ["lo0"]).out
    if !out.contains("127.0.0.2") {
        run("/sbin/ifconfig", ["lo0", "alias", "127.0.0.2", "up"])
    }
}

/// 切換前先確認轉發器真的有在回應,免得靜默切到一個死掉的解析器。
func forwarderAlive(_ address: String) -> Bool {
    let probe = run("/usr/bin/dig", ["+short", "+time=2", "+tries=1", "@\(address)", "example.com"])
    return probe.status == 0 && !probe.out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
}

// MARK: - 套用模式

func apply(modeID: String) -> [String: Any] {
    guard let mode = modes.first(where: { $0.id == modeID }) else {
        return ["ok": false, "error": "不認識的模式"]
    }
    guard let service = activeService() else {
        return ["ok": false, "error": "找不到目前使用中的網路服務"]
    }

    ensureLoopbackAlias()

    if let loopback = mode.servers.first, loopback.hasPrefix("127."), !forwarderAlive(loopback) {
        return ["ok": false, "error": "\(mode.label) 的轉發器沒有回應,已保留原設定"]
    }

    let args = ["-setdnsservers", service] + (mode.servers.isEmpty ? ["Empty"] : mode.servers)
    let result = run("/usr/sbin/networksetup", args)
    guard result.status == 0 else {
        return ["ok": false, "error": "設定失敗:\(result.out.trimmingCharacters(in: .whitespacesAndNewlines))"]
    }
    flushSystemCache()

    return ["ok": true, "mode": currentMode(service: service), "service": service,
            "servers": currentServers(service: service)]
}

func status() -> [String: Any] {
    guard let service = activeService() else {
        return ["ok": false, "error": "找不到目前使用中的網路服務"]
    }
    var out: [String: Any] = [
        "ok": true, "mode": currentMode(service: service), "service": service,
        "servers": currentServers(service: service),
    ]
    // 跳板狀態一併帶回,選單只要一次往返就能畫出完整畫面。
    out.merge(Relay.status()) { existing, _ in existing }
    return out
}

// MARK: - Socket 伺服器

func reply(_ fd: Int32, _ payload: [String: Any]) {
    guard var data = try? JSONSerialization.data(withJSONObject: payload) else { return }
    data.append(0x0A)
    data.withUnsafeBytes { _ = write(fd, $0.baseAddress, $0.count) }
}

func serve() {
    unlink(socketPath)
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { exit(1) }

    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    _ = withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
        socketPath.withCString { src in
            strncpy(UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: CChar.self), src, 103)
        }
    }
    let size = socklen_t(MemoryLayout<sockaddr_un>.size)
    let bound = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, size) }
    }
    guard bound == 0, listen(fd, 8) == 0 else { exit(1) }

    // 只讓 admin 群組的使用者下指令。
    chmod(socketPath, 0o660)
    let adminGID: gid_t = getgrnam("admin")?.pointee.gr_gid ?? 80
    chown(socketPath, 0, adminGID)

    ensureLoopbackAlias()

    while true {
        let client = accept(fd, nil, nil)
        if client < 0 { continue }
        var buf = [UInt8](repeating: 0, count: 256)
        let n = read(client, &buf, buf.count)
        let line = n > 0
            ? String(decoding: buf[0..<n], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            : ""
        let parts = line.split(separator: " ", maxSplits: 1).map(String.init)

        switch parts.first {
        case "status":
            reply(client, status())
        case "set" where parts.count == 2:
            reply(client, apply(modeID: parts[1]))
        case "relay" where parts.count == 2:
            if let target = RelayMode(rawValue: parts[1]) {
                var out = Relay.set(target)
                if out["ok"] as? Bool == true { out.merge(status()) { a, _ in a } }
                reply(client, out)
            } else {
                reply(client, ["ok": false, "error": "不認識的跳板模式"])
            }
        case "relay-add" where parts.count == 2:
            reply(client, Relay.addWatch(parts[1]))
        case "relay-probe":
            var out = Relay.status()
            out["added"] = Relay.probe()
            reply(client, out)
        default:
            reply(client, ["ok": false, "error": "指令格式錯誤"])
        }
        close(client)
    }
}

Relay.restoreSavedMode()
serve()
