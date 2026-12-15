// Sources/Helper/WGConfig.swift
// helper 自己管理的 WireGuard 隧道:設定檔解析與路由判斷(純函式層,可測)。
//
// 為什麼不用官方 App:它整台機器只有一個 NetworkExtension 行程。2026-12-15 實測,
// 第二條隧道啟動時系統替它建了新的 utun,wireguard-go 卻抓到第一條的:
//
//     Created a new NEVirtualInterface "utun11" from socket
//     Tunnel interface is utun15            ← 是第一條的
//
// 第二條的路由與 DNS 掛在一個沒人讀的 utun 上 —— 收包數 0、100% 掉包,
// 而它的 DNS 變成系統預設解析器,全機查詢逾時。`scutil --nc list` 兩條都說 Connected。
// helper 直接跑 wireguard-go,每條一個行程、一個 utun,就沒有這個問題。

import Foundation

struct WGConfig: Equatable {
    /// 顯示名稱(`# Name = ...` 或匯入時的檔名)。
    var name: String
    /// 介面位址,保留原寫法(`10.9.0.8/32`)—— ifconfig 要的就是這個。
    var addresses: [String] = []
    var dns: [String] = []
    var mtu: Int?
    /// `# Domains = a.example, b.example`:這些網域的查詢交給 `dns`。見 WireGuard.applyResolvers。
    var domains: [String] = []
    /// `# Probe = 10.20.1.1`:判斷「這段活著嗎」用的目標。見 probeTarget。
    var probes: [String] = []
    /// 所有 peer 的 AllowedIPs 聯集,已轉成網段(主機位元清零)。
    var allowedIPs: [String] = []
    /// 每個 peer 的 `Endpoint`(host:port)。
    var endpoints: [String] = []
    /// 交給 `wg setconf` 的內容:只留它認得的欄位。
    var wgText: String = ""

    /// wg setconf 認得的欄位。Address/DNS/MTU/Table/PostUp 這些是 wg-quick 的,
    /// 原樣送進去 `wg` 會直接拒絕整份設定。
    static let interfaceKeys: Set<String> = ["privatekey", "listenport", "fwmark"]
    static let peerKeys: Set<String> = ["publickey", "presharedkey", "allowedips",
                                        "endpoint", "persistentkeepalive"]

    /// 解析失敗回傳原因(給使用者看的),成功回傳設定。
    static func parse(_ text: String, fallbackName: String) -> Result<WGConfig, WGConfigError> {
        var cfg = WGConfig(name: fallbackName)
        var section = ""
        var wgLines: [String] = []
        var hasPrivateKey = false
        var peerCount = 0
        var peersWithKey = 0
        var allowed: [String] = []

        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }

