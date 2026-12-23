# VPN 共存(helper 接手 WARP 排除清單)實作計畫

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** helper 自己找出所有 VPN 設定的端點,把它們(連同跳板主機與 Tailscale 固定項)維持在 WARP 的排除清單裡,讓 WireGuard、WARP、Tailscale 同時開著互不打斷;順手修掉「只剩 VPN 介面時 helper 自我重啟」。

**Architecture:** 三個新檔各管一件事:`CIDR.swift` 做網段解析與重疊判斷(純函式),`VPNEndpoints.swift` 從 `scutil --nc` 找端點,`WARP.swift` 讀 `warp-cli` 現況、算差集、批次套用並記帳。`main.swift` 的每分鐘自檢與網路變更各多呼叫一次 `WARP.reconcile(reason:)`。純函式全部進一個不依賴 root 的測試執行檔。

**Tech Stack:** Swift(`swiftc`,無套件管理)、`scutil`、`warp-cli`(消費者版)、bash 驗證腳本。

**Spec:** `docs/superpowers/specs/2026-09-02-vpn-coexistence-design.md`

## Global Constraints

- 編譯用 `./build.sh`,SourceKit 的紅字不算數(見 `CLAUDE.md`)。
- 改了 `Sources/Helper/` 之後要 `sudo ./install.sh` 才生效;agent 跑不了,請使用者執行。
- 註解寫**為什麼**與**踩過的坑**,用中文,比照 `DNSMode.swift` 的密度。
- helper 是常駐 root daemon:任何判斷先問「讀不到的時候會怎樣」,讀不到就**不動**。
- 不加任何跟 `Relay.routes()` 重疊的網段進 WARP;不加 WARP 自己的解析器(`cloudflare-dns.com`、`162.159.36.1`、`162.159.46.1`)。
- 只提交自己動到的檔案,不用 `git add -A`;commit message 英文、Conventional Commits、不加署名。
- 規格與 README 裡的位址一律 RFC 5737 範例值;真實位址只存在 `memory/`(已 gitignore)。

---

## 檔案結構

| 檔案 | 責任 |
|---|---|
| `Sources/Helper/CIDR.swift`(新) | `Prefix` 型別:解析 `a.b.c.d/nn` 與 IPv6 `/nn`,`overlaps(_:)`。純函式。 |
| `Sources/Helper/VPNEndpoints.swift`(新) | 解析 `scutil --nc list` / `show` 的文字;`discover()` 跑指令、解析主機名,回 `[Endpoint]`。 |
| `Sources/Helper/WARP.swift`(新) | 解析 `warp-cli` 五種輸出;`desired(...)`、`plan(...)` 純函式;`warp-excludes.txt` 記帳;`reconcile(reason:)`。 |
| `Sources/Helper/NetworkService.swift`(改) | `liveInterfaces()` 跳過 point-to-point 介面;抽出 `countsAsLive(flags:)`。 |
| `Sources/Helper/main.swift`(改) | 自檢與網路變更呼叫 `WARP.reconcile`。 |
| `Tests/Helper/main.swift`(新) | 迷你斷言 + 所有純函式測試。 |
| `scripts/test-helper.sh`(新) | 把 `Sources/Helper/*.swift`(去掉 `main.swift`)與 `Tests/Helper/main.swift` 編成一支執行檔並跑。 |
| `scripts/verify-split.sh`(改) | 新增「WireGuard」一節。 |
| `README.md`(改) | 「跟 Cloudflare WARP 共存」改寫成「helper 自動維護」,保留原理與手動救援。 |

---

### Task 1: 測試執行檔

**Files:**
- Create: `Tests/Helper/main.swift`
- Create: `scripts/test-helper.sh`

**Interfaces:**
- Produces: `func check(_ name: String, _ ok: @autoclosure () -> Bool, file: StaticString = #file, line: UInt = #line)`、`func finish() -> Never`。後面每個 task 都往 `Tests/Helper/main.swift` 加 `check(...)`。

- [ ] **Step 1: 寫測試腳本**

```bash
cat > scripts/test-helper.sh <<'EOF'
#!/bin/bash
# 只編純函式那一層。main.swift 有頂層程式碼(開 socket、進迴圈),
# 排除它之後其餘檔案照樣編得過 —— 2026-09-02 實測。
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
SRC=$(ls Sources/Helper/*.swift | grep -v '/main\.swift$')
swiftc $SRC Tests/Helper/main.swift -o build/helper-tests
build/helper-tests
EOF
chmod +x scripts/test-helper.sh
```

- [ ] **Step 2: 寫測試主檔(先只有一個 sanity check)**

```swift
// Tests/Helper/main.swift
// 沒有 XCTest:helper 是 swiftc 直接編的單一執行檔,不是 SwiftPM 專案。
// 這裡的斷言夠用,而且一眼看得出哪一條掛了。
import Foundation

var failures = 0
func check(_ name: String, _ ok: @autoclosure () -> Bool,
           file: StaticString = #file, line: UInt = #line) {
    if ok() { print("  ✓ \(name)") } else { failures += 1; print("  ✗ \(name)  (\(file):\(line))") }
}
func finish() -> Never {
    print(failures == 0 ? "all passed" : "\(failures) failed")
    exit(failures == 0 ? 0 : 1)
}

check("sanity", 1 + 1 == 2)

finish()
```

- [ ] **Step 3: 跑一次**

Run: `./scripts/test-helper.sh`
Expected: `✓ sanity` 與 `all passed`,exit 0。

- [ ] **Step 4: Commit**

```bash
git add Tests/Helper/main.swift scripts/test-helper.sh
git commit -m "test(helper): add a minimal test binary for pure helper logic"
```

---

### Task 2: CIDR 解析與重疊判斷

**Files:**
- Create: `Sources/Helper/CIDR.swift`
- Test: `Tests/Helper/main.swift`

**Interfaces:**
- Produces: `struct Prefix: Equatable { init?(_ text: String); let isV6: Bool; func overlaps(_ other: Prefix) -> Bool; var normalized: String }`。`Prefix("1.2.3.4")` 等同 `/32`;`Prefix("::1")` 等同 `/128`。

- [ ] **Step 1: 先寫測試(會編不過)**

在 `Tests/Helper/main.swift` 的 `finish()` 之前加:

