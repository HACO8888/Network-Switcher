// Sources/Helper/VPNEndpoints.swift
// 找出這台機器上每一條 VPN 設定的對端位址。
//
// 為什麼需要:WARP 連線時,任何沒被排除的目的地都走 WARP 的 utun ——
// 包括 WireGuard 自己的端點。實測 WARP 一上線,`route -n get <端點>` 就回 utun12,
// 隧道 100% 掉包;把端點以 /32 排除之後立刻恢復。所以端點得在 WARP 那邊排除,
// 而排除清單要跟得上使用者新增的 VPN 設定,就得自己找。
//
// 為什麼走 scutil 而不是讀 /Library/Preferences/com.apple.networkextension.plist:
// 那個檔是 NSKeyedArchiver,類別是 NetworkExtension 的私有型別,解不開。
// `scutil --nc show <名稱>` 直接給 RemoteAddress,不需要碰鑰匙圈(AllowedIPs 在鑰匙圈裡,我們不需要)。

import Foundation

struct VPNEndpoint: Equatable {
    let service: String
    /// RemoteAddress 去掉埠號之後的樣子:IP 或主機名。
    let host: String
    /// 解析後的 IP。主機名解不出來就是空陣列 —— 呼叫端該跳過,不該猜。
    let addresses: [String]
}

enum VPNEndpoints {
    /// Tailscale 的設定沒有單一端點,它的位址由固定排除項處理。
    static let ignoredProviders = ["io.tailscale.ipn.macsys"]

    /// `scutil --nc list` 每行長這樣:
    /// `* (Connected)      <uuid> VPN (com.wireguard.macos) "OFFICE 2"   [VPN:com.wireguard.macos]`
    /// 只要 `VPN (` 開頭的那種;PPPoE 那類是 `PPP -->`,不是我們要的。
    static func parseServiceNames(_ listOutput: String) -> [String] {
        var names: [String] = []
        for line in listOutput.split(separator: "\n") {
            guard line.contains(" VPN ("), let open = line.firstIndex(of: "\"") else { continue }
            let rest = line[line.index(after: open)...]
            guard let close = rest.firstIndex(of: "\"") else { continue }
            names.append(String(rest[..<close]))
        }
        return names
    }

    static func parseRemoteAddress(_ showOutput: String) -> String? {
        field("RemoteAddress", in: showOutput)
    }

    static func parseProvider(_ showOutput: String) -> String? {
        field("NEProviderBundleIdentifier", in: showOutput)
    }

    private static func field(_ key: String, in text: String) -> String? {
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: ":", maxSplits: 1).map {
                $0.trimmingCharacters(in: .whitespaces)
            }
            if parts.count == 2, parts[0] == key, !parts[1].isEmpty { return parts[1] }
        }
        return nil
    }

    /// `host:port`、`[v6]:port`、或沒有埠號。純 IPv6 不帶中括號時冒號很多,
    /// 不能用「最後一個冒號」去切 —— 只有中括號形式才有埠號。
    static func stripPort(_ hostPort: String) -> String {
        if hostPort.hasPrefix("[") {
            guard let close = hostPort.firstIndex(of: "]") else { return hostPort }
            return String(hostPort[hostPort.index(after: hostPort.startIndex)..<close])
        }
        let colons = hostPort.filter { $0 == ":" }.count
        guard colons == 1, let idx = hostPort.lastIndex(of: ":") else { return hostPort }
        return String(hostPort[..<idx])
    }

    /// 跑指令、解析、解主機名。任何一步讀不到就跳過那一條並留 log,不影響其他設定。
    static func discover() -> [VPNEndpoint] {
        let list = run("/usr/sbin/scutil", ["--nc", "list"], timeout: 10)
        guard list.status == 0 else {
            Log.write("scutil --nc list 失敗:\(list.out.prefix(200))")
            return []
        }
        var out: [VPNEndpoint] = []
        for name in parseServiceNames(list.out) {
            let show = run("/usr/sbin/scutil", ["--nc", "show", name], timeout: 10)
            guard show.status == 0 else { continue }
            if let provider = parseProvider(show.out),
               ignoredProviders.contains(where: { provider.hasPrefix($0) }) { continue }
            guard let remote = parseRemoteAddress(show.out) else { continue }
            if remote == "Multiple endpoints" {
                Log.write("VPN 設定「\(name)」端點是 Multiple endpoints,無法排除,跳過")
                continue
            }
            let host = stripPort(remote)
            let addresses = resolve(host)
            if addresses.isEmpty { Log.write("VPN 設定「\(name)」的端點 \(host) 解析不到,先不動") }
            out.append(VPNEndpoint(service: name, host: host, addresses: addresses))
        }
        return out
    }

    /// 是 IP 就原樣回;是主機名就問系統解析器。
    static func resolve(_ host: String) -> [String] {
        if Prefix(host) != nil { return [host] }
        var hints = addrinfo()
        hints.ai_socktype = SOCK_DGRAM
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &res) == 0, let first = res else { return [] }
        defer { freeaddrinfo(res) }
        var found: [String] = []
        for info in sequence(first: first, next: { $0.pointee.ai_next }) {
            var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(info.pointee.ai_addr, info.pointee.ai_addrlen,
                           &buf, socklen_t(buf.count), nil, 0, NI_NUMERICHOST) == 0 {
                let ip = String(cString: buf)
                if !found.contains(ip) { found.append(ip) }
            }
        }
        return found
    }
}