            // 我們自己的擴充欄位寫成註解,官方 App 匯入同一份檔案時才不會報錯。
            if line.hasPrefix("#") {
                let body = line.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces)
                guard let (k, v) = keyValue(body) else { continue }
                switch k {
                case "name": if !v.isEmpty { cfg.name = v }
                case "domains": cfg.domains += list(v)
                case "probe": cfg.probes += list(v)
                default: break
                }
                continue
            }

            if line.hasPrefix("[") {
                section = line.lowercased()
                if section == "[peer]" { peerCount += 1 }
                wgLines.append(line)
                continue
            }

            guard let (key, value) = keyValue(line) else { continue }
            switch section {
            case "[interface]":
                switch key {
                case "address": cfg.addresses += list(value)
                case "dns": cfg.dns += list(value)
                case "mtu": cfg.mtu = Int(value)
                case "privatekey": hasPrivateKey = !value.isEmpty
                default: break
                }
                if interfaceKeys.contains(key) { wgLines.append(line) }
            case "[peer]":
                switch key {
                case "publickey": if !value.isEmpty { peersWithKey += 1 }
                case "allowedips": allowed += list(value)
                case "endpoint": cfg.endpoints.append(value)
                default: break
                }
                if peerKeys.contains(key) { wgLines.append(line) }
            default:
                continue
            }
        }

        guard hasPrivateKey else { return .failure(.missing("PrivateKey")) }
        guard peerCount > 0, peersWithKey == peerCount else { return .failure(.missing("[Peer] 的 PublicKey")) }
        guard !cfg.addresses.isEmpty else { return .failure(.missing("Address")) }
        guard cfg.addresses.allSatisfy({ Prefix($0) != nil }) else {
            return .failure(.invalid("Address 格式不對:\(cfg.addresses.joined(separator: ", "))"))
        }

        var seen: Set<String> = []
        for a in allowed {
            guard let p = Prefix(a) else { return .failure(.invalid("AllowedIPs 格式不對:\(a)")) }
            let n = p.network.normalized
            if seen.insert(n).inserted { cfg.allowedIPs.append(n) }
        }
        cfg.wgText = wgLines.joined(separator: "\n") + "\n"
        return .success(cfg)
    }

    /// 這份設定的探測目標:明訂的 `# Probe` > 落在該段裡的 DNS > 該段第一個主機位址。
    ///
    /// DNS 排第二是實測來的:SITE1 的 DNS 是 `10.20.1.1`,正好就是那段的閘道,
    /// 「它回不回應」比「網段 +1 那台存不存在」可靠得多。
    func probeTarget(for prefix: Prefix) -> String {
        if let p = probes.first(where: { prefix.contains($0) }) { return p }
        if let d = dns.first(where: { prefix.contains($0) }) { return d }
        return prefix.firstHost
    }

    var isFullTunnel: Bool { allowedIPs.contains("0.0.0.0/0") }

    private static func keyValue(_ line: String) -> (String, String)? {
        guard let eq = line.firstIndex(of: "=") else { return nil }
        let k = line[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
        let v = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
        return k.isEmpty ? nil : (k, v)
    }

    private static func list(_ v: String) -> [String] {
        v.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// 檔名與狀態檔用的代號。顯示名稱常帶空白(`OFFICE 2`),不能直接拿來當路徑。
    static func slug(_ name: String) -> String {
        var out = ""
        var lastDash = true
        for ch in name.lowercased() {
            if ch.isASCII, ch.isLetter || ch.isNumber {
                out.append(ch)
                lastDash = false
            } else if !lastDash {
                out.append("-")
                lastDash = true
            }
        }
        while out.hasSuffix("-") { out.removeLast() }
        return out.isEmpty ? "tunnel" : String(out.prefix(32))
    }
}

enum WGConfigError: Error, Equatable, CustomStringConvertible {
    case missing(String)
    case invalid(String)

    var description: String {
        switch self {
        case .missing(let what): "設定檔缺少 \(what)"
        case .invalid(let why): why
        }
    }
}

// MARK: - 路由表

/// `netstat -rn -f inet` 的一列。
struct RouteEntry: Equatable {
    let prefix: Prefix
    let interface: String
    let scoped: Bool
}

enum RouteTable {
    /// netstat 的目的地欄位是縮寫:`10.20/24`、`10.20.1/30`、`192.168.66`(沒寫長度 =
    /// 寫了幾個八位元組就是幾乘八)、`10.9.0.8`(帶 H 旗標 = 主機)。
    static func parseDestination(_ dest: String, isHost: Bool) -> Prefix? {
        if dest == "default" { return Prefix("0.0.0.0/0") }
        let parts = dest.split(separator: "/", maxSplits: 1).map(String.init)
        // `link#` 或帶 `%` 的 scope 不是網段。
        guard let first = parts.first, !first.contains("%"), !first.contains("#") else { return nil }
        let octets = first.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...4).contains(octets.count), octets.allSatisfy({ UInt8($0) != nil }) else { return nil }
        let padded = (octets.map(String.init) + Array(repeating: "0", count: 4 - octets.count))
            .joined(separator: ".")
        let length: Int
        if parts.count == 2 {
            guard let n = Int(parts[1]) else { return nil }
            length = n
        } else {
            length = isHost ? 32 : octets.count * 8
        }
        return Prefix("\(padded)/\(length)")
    }

    static func parse(_ netstat: String) -> [RouteEntry] {
        var out: [RouteEntry] = []
        for line in netstat.split(separator: "\n") {
            let cols = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            // Destination Gateway Flags Netif [Expire]
            guard cols.count >= 4, cols[0] != "Destination" else { continue }
            let flags = cols[2]
            guard flags.contains("U"),
                  let p = parseDestination(cols[0], isHost: flags.contains("H"))
            else { continue }
            out.append(RouteEntry(prefix: p, interface: cols[3], scoped: flags.contains("I")))
        }
        return out
    }

    /// 同一段(完全相同的網段)由哪些**別的**介面宣告著。我們自己加的切半路由不算 ——
    /// 它們長一位,不會等於 `prefix`。
    static func others(for prefix: Prefix, in table: [RouteEntry], excluding iface: String) -> [String] {
        var seen: [String] = []
        for e in table where e.prefix == prefix.network && e.interface != iface
            && !e.interface.hasPrefix("lo") && !seen.contains(e.interface) {
            seen.append(e.interface)
        }
        return seen
    }
}

// MARK: - 重疊時挑哪一條

enum OverlapChoice: Equatable {
    /// 走我們的 WireGuard。
    case ours
    /// 走對方(Tailscale 之類)。
    case theirs(String)
    /// 兩邊都量不到:不動現狀。
    case keep
}

enum OverlapPolicy {
    /// 「讀不到 / 量不到的時候不動」:兩邊都死就 keep,不要猜。
    ///
    /// 兩邊都活時選我們的:使用者是特地把這條 WireGuard 開起來的,而且這樣
    /// 決定是穩定的 —— 用延遲比的話兩邊差不多時會每分鐘來回切換。
    static func choose(oursAlive: Bool, theirs: String, theirsAlive: Bool) -> OverlapChoice {
        switch (oursAlive, theirsAlive) {
        case (true, _): .ours
        case (false, true): .theirs(theirs)
        case (false, false): .keep
        }
    }
}