```swift
print("CIDR")
check("v4 host implies /32", Prefix("192.0.2.10")?.normalized == "192.0.2.10/32")
check("v4 overlap inside", Prefix("192.200.0.0/24")!.overlaps(Prefix("192.200.0.117/32")!))
check("v4 overlap symmetric", Prefix("192.200.0.117/32")!.overlaps(Prefix("192.200.0.0/24")!))
check("v4 no overlap", !Prefix("192.200.0.0/24")!.overlaps(Prefix("192.200.1.0/24")!))
check("v6 host implies /128", Prefix("2606:b740:49::1")?.normalized == "2606:b740:49::1/128")
check("v6 overlap", Prefix("2606:b740:49::/48")!.overlaps(Prefix("2606:b740:49:1::5/128")!))
check("v4 vs v6 never overlap", !Prefix("10.0.0.0/8")!.overlaps(Prefix("fd00::/8")!))
check("garbage is nil", Prefix("Multiple endpoints") == nil)
check("bad mask is nil", Prefix("10.0.0.0/33") == nil)
```

- [ ] **Step 2: 跑,確認編不過**

Run: `./scripts/test-helper.sh`
Expected: 編譯錯誤 `cannot find 'Prefix' in scope`。

- [ ] **Step 3: 實作**

```swift
// Sources/Helper/CIDR.swift
// 網段的最小工具。只做「解析」與「重不重疊」兩件事 ——
// WARP 那一側的硬性防護要靠它:任何要加進排除清單的網段,
// 一旦跟跳板路由重疊就得丟掉(理由見 README「IPv4 的兩段不要排除」)。

import Foundation

struct Prefix: Equatable {
    /// 位址的位元,v4 佔 32 位、v6 佔 128 位,都放進 16 bytes 方便比對。
    private let bytes: [UInt8]
    let length: Int
    let isV6: Bool

    /// 沒有 `/nn` 就當單一位址。解析失敗回 nil —— 呼叫端該把它當「不是網段」處理,不是當 0/0。
    init?(_ text: String) {
        let parts = text.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 1 || parts.count == 2 else { return nil }
        let address = parts[0].trimmingCharacters(in: .whitespaces)

        var v4 = in_addr()
        var v6 = in6_addr()
        if inet_pton(AF_INET, address, &v4) == 1 {
            isV6 = false
            bytes = withUnsafeBytes(of: &v4) { Array($0) }
        } else if inet_pton(AF_INET6, address, &v6) == 1 {
            isV6 = true
            bytes = withUnsafeBytes(of: &v6) { Array($0) }
        } else {
            return nil
        }

        let maxLength = isV6 ? 128 : 32
        if parts.count == 2 {
            guard let n = Int(parts[1]), (0...maxLength).contains(n) else { return nil }
            length = n
        } else {
            length = maxLength
        }
    }

    /// 兩個網段有交集 ⇔ 較短的那個前綴同時是兩者的前綴。
    func overlaps(_ other: Prefix) -> Bool {
        guard isV6 == other.isV6 else { return false }
        let n = min(length, other.length)
        return Prefix.prefixBits(bytes, n) == Prefix.prefixBits(other.bytes, n)
    }

    /// 統一的字串形式(單一位址也帶 /32 或 /128),拿來跟記帳檔與 warp-cli 的輸出比對。
    var normalized: String {
        var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        let text: String = bytes.withUnsafeBufferPointer { p in
            _ = inet_ntop(isV6 ? AF_INET6 : AF_INET, p.baseAddress, &buf, socklen_t(buf.count))
            return String(cString: buf)
        }
        return "\(text)/\(length)"
    }

    private static func prefixBits(_ b: [UInt8], _ n: Int) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: b.count)
        var remaining = n
        for i in 0..<b.count where remaining > 0 {
            let take = min(8, remaining)
            out[i] = b[i] & UInt8(truncatingIfNeeded: 0xFF << (8 - take))
            remaining -= take
        }
        return out
    }
}
```

- [ ] **Step 4: 跑測試**

Run: `./scripts/test-helper.sh`
Expected: CIDR 九條全 ✓。

- [ ] **Step 5: Commit**

```bash
git add Sources/Helper/CIDR.swift Tests/Helper/main.swift
git commit -m "feat(helper): add Prefix type for CIDR parsing and overlap checks"
```

---

### Task 3: VPN 端點探索

**Files:**
- Create: `Sources/Helper/VPNEndpoints.swift`
- Test: `Tests/Helper/main.swift`

**Interfaces:**
- Consumes: `run(_:_:timeout:)`(`Shell.swift`)、`Log.write`。
- Produces:
  - `struct VPNEndpoint: Equatable { let service: String; let host: String; let addresses: [String] }`(`addresses` 是已解析、無埠號的 IP 字串)
  - `enum VPNEndpoints { static func parseServiceNames(_ listOutput: String) -> [String]; static func parseRemoteAddress(_ showOutput: String) -> String?; static func parseProvider(_ showOutput: String) -> String?; static func stripPort(_ hostPort: String) -> String; static func discover() -> [VPNEndpoint] }`

- [ ] **Step 1: 寫測試**

在 `finish()` 之前加:

```swift
print("VPNEndpoints")
let ncList = """
Available network connection services in the current set (*=enabled):
* (Disconnected)   00000000-0000-0000-0000-000000000001 VPN (com.wireguard.macos) "SITE2 MGMT"                      [VPN:com.wireguard.macos]
* (Connected)      00000000-0000-0000-0000-000000000002 VPN (com.wireguard.macos) "OFFICE 2"                         [VPN:com.wireguard.macos]
* (Disconnected)   00000000-0000-0000-0000-000000000003 PPP --> USB 10/100/1000 LAN "PPPoE"                          [PPP:Ethernet]
* (Connecting)     00000000-0000-0000-0000-000000000004 VPN (io.tailscale.ipn.macsys) "Tailscale"                      [VPN:io.tailscale.ipn.macsys]
"""
check("list: only VPN services, in order",
      VPNEndpoints.parseServiceNames(ncList) == ["SITE2 MGMT", "OFFICE 2", "Tailscale"])
let ncShow = """
* (Connected)      00000000-0000-0000-0000-000000000002 VPN (com.wireguard.macos) "OFFICE 2"                         [VPN:com.wireguard.macos]
VPN <dictionary> {
  AuthenticationMethod : Password
  NEProviderBundleIdentifier : com.wireguard.macos.network-extension
  RemoteAddress : 198.51.100.20:32857
}
"""
check("show: remote address", VPNEndpoints.parseRemoteAddress(ncShow) == "198.51.100.20:32857")
check("show: provider", VPNEndpoints.parseProvider(ncShow) == "com.wireguard.macos.network-extension")
check("show: missing remote is nil", VPNEndpoints.parseRemoteAddress("VPN <dictionary> {\n}") == nil)
check("stripPort v4", VPNEndpoints.stripPort("198.51.100.20:32857") == "198.51.100.20")
check("stripPort host", VPNEndpoints.stripPort("vpn.example.com:51820") == "vpn.example.com")
check("stripPort bracketed v6", VPNEndpoints.stripPort("[2001:db8::1]:51820") == "2001:db8::1")
check("stripPort bare v6 untouched", VPNEndpoints.stripPort("2001:db8::1") == "2001:db8::1")
check("stripPort no port", VPNEndpoints.stripPort("198.51.100.20") == "198.51.100.20")
```

- [ ] **Step 2: 跑,確認編不過**

Run: `./scripts/test-helper.sh`
Expected: `cannot find 'VPNEndpoints' in scope`。

- [ ] **Step 3: 實作**

```swift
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
```

- [ ] **Step 4: 跑測試**

Run: `./scripts/test-helper.sh`
Expected: VPNEndpoints 九條全 ✓。

- [ ] **Step 5: Commit**

```bash
git add Sources/Helper/VPNEndpoints.swift Tests/Helper/main.swift
git commit -m "feat(helper): discover VPN endpoints from scutil network connections"
```

---

### Task 4: WARP 調和 —— 純函式(解析、期望集合、差集)

**Files:**
- Create: `Sources/Helper/WARP.swift`
- Test: `Tests/Helper/main.swift`

**Interfaces:**
- Consumes: `Prefix`、`VPNEndpoint`。
- Produces:
  - `struct WARPSet: Equatable { var ranges: Set<String>; var hosts: Set<String>; var fallbacks: Set<String> }`(`ranges` 一律 `Prefix.normalized` 形式)
  - `enum WARP`:
    - `static func parseAccountType(_ registrationShow: String) -> String?`
    - `static func parseIsExcludeMode(_ settings: String) -> Bool?`(讀不到回 nil)
    - `static func parseConnected(_ status: String) -> Bool?`
    - `static func parseListSection(_ output: String) -> Set<String>`(去掉標題行與 ` (CLI exclude)` 尾巴)
    - `static func desired(endpoints: [VPNEndpoint], relayHost: String, relayRoutes: [String]) -> (set: WARPSet, dropped: [String])`
    - `static func plan(desired: WARPSet, current: WARPSet, ledger: WARPSet) -> (add: WARPSet, remove: WARPSet, ledger: WARPSet)`
  - 常數:`WARP.tailscaleRanges`、`WARP.tailscaleHosts`、`WARP.fallbackDomains`、`WARP.resolverGuard`。

- [ ] **Step 1: 寫測試**

在 `finish()` 之前加:

```swift
print("WARP parsers")
check("account type", WARP.parseAccountType("Account type: Free\nID: x") == "Free")
check("account type missing", WARP.parseAccountType("nothing") == nil)
check("exclude mode", WARP.parseIsExcludeMode("(user set)\tExclude mode, with hosts/ips:\n  10.0.0.0/8") == true)
check("include mode", WARP.parseIsExcludeMode("(user set)\tInclude mode, with hosts/ips:\n") == false)
check("mode unknown", WARP.parseIsExcludeMode("") == nil)
check("connected", WARP.parseConnected("Status update: Connected\nNetwork: healthy") == true)
check("disconnected", WARP.parseConnected("Status update: Disconnected\nReason: Settings Changed") == false)
check("status unknown", WARP.parseConnected("garbage") == nil)
check("list section strips tags",
      WARP.parseListSection("Excluded routes:\n  10.0.0.0/8\n  100.64.0.0/10 (CLI exclude)\n")
        == ["10.0.0.0/8", "100.64.0.0/10"])
check("host list", WARP.parseListSection("Excluded hosts:\n  login.tailscale.com (CLI exclude)\n") == ["login.tailscale.com"])

print("WARP desired")
let eps = [
    VPNEndpoint(service: "OFFICE 2", host: "198.51.100.20", addresses: ["198.51.100.20"]),
    VPNEndpoint(service: "Full Tunnel", host: "198.51.100.20", addresses: ["198.51.100.20"]),
    VPNEndpoint(service: "SITE1", host: "vpn.example.com", addresses: []),
    VPNEndpoint(service: "Bad", host: "192.200.0.5", addresses: ["192.200.0.5"]),
]
let d = WARP.desired(endpoints: eps, relayHost: "203.0.113.10",
                     relayRoutes: ["192.200.0.0/24", "199.165.136.0/24"])
check("endpoint /32 present once", d.set.ranges.contains("198.51.100.20/32"))
check("relay host /32 present", d.set.ranges.contains("203.0.113.10/32"))
check("tailscale v6 ranges present", d.set.ranges.isSuperset(of: WARP.tailscaleRanges))
check("tailscale hosts present", d.set.hosts == Set(WARP.tailscaleHosts))
check("fallback ts.net present", d.set.fallbacks == ["ts.net"])
check("overlapping relay route dropped", !d.set.ranges.contains("192.200.0.5/32"))
check("dropped is reported", d.dropped == ["192.200.0.5/32"])
check("unresolved host contributes nothing", !d.set.ranges.contains { $0.hasPrefix("vpn") })
check("empty relay host adds nothing", WARP.desired(endpoints: [], relayHost: "", relayRoutes: []).set.ranges
        == Set(WARP.tailscaleRanges))
check("resolver guard blocks cloudflare-dns",
      WARP.desired(endpoints: [VPNEndpoint(service: "x", host: "162.159.36.1", addresses: ["162.159.36.1"])],
                   relayHost: "", relayRoutes: []).dropped == ["162.159.36.1/32"])

print("WARP plan")
let desired = WARPSet(ranges: ["198.51.100.20/32", "203.0.113.10/32"], hosts: ["login.tailscale.com"], fallbacks: ["ts.net"])
let current = WARPSet(ranges: ["10.0.0.0/8", "203.0.113.10/32", "192.0.2.99/32"], hosts: [], fallbacks: ["corp"])
let ledger  = WARPSet(ranges: ["192.0.2.99/32"], hosts: [], fallbacks: [])
let p = WARP.plan(desired: desired, current: current, ledger: ledger)
check("adds what is missing", p.add.ranges == ["198.51.100.20/32"] && p.add.hosts == ["login.tailscale.com"] && p.add.fallbacks == ["ts.net"])
check("removes only ledgered stale entries", p.remove.ranges == ["192.0.2.99/32"] && p.remove.hosts.isEmpty && p.remove.fallbacks.isEmpty)
check("never removes foreign entries", !p.remove.ranges.contains("10.0.0.0/8"))
check("adopts pre-existing desired entry into ledger", p.ledger.ranges.contains("203.0.113.10/32"))
check("ledger drops removed entry", !p.ledger.ranges.contains("192.0.2.99/32"))
check("ledger equals desired after apply", p.ledger == desired)
```

- [ ] **Step 2: 跑,確認編不過**

Run: `./scripts/test-helper.sh`
Expected: `cannot find 'WARP' in scope`。

- [ ] **Step 3: 實作純函式部分**

```swift
// Sources/Helper/WARP.swift
// 讓 Cloudflare WARP 的排除清單跟得上這台機器的其他隧道。
//
// WARP 是預設出口。任何**不該**走它的東西 —— 跳板主機的 SSH、每一條 WireGuard 的端點、
// Tailscale 的 IPv6 段與登入主機 —— 都得在它的 split tunnel 排除,否則會變成隧道套隧道:
// 輕則慢,重則像 WireGuard 那樣直接 100% 掉包(2026-09-02 實測)。
//
// 這裡做的是「調和」不是「設定」:每分鐘讀現況、算差集、只補缺的、只移自己加過的。
// 使用者或 WARP 預設放進去的東西(RFC1918、100.64/10)一概不碰、也不記帳 ——
// 記了就會在哪天「不再需要」時被誤刪。
//
// 兩條硬規則,理由都寫在 README「跟 Cloudflare WARP 共存」:
//   1. 跟跳板路由重疊的網段不加。WARP 的排除是用路由切割實作的,
//      會把 sshuttle 的 pf 重導蓋掉 —— IPv4 控制平面就是這樣壞過。
//   2. WARP 自己的解析器不加。導走它的 DNS,WARP 會永遠卡在 Connectivity check failed。

import Foundation

struct WARPSet: Equatable {
    var ranges: Set<String> = []
    var hosts: Set<String> = []
    var fallbacks: Set<String> = []

    var isEmpty: Bool { ranges.isEmpty && hosts.isEmpty && fallbacks.isEmpty }
}

enum WARP {
    static let cli = "/usr/local/bin/warp-cli"
    static let ledgerPath = "\(Relay.stateDir)/warp-excludes.txt"

    /// Tailscale 的 IPv6:sshuttle 只送 IPv4 路由,這幾段沒人跟它搶,排除是安全的。
    static let tailscaleRanges = ["fd7a:115c:a1e0::/48", "2606:b740:49::/48", "2606:b740:1::/48"]
    static let tailscaleHosts = ["controlplane.tailscale.com", "login.tailscale.com",
                                 "log.tailscale.com", "api.tailscale.com"]
    /// 消費者版的 fallback 只收網域,沒有「指到哪台」—— 落到系統解析器,
    /// 而 Tailscale 起來時系統本來就有 ts.net → 100.100.100.100 的 scoped resolver。
    static let fallbackDomains = ["ts.net"]
    /// WARP 的 DoH 解析器。見檔頭第 2 條。
    static let resolverGuard = ["162.159.36.1/32", "162.159.46.1/32",
                                "2606:4700:4700::1111/128", "2606:4700:4700::1001/128"]

    // MARK: - 解析 warp-cli 的輸出

    static func parseAccountType(_ registrationShow: String) -> String? {
        value(after: "Account type:", in: registrationShow)
    }

    /// `warp-cli settings` 有一行 `Exclude mode, with hosts/ips:` 或 `Include mode, ...`。
    /// Include 模式下 add-range 的語意整個相反(變成「只走 WARP 的清單」),所以必須分辨。
    static func parseIsExcludeMode(_ settings: String) -> Bool? {
        if settings.contains("Exclude mode") { return true }
        if settings.contains("Include mode") { return false }
        return nil
    }

    static func parseConnected(_ status: String) -> Bool? {
        guard let s = value(after: "Status update:", in: status) else { return nil }
        return s.hasPrefix("Connected")
    }

    /// `tunnel ip list` / `tunnel host list` / `dns fallback list` 都是「一行標題、之後每行縮排一項」,
    /// CLI 加的會帶 ` (CLI exclude)`。
    static func parseListSection(_ output: String) -> Set<String> {
        var out: Set<String> = []
        for line in output.split(separator: "\n") {
            guard line.hasPrefix(" ") || line.hasPrefix("\t") else { continue }
            var item = line.trimmingCharacters(in: .whitespaces)
            if let paren = item.range(of: " (") { item = String(item[..<paren.lowerBound]) }
            if !item.isEmpty { out.insert(item) }
        }
        return out
    }

    private static func value(after key: String, in text: String) -> String? {
        for line in text.split(separator: "\n") where line.contains(key) {
            let v = line.replacingOccurrences(of: key, with: "").trimmingCharacters(in: .whitespaces)
            if !v.isEmpty { return v }
        }
        return nil
    }

    // MARK: - 期望集合

    /// 回傳期望集合,以及因為兩條硬規則被丟掉的項目(呼叫端要 log)。
    static func desired(endpoints: [VPNEndpoint], relayHost: String,
                        relayRoutes: [String]) -> (set: WARPSet, dropped: [String]) {
        var set = WARPSet(ranges: Set(tailscaleRanges), hosts: Set(tailscaleHosts),
                          fallbacks: Set(fallbackDomains))
        var dropped: [String] = []
        let blocked = relayRoutes.compactMap(Prefix.init) + resolverGuard.compactMap(Prefix.init)

        var candidates = endpoints.flatMap(\.addresses)
        if !relayHost.isEmpty { candidates.append(relayHost) }
        for text in candidates {
            guard let p = Prefix(text) else { continue }
            if blocked.contains(where: { $0.overlaps(p) }) {
                dropped.append(p.normalized)
            } else {
                set.ranges.insert(p.normalized)
            }
        }
        return (set, dropped)
    }

    // MARK: - 差集

    /// add    = 期望有、現況沒有
    /// remove = 記帳上有、期望已經沒有、而且現況還在(別對不存在的東西下 remove)
    /// ledger = 執行完之後該記住的:就是期望集合本身(包含原本就在、這次「採用」的)
    static func plan(desired: WARPSet, current: WARPSet, ledger: WARPSet)
        -> (add: WARPSet, remove: WARPSet, ledger: WARPSet) {
        let add = WARPSet(ranges: desired.ranges.subtracting(current.ranges),
                          hosts: desired.hosts.subtracting(current.hosts),
                          fallbacks: desired.fallbacks.subtracting(current.fallbacks))
        let remove = WARPSet(
            ranges: ledger.ranges.subtracting(desired.ranges).intersection(current.ranges),
            hosts: ledger.hosts.subtracting(desired.hosts).intersection(current.hosts),
            fallbacks: ledger.fallbacks.subtracting(desired.fallbacks).intersection(current.fallbacks))
        return (add, remove, desired)
    }
}
```

- [ ] **Step 4: 跑測試**

Run: `./scripts/test-helper.sh`
Expected: WARP parsers / desired / plan 全 ✓。

- [ ] **Step 5: Commit**

```bash
git add Sources/Helper/WARP.swift Tests/Helper/main.swift
git commit -m "feat(helper): compute the WARP exclusion set and its diff as pure functions"
```

---

### Task 5: WARP 調和 —— 記帳與 `reconcile(reason:)`

**Files:**
- Modify: `Sources/Helper/WARP.swift`
- Test: `Tests/Helper/main.swift`

**Interfaces:**
- Consumes: `run`、`Log.write`、`Relay.relayHostIP`、`Relay.routes()`、`VPNEndpoints.discover()`。
- Produces: `WARP.encodeLedger(_:) -> String`、`WARP.decodeLedger(_:) -> WARPSet`、`WARP.reconcile(reason: String)`。

- [ ] **Step 1: 寫記帳格式的測試**

```swift
print("WARP ledger")
let l = WARPSet(ranges: ["203.0.113.10/32"], hosts: ["login.tailscale.com"], fallbacks: ["ts.net"])
let text = WARP.encodeLedger(l)
check("ledger roundtrip", WARP.decodeLedger(text) == l)
check("ledger ignores comments and blanks",
      WARP.decodeLedger("# 註解\n\nrange 203.0.113.10/32\n") == WARPSet(ranges: ["203.0.113.10/32"]))
check("ledger ignores unknown kinds", WARP.decodeLedger("bogus x\n") == WARPSet())
```

- [ ] **Step 2: 跑,確認編不過**

Run: `./scripts/test-helper.sh`
Expected: `type 'WARP' has no member 'encodeLedger'`。

- [ ] **Step 3: 實作記帳與調和**

在 `enum WARP` 內加:

```swift
    // MARK: - 記帳:只移除自己加過的

    /// 一行一項:`range <cidr>` / `host <name>` / `fallback <domain>`。
    static func encodeLedger(_ set: WARPSet) -> String {
        var lines = ["# helper 加進 WARP 排除清單的項目。只有這裡列的會被 helper 移除。"]
        lines += set.ranges.sorted().map { "range \($0)" }
        lines += set.hosts.sorted().map { "host \($0)" }
        lines += set.fallbacks.sorted().map { "fallback \($0)" }
        return lines.joined(separator: "\n") + "\n"
    }

    static func decodeLedger(_ text: String) -> WARPSet {
        var set = WARPSet()
        for raw in text.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            switch parts[0] {
            case "range": set.ranges.insert(parts[1])
            case "host": set.hosts.insert(parts[1])
            case "fallback": set.fallbacks.insert(parts[1])
            default: continue
            }
        }
        return set
    }

    private static func readLedger() -> WARPSet {
        decodeLedger((try? String(contentsOfFile: ledgerPath, encoding: .utf8)) ?? "")
    }

    private static func writeLedger(_ set: WARPSet) {
        try? FileManager.default.createDirectory(atPath: Relay.stateDir, withIntermediateDirectories: true)
        try? encodeLedger(set).write(toFile: ledgerPath, atomically: true, encoding: .utf8)
    }

    // MARK: - 調和

    /// 只 log 一次的事:Team 帳號、Include 模式。每分鐘重複同一句只會淹掉別的訊息。
    private nonisolated(unsafe) static var warnedOnce: Set<String> = []
    private static func warnOnce(_ key: String, _ message: String) {
        guard !warnedOnce.contains(key) else { return }
        warnedOnce.insert(key)
        Log.write(message)
    }

    static func reconcile(reason: String) {
        guard FileManager.default.isExecutableFile(atPath: cli) else { return }

        // 先決條件。任何一個讀不到就不動 —— 不是「不確定,先加加看」。
        let registration = run(cli, ["--accept-tos", "registration", "show"], timeout: 15)
        guard let account = parseAccountType(registration.out) else {
            Log.write("\(reason):讀不到 WARP 註冊狀態,排除清單不動")
            return
        }
        guard account == "Free" else {
            warnOnce("team", "WARP 帳號是 \(account),本機 warp-cli 改不動排除清單;請照 README 在 Zero Trust 後台設")
            return
        }
        let settings = run(cli, ["--accept-tos", "settings"], timeout: 15)
        guard let exclude = parseIsExcludeMode(settings.out) else {
            Log.write("\(reason):讀不到 WARP split tunnel 模式,排除清單不動")
            return
        }
        guard exclude else {
            warnOnce("include", "WARP 是 Include 模式,add-range 的語意相反,helper 不碰它")
            return
        }

        // 現況。三個清單任何一個讀失敗就整輪放棄,免得對一半的資料算差集。
        let ipList = run(cli, ["--accept-tos", "tunnel", "ip", "list"], timeout: 15)
        let hostList = run(cli, ["--accept-tos", "tunnel", "host", "list"], timeout: 15)
        let fbList = run(cli, ["--accept-tos", "dns", "fallback", "list"], timeout: 15)
        guard ipList.status == 0, hostList.status == 0, fbList.status == 0 else {
            Log.write("\(reason):warp-cli 清單讀取失敗,排除清單不動")
            return
        }
        // warp-cli 印的網段可能沒帶前綴長度或用不同寫法;統一成 normalized 再比。
        let current = WARPSet(
            ranges: Set(parseListSection(ipList.out).map { Prefix($0)?.normalized ?? $0 }),
            hosts: parseListSection(hostList.out),
            fallbacks: parseListSection(fbList.out))

        let (want, dropped) = desired(endpoints: VPNEndpoints.discover(),
                                      relayHost: Relay.relayHostIP,
                                      relayRoutes: Relay.routes())
        for d in dropped { warnOnce("drop:\(d)", "\(d) 跟跳板路由或 WARP 解析器重疊,不加進 WARP 排除") }

        let step = plan(desired: want, current: current, ledger: readLedger())
        if step.add.isEmpty && step.remove.isEmpty {
            // 沒變更也要把「採用」寫進帳,否則原本就存在的項目永遠管不到。
            writeLedger(step.ledger)
            return
        }

        // 改設定前記下連線狀態。改完 WARP 有時斷、有時不斷(同一天兩種都遇過),
        // 所以原本連著的一律 connect —— 對已連線的 WARP 它是無害的。
        let wasConnected = parseConnected(run(cli, ["--accept-tos", "status"], timeout: 15).out) ?? false

        var failed = false
        func apply(_ args: [String], _ label: String) {
            let r = run(cli, ["--accept-tos"] + args, timeout: 20)
            if r.status == 0 { Log.write("WARP 排除清單:\(label)") }
            else { failed = true; Log.write("WARP 排除清單:\(label) 失敗 — \(r.out.prefix(120))") }
        }
        for r in step.add.ranges.sorted() { apply(["tunnel", "ip", "add-range", r], "加 \(r)") }
        for h in step.add.hosts.sorted() { apply(["tunnel", "host", "add", h], "加主機 \(h)") }
        for f in step.add.fallbacks.sorted() { apply(["dns", "fallback", "add", f], "加 fallback \(f)") }
        for r in step.remove.ranges.sorted() { apply(["tunnel", "ip", "remove-range", r], "移除 \(r)") }
        for h in step.remove.hosts.sorted() { apply(["tunnel", "host", "remove", h], "移除主機 \(h)") }
        for f in step.remove.fallbacks.sorted() { apply(["dns", "fallback", "remove", f], "移除 fallback \(f)") }

        // 有任何一條失敗就不更新帳:下一輪會再試,而且不會把「以為加了」記成「加了」。
        if !failed { writeLedger(step.ledger) }

        if wasConnected {
            let r = run(cli, ["--accept-tos", "connect"], timeout: 20)
            Log.write(r.status == 0 ? "WARP 設定改過,已重新連線" : "WARP 重新連線失敗 — \(r.out.prefix(120))")
        }
    }
```

- [ ] **Step 4: 跑測試與完整編譯**

Run: `./scripts/test-helper.sh && ./build.sh`
Expected: 測試全 ✓;`build.sh` 三個目標都編過(SourceKit 紅字不算)。

- [ ] **Step 5: Commit**

```bash
git add Sources/Helper/WARP.swift Tests/Helper/main.swift
git commit -m "feat(helper): reconcile the WARP exclusion list with a ledger of owned entries"
```

---

### Task 6: 接進 helper 的自檢與網路變更

**Files:**
- Modify: `Sources/Helper/main.swift:289-300`(網路變更)與 `:308-325`(自檢迴圈)

**Interfaces:**
- Consumes: `WARP.reconcile(reason:)`。

- [ ] **Step 1: 網路變更時呼叫**

把 `DNSMode.startWatching { ... }` 的閉包改成:

```swift
DNSMode.startWatching {
    DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
        reapplySavedMode(reason: "網路變更")
        // 換網路是最需要重新判斷的時刻。不強制重測 —— 清單上已知的網路
        // 直接套用,才不會每次插拔網路線都先卡好幾秒的偵測。
        RelayAuto.evaluate(reason: "網路變更")
        // VPN 上下線也會走到這裡 —— 新建的 WireGuard 設定第一次連線前就該被排除,
        // 不然它的第一次握手會被包進 WARP。
        WARP.reconcile(reason: "網路變更")
    }
}
```

- [ ] **Step 2: 自檢迴圈呼叫**

在 `RelayAuto.repairRedirectIfBroken()` 之後加:

```swift
        // WARP 排除清單每分鐘對一次。沒有差異時只讀不寫,不會打擾 WARP。
        WARP.reconcile(reason: "定期自檢")
```

- [ ] **Step 3: 編譯**

Run: `./build.sh`
Expected: 通過。

- [ ] **Step 4: Commit**

```bash
git add Sources/Helper/main.swift
git commit -m "feat(helper): reconcile WARP exclusions on self-check and network change"
```

---

### Task 7: 只剩 VPN 介面時不算「有網路」

**Files:**
- Modify: `Sources/Helper/NetworkService.swift:171-200`
- Test: `Tests/Helper/main.swift`

**Interfaces:**
- Produces: `NetworkService.countsAsLive(flags: Int32) -> Bool`。

- [ ] **Step 1: 寫測試**

```swift
print("NetworkService.countsAsLive")
check("up ethernet counts", NetworkService.countsAsLive(flags: IFF_UP | IFF_RUNNING | IFF_BROADCAST))
check("loopback never counts", !NetworkService.countsAsLive(flags: IFF_UP | IFF_LOOPBACK))
check("down does not count", !NetworkService.countsAsLive(flags: IFF_BROADCAST))
check("point-to-point (utun/ppp) does not count", !NetworkService.countsAsLive(flags: IFF_UP | IFF_RUNNING | IFF_POINTOPOINT))
```

- [ ] **Step 2: 跑,確認編不過**

Run: `./scripts/test-helper.sh`
Expected: `type 'NetworkService' has no member 'countsAsLive'`。

- [ ] **Step 3: 實作**

把 `liveInterfaces()` 裡的

```swift
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0,
                  let sa = entry.pointee.ifa_addr
            else { continue }
```

改成

```swift
            guard countsAsLive(flags: flags), let sa = entry.pointee.ifa_addr else { continue }
```

並在同一個 enum 裡加:

```swift
    /// 介面旗標決定它算不算「這台真的有網路」的證據。
    ///
    /// point-to-point(utun、ppp)不算。2026-09-01 15:49 到 19:32 的 log:
    ///
    ///     !! 三條路徑都解不出網路服務(預設路由=無 介面=utun4,utun9)
    ///     有預設路由卻解不出網路服務(第 4/5 次)
    ///     ──── helper 啟動 ────
    ///
    /// 當時 Wi-Fi 沒有位址,只有 WireGuard 的 utun 還持有 10.9.0.8。它被算成「有網路」,
    /// 於是「根本沒網路」被判成「helper 壞了」,五次之後自我退出,四小時內重複三次。
    /// 沒壞任何東西,但把一段安靜的離線期變成一連串假警報。
    ///
    /// PPPoE 的 ppp0 也是 point-to-point,但它有預設路由,`route != nil` 那一半照樣算數,
    /// 自癒不受影響。
    static func countsAsLive(flags: Int32) -> Bool {
        flags & IFF_UP != 0 && flags & IFF_LOOPBACK == 0 && flags & IFF_POINTOPOINT == 0
    }
```

- [ ] **Step 4: 跑測試與編譯**

Run: `./scripts/test-helper.sh && ./build.sh`
Expected: 全 ✓、編譯通過。

- [ ] **Step 5: Commit**

```bash
git add Sources/Helper/NetworkService.swift Tests/Helper/main.swift
git commit -m "fix(helper): do not treat point-to-point interfaces as proof of connectivity"
```

---

### Task 8: `verify-split.sh` 加「WireGuard」一節

**Files:**
- Modify: `scripts/verify-split.sh`(在「Tailscale」那節之前插入)

- [ ] **Step 1: 加入區段**

在 `# ── Tailscale ─` 之前插入:

```bash
# ── WireGuard ───────────────────────────────────────────────────────────
category "WireGuard"

# 端點從 scutil 拿,跟 helper 同一個來源(VPNEndpoints.swift)。這裡驗的是
# 「helper 把它們排除了沒」與「隧道在 WARP 下還活著」,不是另一份手工清單。
WG_NAMES="$(scutil --nc list 2>/dev/null | grep ' VPN (' | grep -v 'io.tailscale' | sed -n 's/.*"\(.*\)".*/\1/p')"
if [[ -z "$WG_NAMES" ]]; then
	item; log_info "沒有 VPN 設定,跳過"
elif ! command -v warp-cli >/dev/null 2>&1; then
	item; log_warn "沒有 warp-cli,跳過 WireGuard 排除檢查"
else
	IP_LIST="$(warp-cli tunnel ip list 2>/dev/null | tr '[:upper:]' '[:lower:]')"
	while IFS= read -r name; do
		[[ -z "$name" ]] && continue
		REMOTE="$(scutil --nc show "$name" 2>/dev/null | sed -n 's/^ *RemoteAddress : //p')"
		if [[ -z "$REMOTE" || "$REMOTE" == "Multiple endpoints" ]]; then
			item; log_info "${name}:端點 ${REMOTE:-讀不到},略過"
			continue
		fi
		HOST="${REMOTE%:*}"; HOST="${HOST#[}"; HOST="${HOST%]}"
		# 主機名就解析;解不到的話 helper 那邊也會跳過,這裡同樣不判錯。
		if [[ "$HOST" =~ ^[0-9.]+$ || "$HOST" == *:* ]]; then IPS="$HOST"
		else IPS="$(dscacheutil -q host -a name "$HOST" 2>/dev/null | sed -n 's/^ip_address: //p')"; fi
		for ip in $IPS; do
			if [[ "$IP_LIST" == *"${ip}/32"* || "$IP_LIST" == *"${ip}/128"* ]]; then
				item; log_success "${name}:端點 ${_CLI_BLUE}${ip}${_CLI_NC} 已排除"
			else
				item; log_error "${name}:端點 ${_CLI_BLUE}${ip}${_CLI_NC} 不在 WARP 排除清單"
			fi
		done
		# 連著的隧道:拿指向它 utun 的 /32 路由當目標 ping 一次。AllowedIPs 在鑰匙圈裡讀不到,
		# 但路由表上指向該 utun 的 host route 就是它們。
		STATE="$(scutil --nc status "$name" 2>/dev/null | head -1)"
		[[ "$STATE" == "Connected" ]] || continue
		UTUN="$(scutil --nc show "$name" 2>/dev/null | sed -n 's/.*InterfaceName : //p' | head -1)"
		[[ -z "$UTUN" ]] && UTUN="$(ifconfig -l | tr ' ' '\n' | grep utun | tail -1)"
		TARGET="$(netstat -rn -f inet | awk -v u="$UTUN" '$NF==u && $1 ~ /\/32$/ {sub(/\/32$/,"",$1); print $1; exit}')"
		if [[ -z "$TARGET" ]]; then
			item; log_info "${name}:已連線,但路由表上沒有 /32 目標可測"
		elif ping -c 2 -W 2000 "$TARGET" >/dev/null 2>&1; then
			item; log_success "${name}:經 ${UTUN} 到 ${_CLI_BLUE}${TARGET}${_CLI_NC} 通"
		else
			item; log_error "${name}:經 ${UTUN} 到 ${_CLI_BLUE}${TARGET}${_CLI_NC} 不通(WARP 開著時通常是端點沒排除)"
		fi
	done <<<"$WG_NAMES"
fi

echo ""
```

- [ ] **Step 2: 跑腳本**

Run: `bash -n scripts/verify-split.sh && ./scripts/verify-split.sh; echo "exit=$?"`
Expected: 語法通過;WireGuard 一節列出每條設定,OFFICE 2 的端點顯示「已排除」(2026-09-02 已手動加過),已連線的隧道 ping 通。其他節的紅字與本任務無關(Tailscale 卡住那一項會紅,見規格)。

- [ ] **Step 3: Commit**

```bash
git add scripts/verify-split.sh
git commit -m "feat(verify): check WireGuard endpoints are excluded from WARP and tunnels answer"
```

---

### Task 9: README 改寫「跟 Cloudflare WARP 共存」

**Files:**
- Modify: `README.md`(「### 跟 Cloudflare WARP 共存」一節,以及表格「跟 WARP 共存」那一列)

- [ ] **Step 1: 改寫**

把該節開頭三段(從「WARP 當預設出口」到「**改哪裡取決於帳號型態**」表格結束、含 Team 版那段)換成:

```markdown
### 跟 Cloudflare WARP 共存

WARP 當預設出口、Tailscale 控制平面與指定目的地走自家跳板、每一條 WireGuard 隧道直連自己的端點。
三件事要對齊才成立,而要動的都在 WARP 那邊的排除清單。

**消費者版(`warp-cli registration show` → `Account type: Free`)由 helper 自動維護**,不必手動設:

| helper 會加的 | 從哪來 |
|---|---|
| 每一條 VPN 設定的端點 `/32` | `scutil --nc show <名稱>` 的 `RemoteAddress`。新增一條 WireGuard 設定,一分鐘內就被排除 |
| 跳板主機 `/32` | `config.sh` |
| `fd7a:115c:a1e0::/48`、`2606:B740:49::/48`、`2606:B740:1::/48` | Tailscale 的 IPv6 段 |
| `controlplane` · `login` · `log` · `api` `.tailscale.com` | 網域排除 |
| `ts.net` | Local Domain Fallback(消費者版只收網域,落到系統解析器,Tailscale 自己有 ts.net 的 scoped resolver) |

只動自己加的:helper 加過的項目記在 `/Library/Application Support/Network Switcher/warp-excludes.txt`,
移除時只移除記過、而且已經不需要的。WARP 預設的 RFC1918、`100.64.0.0/10` 與你自己加的東西一律不碰。
改完設定 WARP 有時會斷線(`Reason: Settings Changed`),有時不會 —— helper 記下改前的狀態,原本連著就重連。

**為什麼端點非排除不可:** WARP 一連上,`route -n get <WireGuard 端點>` 就回 WARP 的 utun,
隧道被包在 WARP 裡,實測 100% 掉包;端點以 `/32` 排除之後路由回到實體介面,隧道立刻恢復,一般流量仍走 WARP。
跟「跳板主機必須排除,否則 SSH 被包進 WARP」是同一件事。Surfshark 的端點是 `Multiple endpoints`,拿不到,不處理。

**Team 版(Zero Trust)** 本機一律回 `Invalid account type`,helper 會在 log 提示一次然後跳過;
下面那張表得在後台的 Device settings 手動設。
```

其餘(Split Tunnels 表、IPv4 兩段不要排除的原理、三個容易踩的地方)保留原文,只把「**Exclude(網域)**」與「**Local Domain Fallback**」兩行前面補一句「(消費者版由 helper 加)」。

- [ ] **Step 2: 更新頂部表格**

把 `| **跟 WARP 共存** | 一般流量走 WARP,指定流量走自己的跳板 |` 改成
`| **跟 WARP 共存** | 一般流量走 WARP,跳板與每一條 WireGuard 隧道直連。排除清單由 helper 自動維護 |`

- [ ] **Step 3: Commit**

```bash
git add README.md
git commit -m "docs: helper now maintains the WARP exclusion list, including WireGuard endpoints"
```

---

### Task 10: 安裝與實機驗證(需要使用者)

**Files:** 無新檔;結果記進 `memory/`(gitignore)與必要時的規格修訂。

- [ ] **Step 1: 使用者安裝**

請使用者執行(agent 跑不了):

```
! sudo ./install.sh
```

- [ ] **Step 2: 看第一輪自檢**

Run: `sleep 70; tail -20 /var/log/networkswitcher-helper.log`
Expected: 出現 `WARP 排除清單:加 ...` 若干行(至少 `198.51.100.10/32`、`198.51.100.24/32` 與 SITE1 解析出的位址;`198.51.100.20/32` 與跳板主機已存在會被「採用」而不印)、`WARP 設定改過,已重新連線`。**不該**出現 `192.200.0.0/24` 或 `199.165.136.0/24`。
若出現 `scutil --nc list 失敗` 或清單為空 → root 看不到使用者的 VPN 設定(規格列的未驗證風險):改 `VPNEndpoints.discover()` 用 `networksetup -listallnetworkservices` 取名稱、逐一 `scutil --nc show`,並在檔頭註解記下原因。

- [ ] **Step 3: 記帳檔**

Run: `cat "/Library/Application Support/Network Switcher/warp-excludes.txt"; warp-cli tunnel ip list`
Expected: 記帳檔列出所有端點、跳板主機、三段 v6、四個主機、`ts.net`;`tunnel ip list` 含它們,且**不含**兩段 IPv4 控制平面。

- [ ] **Step 4: 分流矩陣**

Run: `./scripts/verify-split.sh`
Expected(WARP 連線、OFFICE 2 連線):WireGuard 一節全綠;WARP 一節全綠;`warp=on`。
再跑一次 WARP 關閉(`warp-cli disconnect`)→ WireGuard 一節仍綠 → `warp-cli connect`。

- [ ] **Step 5: 規格第 4 節 —— 全隧道 VPN 成為主要服務(測了才決定)**

先把 DNS 模式切到「牆外的世界」,再:

```sh
scutil --nc start "Full Tunnel"; sleep 8
scutil --dns | sed -n '/resolver #1$/,/resolver #2/p'
networksetup -getdnsservers Wi-Fi; networksetup -getdnsservers "Full Tunnel"
sleep 65; tail -5 /var/log/networkswitcher-helper.log
scutil --nc stop "Full Tunnel"
```

- 若 log 出現 `已把「牆外的世界」套到 "Full Tunnel"` 或 `清掉 Wi-Fi 上的舊設定` → 重現了。修法:`NetworkService.viaDynamicStore()` 在 `PrimaryInterface` 以 `utun` 開頭時,改列舉 `SCNetworkSetCopyServices`,取第一個 BSD 名不以 `utun` 開頭、且 `State:/Network/Interface/<bsd>/IPv4` 有 `Addresses` 的服務名;找不到就回 nil(讀不到就不動)。寫成新 task 加進本計畫,含測試。
- 若什麼都沒發生(Wi-Fi 仍是 127.0.0.2、"Full Tunnel" 沒被寫)→ 在規格第 4 節補一句「2026-09-xx 測過,沒事」,commit。

- [ ] **Step 6: 離線不重啟**

關 Wi-Fi、保持 OFFICE 2 連線,等三分鐘:

Run: `tail -5 /var/log/networkswitcher-helper.log`
Expected: 沒有 `第 N/5 次`、沒有 `helper 啟動`。開回 Wi-Fi。

- [ ] **Step 7: Tailscale**

前提:使用者已重開機或 `sudo launchctl kickstart -k system/com.apple.nesessionmanager`。

Run: `tailscale status | head -3; ./scripts/verify-split.sh`
Expected: `Running`;整份腳本 exit 0。

- [ ] **Step 8: 把實測結果寫進 memory**

更新 `memory/wireguard-configs-and-endpoints.md`:helper 自動排除已上線、root 看不看得到 VPN 設定的答案、第 4 節的結論。

---

## 自我檢查

**規格對照:** 第 1 節 → Task 3;第 2 節 → Task 4、5、6;第 3 節 → Task 7;第 4 節 → Task 10 Step 5;第 5 節 → Task 8、Task 10;「明確不做」沒有對應 task(正確);「驗收」六條 → Task 10 Step 2–7。

**型別一致:** `WARPSet`、`VPNEndpoint`、`Prefix.normalized`、`WARP.plan` 的三元組欄位名在 Task 4/5 與測試一致;`countsAsLive(flags:)` 在 Task 7 的測試與實作一致。

**空白:** 無 TBD;Task 10 Step 2 與 Step 5 的兩個分支都給了具體修法。
