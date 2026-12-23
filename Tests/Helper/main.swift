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
check("v4 overlap on non-aligned /26", Prefix("192.0.2.64/26")!.overlaps(Prefix("192.0.2.100/32")!))
check("v4 no overlap just outside /26", !Prefix("192.0.2.64/26")!.overlaps(Prefix("192.0.2.128/32")!))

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
check("dscacheutil parse v4", VPNEndpoints.parseDscacheutil("name: vpn.example.com\nip_address: 198.51.100.7\n") == ["198.51.100.7"])
check("dscacheutil parse v6 + dedupe", VPNEndpoints.parseDscacheutil("name: x\nip_address: 198.51.100.7\nipv6_address: 2001:db8::7\nip_address: 198.51.100.7\n") == ["198.51.100.7", "2001:db8::7"])
check("dscacheutil empty means unresolved", VPNEndpoints.parseDscacheutil("") == [])
check("resolve passes IP literal through", VPNEndpoints.resolve("198.51.100.7") == ["198.51.100.7"])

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
let d = WARP.desired(endpoints: eps, relayAddresses: ["203.0.113.10"],
                     relayRoutes: ["192.200.0.0/24", "199.165.136.0/24"])
check("endpoint /32 present once", d.set.ranges.contains("198.51.100.20/32"))
check("relay host /32 present", d.set.ranges.contains("203.0.113.10/32"))
check("tailscale v6 ranges present", d.set.ranges.isSuperset(of: WARP.tailscaleRanges))
check("tailscale hosts present", d.set.hosts == Set(WARP.tailscaleHosts))
check("fallback ts.net present", d.set.fallbacks == ["ts.net"])
check("overlapping relay route dropped", !d.set.ranges.contains("192.200.0.5/32"))
check("dropped is reported", d.dropped == ["192.200.0.5/32"])
check("unresolved host contributes nothing", d.set.ranges.count == WARP.tailscaleRanges.count + 2)
check("empty relay host adds nothing", WARP.desired(endpoints: [], relayAddresses: [], relayRoutes: []).set.ranges
        == Set(WARP.tailscaleRanges))
check("resolver guard blocks cloudflare-dns",
      WARP.desired(endpoints: [VPNEndpoint(service: "x", host: "162.159.36.1", addresses: ["162.159.36.1"])],
                   relayAddresses: [], relayRoutes: []).dropped == ["162.159.36.1/32"])
// 跳板寫成主機名時,呼叫端先解析,可能是好幾個 IP —— 每一個都要排除,
// 漏掉的那個就是 SSH 被包進 WARP 的那個。
check("resolved relay hostname contributes every address",
      WARP.desired(endpoints: [], relayAddresses: ["203.0.113.10", "203.0.113.11"], relayRoutes: []).set.ranges
        == Set(WARP.tailscaleRanges).union(["203.0.113.10/32", "203.0.113.11/32"]))
do {
    // DERP 節點就在跳板路由上(補 DERP 的那 88 條),但仍然要排除 ——
    // WARP 開著時跳板接不到綁實體介面的 DERP 連線,排除是唯一的路。
    let derp = WARP.desired(endpoints: [], relayAddresses: [],
                            relayRoutes: ["198.51.100.30/32"],
                            derpAddresses: ["198.51.100.30/32", "2001:db8::30/128", "162.159.46.1/32"])
    check("DERP passes the relay-route guard", derp.set.ranges.contains("198.51.100.30/32"))
    check("DERP IPv6 included", derp.set.ranges.contains("2001:db8::30/128"))
    check("DERP still blocked by WARP resolver guard", !derp.set.ranges.contains("162.159.46.1/32")
          && derp.dropped == ["162.159.46.1/32"])
}

check("extra hosts excluded by name",
      WARP.desired(endpoints: [], relayAddresses: [], relayRoutes: [], extraHosts: ["mx.example"]).set.hosts
        == Set(WARP.tailscaleHosts).union(["mx.example"]))

print("Relay.parseDERPAddresses")
do {
    let map = #"{"Regions":{"20":{"RegionCode":"hkg","Nodes":[{"Name":"20c","IPv4":"198.51.100.30","IPv6":"2001:db8::30"},{"Name":"20d","IPv4":"198.51.100.31"}]},"2":{"Nodes":[{"IPv4":"198.51.100.40","IPv6":"none"}]}}}"#
    check("collects v4 and v6, skips junk",
          Relay.parseDERPAddresses(map) == ["198.51.100.30/32", "198.51.100.31/32", "198.51.100.40/32", "2001:db8::30/128"])
    check("not json is nil", Relay.parseDERPAddresses("Tailscale is stopped.") == nil)
}

print("WARP isIncomplete")
let okEndpoint = [VPNEndpoint(service: "OFFICE 2", host: "198.51.100.20", addresses: ["198.51.100.20"])]
check("nil discovery is incomplete",
      WARP.isIncomplete(discovered: nil, relayHost: "203.0.113.10", relayAddresses: ["203.0.113.10"]))
check("endpoint with no addresses is incomplete",
      WARP.isIncomplete(discovered: [VPNEndpoint(service: "SITE1", host: "vpn.example.com", addresses: [])],
                        relayHost: "203.0.113.10", relayAddresses: ["203.0.113.10"]))
check("relay host set but unresolved is incomplete",
      WARP.isIncomplete(discovered: okEndpoint, relayHost: "relay.example.com", relayAddresses: []))
check("empty relay host is incomplete",
      WARP.isIncomplete(discovered: okEndpoint, relayHost: "", relayAddresses: []))
check("all good is complete",
      !WARP.isIncomplete(discovered: okEndpoint, relayHost: "203.0.113.10", relayAddresses: ["203.0.113.10"]))
// 「一條 VPN 設定都沒有」是完整的一輪,不是讀失敗 —— 分不開的話,
// 使用者刪掉最後一條 VPN 設定之後,它的排除就永遠留在 WARP 裡沒人清。
check("zero VPN configs with a resolved relay is complete",
      !WARP.isIncomplete(discovered: [], relayHost: "203.0.113.10", relayAddresses: ["203.0.113.10"]))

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

print("WARP ledger")
let l = WARPSet(ranges: ["203.0.113.10/32"], hosts: ["login.tailscale.com"], fallbacks: ["ts.net"])
let text = WARP.encodeLedger(l)
check("ledger roundtrip", WARP.decodeLedger(text) == l)
check("ledger ignores comments and blanks",
      WARP.decodeLedger("# 註解\n\nrange 203.0.113.10/32\n") == WARPSet(ranges: ["203.0.113.10/32"]))
check("ledger ignores unknown kinds", WARP.decodeLedger("bogus x\n") == WARPSet())

print("WARP incomplete")
let stepFull = (add: WARPSet(ranges: ["1.1.1.1/32"]), remove: WARPSet(ranges: ["2.2.2.2/32"]),
                 ledger: WARPSet(ranges: ["1.1.1.1/32", "2.2.2.2/32"]))
let completeStep = WARP.applyIncomplete(stepFull, incomplete: false, ledger: WARPSet(), current: WARPSet())
check("complete round leaves step unchanged",
      completeStep.add == stepFull.add && completeStep.remove == stepFull.remove && completeStep.ledger == stepFull.ledger)

let ledgerHas = WARPSet(ranges: ["3.3.3.3/32", "4.4.4.4/32"])
let currentHas = WARPSet(ranges: ["3.3.3.3/32"])  // 4.4.4.4 已經不在現況,不該被復活
let incompleteStep = WARP.applyIncomplete(stepFull, incomplete: true, ledger: ledgerHas, current: currentHas)
check("incomplete round empties remove", incompleteStep.remove.isEmpty)
check("incomplete round keeps add", incompleteStep.add == stepFull.add)
check("incomplete round keeps ledger entry still present in current", incompleteStep.ledger.ranges.contains("3.3.3.3/32"))
check("incomplete round does not resurrect entry gone from current", !incompleteStep.ledger.ranges.contains("4.4.4.4/32"))

print("WARP ledgerAfterApply")
let ideal = WARPSet(ranges: ["1.1.1.1/32", "5.5.5.5/32"], hosts: ["login.tailscale.com"], fallbacks: ["ts.net"])
let readBefore = WARPSet(ranges: ["2.2.2.2/32", "5.5.5.5/32"])
check("all succeeded writes the ideal ledger",
      WARP.ledgerAfterApply(ideal: ideal, failedAdds: WARPSet(), failedRemoves: WARPSet(),
                            ledgerRead: readBefore) == ideal)
// 加失敗的不能記帳,否則下一輪 desired 還在、現況還是沒有,plan 照樣會再加一次,
// 但萬一它從 desired 消失,帳上那條就會變成一次「移除一個從來沒加成功的東西」。
let afterFailedAdd = WARP.ledgerAfterApply(ideal: ideal, failedAdds: WARPSet(ranges: ["1.1.1.1/32"]),
                                           failedRemoves: WARPSet(), ledgerRead: readBefore)
check("failed add stays out of the ledger", !afterFailedAdd.ranges.contains("1.1.1.1/32"))
check("failed add does not disturb the rest", afterFailedAdd.ranges.contains("5.5.5.5/32")
        && afterFailedAdd.hosts == ideal.hosts && afterFailedAdd.fallbacks == ideal.fallbacks)
// 刪失敗的要留在帳上:東西還在 WARP 那邊,帳上不留就再也認不出它是自己加的,永遠清不掉。
let afterFailedRemove = WARP.ledgerAfterApply(ideal: ideal, failedAdds: WARPSet(),
                                              failedRemoves: WARPSet(ranges: ["2.2.2.2/32"]),
                                              ledgerRead: readBefore)
check("failed remove stays in the ledger", afterFailedRemove.ranges.contains("2.2.2.2/32"))
// 只留原本就在帳上的。沒記過的東西不管刪成功沒有都不該被寫進帳 —— 那是別人的東西。
check("failed remove of a never-owned entry is not adopted",
      !WARP.ledgerAfterApply(ideal: ideal, failedAdds: WARPSet(),
                             failedRemoves: WARPSet(ranges: ["9.9.9.9/32"]),
                             ledgerRead: readBefore).ranges.contains("9.9.9.9/32"))
// 「本來就在、這次採用」的項目要留住:ideal 裡有它、又沒加失敗,所以它必須被寫進帳。
// 少了這條,原本就存在的排除永遠管不到 —— 那正是 ledger 存在的理由。
check("adopted entry survives a failing round",
      WARP.ledgerAfterApply(ideal: ideal, failedAdds: WARPSet(ranges: ["1.1.1.1/32"]),
                            failedRemoves: WARPSet(), ledgerRead: WARPSet()).ranges.contains("5.5.5.5/32"))

print("WarnOnce")
check("first fire writes", WarnOnce.fire("t:once", "x"))
check("second fire is suppressed", !WarnOnce.fire("t:once", "x"))
check("cleared key fires again", { WarnOnce.clear("t:once"); return WarnOnce.fire("t:once", "x") }())
// every: N 是給「安靜的長期停擺」用的 —— 只講一次的話,幾小時後 log 輪替掉就沒有證據了。
check("every: replays on the N-th suppressed call", {
    WarnOnce.clear("t:every")
    guard WarnOnce.fire("t:every", "x", every: 3) else { return false }
    return !WarnOnce.fire("t:every", "x", every: 3)   // 壓 1
        && !WarnOnce.fire("t:every", "x", every: 3)   // 壓 2
        && WarnOnce.fire("t:every", "x", every: 3)    // 第 3 次再響
        && !WarnOnce.fire("t:every", "x", every: 3)   // 響完重新計數
}())
check("retain drops keys outside the kept set", {
    WarnOnce.clear("t:a"); WarnOnce.clear("t:b")
    _ = WarnOnce.fire("t:a", "x"); _ = WarnOnce.fire("t:b", "x")
    WarnOnce.retain(prefix: "t:", keys: ["t:a"])
    return !WarnOnce.fire("t:a", "x") && WarnOnce.fire("t:b", "x")
}())
check("retain leaves other prefixes alone", {
    WarnOnce.clear("other:c")
    _ = WarnOnce.fire("other:c", "x")
    WarnOnce.retain(prefix: "t:", keys: [])
    return !WarnOnce.fire("other:c", "x")
}())

print("NetworkService.countsAsLive")
check("up ethernet counts", NetworkService.countsAsLive(flags: IFF_UP | IFF_RUNNING | IFF_BROADCAST))
check("loopback never counts", !NetworkService.countsAsLive(flags: IFF_UP | IFF_LOOPBACK))
check("down does not count", !NetworkService.countsAsLive(flags: IFF_BROADCAST))
check("point-to-point (utun/ppp) does not count", !NetworkService.countsAsLive(flags: IFF_UP | IFF_RUNNING | IFF_POINTOPOINT))

print("RelayAuto.verdict")
check("both reachable = open", !RelayAuto.verdict(controlplaneOK: true, derpOK: true))
check("controlplane reset = blocked", RelayAuto.verdict(controlplaneOK: false, derpOK: false))
check("controlplane ok but DERP dead (WARP leak protection) = blocked", RelayAuto.verdict(controlplaneOK: true, derpOK: false))
check("derp ok without controlplane still blocked", RelayAuto.verdict(controlplaneOK: false, derpOK: true))

print("RelayAuto.Identity")
do {
    let off = RelayAuto.Identity(gateway: "192.0.2.1", mac: "0:0:5e:0:53:1", interface: "en0", warp: false)
    let on = RelayAuto.Identity(gateway: "192.0.2.1", mac: "0:0:5e:0:53:1", interface: "en0", warp: true)
    check("WARP off keeps the legacy key (existing pins stay valid)", off.key == "192.0.2.1|0:0:5e:0:53:1")
    check("WARP on is a different network as far as the verdict goes", on.key != off.key)
    check("WARP on key has suffix", on.key == "192.0.2.1|0:0:5e:0:53:1|warp")
    check("physical key ignores WARP", on.physicalKey == off.physicalKey)
    let weak = RelayAuto.Identity(gateway: "192.0.2.1", mac: "", interface: "en0", warp: true)
    check("no MAC: gateway only, still split by WARP", weak.key == "192.0.2.1|warp")
}

print("Prefix helpers")
check("network clears host bits", Prefix("10.20.1.1/30")!.network.normalized == "10.20.1.0/30")
check("halves of /24", Prefix("10.20.0.0/24")!.halves.map { [$0.0.normalized, $0.1.normalized] }
      == ["10.20.0.0/25", "10.20.0.128/25"])
check("halves of /0", Prefix("0.0.0.0/0")!.halves.map { [$0.0.normalized, $0.1.normalized] }
      == ["0.0.0.0/1", "128.0.0.0/1"])
check("halves of /30 on odd byte", Prefix("10.20.1.0/30")!.halves.map { [$0.0.normalized, $0.1.normalized] }
      == ["10.20.1.0/31", "10.20.1.2/31"])
check("/32 cannot be halved", Prefix("192.0.2.7/32")!.halves == nil)
check("first host of /24", Prefix("10.20.0.0/24")!.firstHost == "10.20.0.1")
check("first host of /32 is itself", Prefix("192.0.2.7/32")!.firstHost == "192.0.2.7")
check("contains inside", Prefix("10.20.1.0/30")!.contains("10.20.1.1"))
check("contains outside", !Prefix("10.20.1.0/30")!.contains("10.20.1.5"))
check("address strips length", Prefix("10.9.0.8/32")!.address == "10.9.0.8")

print("WGConfig.parse")
do {
    let conf = """
    # Name = SITE1 MGMT
    # Domains = mgmt.example, corp.example
    [Interface]
    PrivateKey = aGVsbG8taS1hbS1hLXByaXZhdGUta2V5LWZvci10ZXN0cz0=
    Address = 10.20.10.4/32
    DNS = 10.20.1.1
    MTU = 1380
    PostUp = echo nope

    [Peer]
    PublicKey = cGVlci1wdWJsaWMta2V5LWZvci10ZXN0cy1vbmx5LXg9PT0=
    AllowedIPs = 10.20.0.0/24, 10.20.1.1/30
    Endpoint = vpn.example.net:51820
    PersistentKeepalive = 25
    """
    let parsed = WGConfig.parse(conf, fallbackName: "x")
    check("parses a WireGuard App export", (try? parsed.get()) != nil)
    let c = (try? parsed.get()) ?? WGConfig(name: "")
    check("name from comment", c.name == "SITE1 MGMT")
    check("domains from comment", c.domains == ["mgmt.example", "corp.example"])
    check("address", c.addresses == ["10.20.10.4/32"])
    check("dns", c.dns == ["10.20.1.1"])
    check("mtu", c.mtu == 1380)
    check("allowed IPs normalized to networks", c.allowedIPs == ["10.20.0.0/24", "10.20.1.0/30"])
    check("endpoint", c.endpoints == ["vpn.example.net:51820"])
    check("wg text drops wg-quick keys", !c.wgText.contains("Address") && !c.wgText.contains("DNS")
          && !c.wgText.contains("MTU") && !c.wgText.contains("PostUp"))
    check("wg text keeps wg keys", c.wgText.contains("PrivateKey") && c.wgText.contains("PublicKey")
          && c.wgText.contains("AllowedIPs") && c.wgText.contains("Endpoint")
          && c.wgText.contains("PersistentKeepalive"))
    check("probe target prefers DNS inside the prefix", c.probeTarget(for: Prefix("10.20.1.0/30")!) == "10.20.1.1")
    check("probe target falls back to first host", c.probeTarget(for: Prefix("10.20.0.0/24")!) == "10.20.0.1")
    check("split tunnel is not full", !c.isFullTunnel)
}
do {
    let noKey = "[Interface]\nAddress = 10.0.0.2/32\n[Peer]\nPublicKey = x\nAllowedIPs = 10.0.0.0/24\n"
    check("missing private key rejected", WGConfig.parse(noKey, fallbackName: "x") == .failure(.missing("PrivateKey")))
    let noPeer = "[Interface]\nPrivateKey = k\nAddress = 10.0.0.2/32\n"
    check("missing peer rejected", WGConfig.parse(noPeer, fallbackName: "x") == .failure(.missing("[Peer] 的 PublicKey")))
    let badAllowed = "[Interface]\nPrivateKey = k\nAddress = 10.0.0.2/32\n[Peer]\nPublicKey = p\nAllowedIPs = nope\n"
    check("bad AllowedIPs rejected", WGConfig.parse(badAllowed, fallbackName: "x") == .failure(.invalid("AllowedIPs 格式不對:nope")))
    let full = "[Interface]\nPrivateKey = k\nAddress = 10.0.0.2/32\n[Peer]\nPublicKey = p\nAllowedIPs = 0.0.0.0/0\n"
    if case .success(let f) = WGConfig.parse(full, fallbackName: "Full Tunnel") {
        check("full tunnel detected", f.isFullTunnel)
        check("fallback name used", f.name == "Full Tunnel")
    } else { check("full tunnel parses", false) }
}
check("slug from spaced name", WGConfig.slug("OFFICE 2") == "office-2")
check("slug strips odd chars", WGConfig.slug("  SITE1 / MGMT!! ") == "site1-mgmt")
check("slug never empty", WGConfig.slug("台中") == "tunnel")

print("RouteTable")
do {
    let netstat = """
    Routing tables

    Internet:
    Destination        Gateway            Flags               Netif Expire
    default            192.168.20.1       UGScg                 en7
    default            link#47            UCSIg              utun14
    10.20/24           link#47            UCS                utun14
    10.20/24           link#48            UCSI               utun11
    10.20.1/30         link#47            UCS                utun14
    10.9.0.8         10.9.0.8         UH                 utun11
    192.168.66         link#50            UCS                utun11
    127                127.0.0.1          UCS                   lo0
    """
    let t = RouteTable.parse(netstat)
    check("parses abbreviated /24", t.contains { $0.prefix == Prefix("10.20.0.0/24")! && $0.interface == "utun14" && !$0.scoped })
    check("scoped flag", t.contains { $0.prefix == Prefix("10.20.0.0/24")! && $0.interface == "utun11" && $0.scoped })
    check("classful without slash", t.contains { $0.prefix == Prefix("192.168.66.0/24")! })
    check("host flag means /32", t.contains { $0.prefix == Prefix("10.9.0.8/32")! })
    check("default is /0", t.contains { $0.prefix == Prefix("0.0.0.0/0")! && $0.interface == "en7" })
    let others = RouteTable.others(for: Prefix("10.20.0.0/24")!, in: t, excluding: "utun20")
    check("others lists both tunnels claiming the /24", others == ["utun14", "utun11"])
    check("others excludes our own", RouteTable.others(for: Prefix("10.20.1.0/30")!, in: t, excluding: "utun14").isEmpty)
    check("others ignores loopback", RouteTable.others(for: Prefix("127.0.0.0/8")!, in: t, excluding: "utun20").isEmpty)
}

print("OverlapPolicy")
check("ours alive wins", OverlapPolicy.choose(oursAlive: true, theirs: "utun14", theirsAlive: true) == .ours)
check("ours alive, theirs dead", OverlapPolicy.choose(oursAlive: true, theirs: "utun14", theirsAlive: false) == .ours)
check("ours dead, theirs alive", OverlapPolicy.choose(oursAlive: false, theirs: "utun14", theirsAlive: true) == .theirs("utun14"))
check("both dead keeps current (don't guess)", OverlapPolicy.choose(oursAlive: false, theirs: "utun14", theirsAlive: false) == .keep)

print("BypassTarget.parse")
check("bare domain defaults to 443", BypassTarget.parse("Example.COM") == BypassTarget(host: "example.com", port: 443))
check("bare domain key unchanged (existing watch list)", BypassTarget.parse("example.com")?.key == "example.com")
check("domain with port", BypassTarget.parse("example.com:8443")?.key == "example.com:8443")
check("ip with port", BypassTarget.parse("192.0.2.7:22") == BypassTarget(host: "192.0.2.7", port: 22))
check("ip is ip", BypassTarget.parse("192.0.2.7")?.isIP == true)
check("443 and 8443 use TLS", BypassTarget.parse("a.example")!.usesTLS && BypassTarget.parse("a.example:8443")!.usesTLS)
check("22 uses TCP", !BypassTarget.parse("192.0.2.7:22")!.usesTLS)
// 這個字串會進跳板主機的 shell —— 任何能逃逸的字元都要擋下。
check("rejects shell metacharacters", BypassTarget.parse("a.example;rm -rf /") == nil)
check("rejects command substitution", BypassTarget.parse("$(id).example") == nil)
check("rejects quotes", BypassTarget.parse("a'.example") == nil)
check("rejects spaces", BypassTarget.parse("a example") == nil)
check("rejects cidr", BypassTarget.parse("192.0.2.0/24") == nil)
check("rejects bad port", BypassTarget.parse("a.example:70000") == nil)
check("rejects bad ip", BypassTarget.parse("192.0.2.999") == nil)
check("rejects single label", BypassTarget.parse("localhost") == nil)

print("BypassPolicy")
check("WARP on: WARP works → WARP", BypassPolicy.choose(warpOn: true, direct: true, warp: true, relay: true) == .warp)
check("WARP on: WARP fails, direct known good → direct (becomes WARP exclusion)",
      BypassPolicy.choose(warpOn: true, direct: true, warp: false, relay: true) == .direct)
check("WARP on: WARP fails, direct unknown → try direct (exclude, measure next round)",
      BypassPolicy.choose(warpOn: true, direct: nil, warp: false, relay: true) == .direct)
check("WARP on: WARP and direct both fail → nothing (relay is useless under WARP)",
      BypassPolicy.choose(warpOn: true, direct: false, warp: false, relay: true) == nil)
check("WARP on: WARP unmeasured → keep", BypassPolicy.choose(warpOn: true, direct: true, warp: nil, relay: true) == nil)
check("WARP off: direct first", BypassPolicy.choose(warpOn: false, direct: true, warp: nil, relay: true) == .direct)
check("WARP off: blocked → relay", BypassPolicy.choose(warpOn: false, direct: false, warp: nil, relay: true) == .relay)
check("WARP off ignores stale WARP result", BypassPolicy.choose(warpOn: false, direct: false, warp: true, relay: nil) == nil)
check("nothing works → no decision (keep)", BypassPolicy.choose(warpOn: false, direct: false, warp: nil, relay: false) == nil)
check("relay unmeasured is not a no", BypassPolicy.choose(warpOn: false, direct: false, warp: nil, relay: nil) == nil)
check("private ignorable", BypassPolicy.ignorable("192.168.20.1") && BypassPolicy.ignorable("10.20.1.1"))
check("tailnet ignorable", BypassPolicy.ignorable("100.64.0.77"))
check("public not ignorable", !BypassPolicy.ignorable("192.0.2.7"))
check("v6 ignorable for now", BypassPolicy.ignorable("2001:db8::1"))

print("Bypass.sanitize")
do {
    typealias E = Bypass.Entry
    let state: Bypass.State = ["net": [
        "a.example": E(host: "a.example", port: 443, source: "watch", off: "direct", on: "relay"),
        "gone.example": E(host: "gone.example", port: 443, source: "watch", off: "relay"),
        "192.0.2.7": E(host: "192.0.2.7", port: 443, source: "passive", off: nil, on: "relay"),
        "192.0.2.8": E(host: "192.0.2.8", port: 443, source: "passive", off: "relay", on: "relay", checked: 1000, detector: 2),
        "192.0.2.9": E(host: "192.0.2.9", port: 443, source: "passive", off: "relay", checked: 1000),
        "192.0.2.10": E(host: "192.0.2.10", port: 443, source: "passive", off: "relay", checked: 1000 - 90000, detector: 2),
        "192.0.2.11": E(host: "192.0.2.11", port: 443, source: "passive", off: "relay", checked: 1000 - 90000, suppressedUntil: 5000, detector: 2),
    ]]
    let out = Bypass.sanitize(state, watchKeys: ["a.example"], now: 2000)["net"] ?? [:]
    check("passive learned by the old detector is dropped", out["192.0.2.9"] == nil)
    check("passive older than a day expires", out["192.0.2.10"] == nil)
    check("user suppression outlives the expiry", out["192.0.2.11"] != nil)
    check("watch target removed from list is dropped", out["gone.example"] == nil)
    check("WARP-on relay decision voided", out["a.example"]?.on == nil && out["a.example"]?.off == "direct")
    check("passive learned only under WARP is dropped", out["192.0.2.7"] == nil)
    check("passive keeps WARP-off decision, loses WARP-on", out["192.0.2.8"]?.off == "relay" && out["192.0.2.8"]?.on == nil)
    check("empty network removed", Bypass.sanitize(["n": ["x": E(host: "x", port: 443, source: "watch")]], watchKeys: []).isEmpty)
}

print("TCPDumpLine")
do {
    let local = "192.168.20.101"
    let syn = "1765800000.100000 IP 192.168.20.101.54321 > 192.0.2.7.443: Flags [S], seq 1, win 65535, length 0"
    let synack = "1765800000.130000 IP 192.0.2.7.443 > 192.168.20.101.54321: Flags [S.], seq 9, ack 2, length 0"
    let rst = "1765800000.200000 IP 192.0.2.7.443 > 192.168.20.101.54321: Flags [R.], seq 10, ack 2, length 0"
    let serverSyn = "1765800000.300000 IP 198.51.100.9.40000 > 192.168.20.101.22: Flags [S], seq 1, length 0"
    check("outgoing SYN", TCPDumpLine.parse(syn, local: local) == TCPEvent(kind: .synOut, remote: "192.0.2.7", port: 443, at: 1765800000.1, localPort: 54321, seq: 1))
    check("incoming SYN-ACK", TCPDumpLine.parse(synack, local: local)?.kind == .synAckIn)
    check("incoming RST", TCPDumpLine.parse(rst, local: local) == TCPEvent(kind: .rstIn, remote: "192.0.2.7", port: 443, at: 1765800000.2, localPort: 54321, seq: 10))
    check("inbound SYN to us is not ours to judge", TCPDumpLine.parse(serverSyn, local: local) == nil)
    check("garbage", TCPDumpLine.parse("tcpdump: listening on en7", local: local) == nil)
    check("ipv6 skipped", TCPDumpLine.parse("1.0 IP6 ::1.1 > ::2.2: Flags [S], seq 1", local: local) == nil)
}

do {
    let local = "192.168.20.101"
    let fin = "1765800000.200000 IP 192.168.20.101.54321 > 192.0.2.7.443: Flags [F.], seq 77, ack 2, length 0"
    check("our FIN is a close", TCPDumpLine.parse(fin, local: local)?.kind == .closeOut)
}

print("PassiveTracker")
do {
    func ev(_ k: TCPEvent.Kind, _ t: TimeInterval, port: Int = 443, lp: Int = 50000, seq: UInt32? = nil) -> TCPEvent {
        TCPEvent(kind: k, remote: "192.0.2.7", port: port, at: t, localPort: lp, seq: seq)
    }
    let hit = PassiveCandidate(ip: "192.0.2.7", port: 443, reason: .reset)

    // SNI 過濾的樣子:SYN → SYN-ACK → (ClientHello) → RST,連續三條連線。
    var tr = PassiveTracker()
    var got: PassiveCandidate?
    for i in 0..<3 {
        let t = Double(i) * 10
        _ = tr.feed(ev(.synOut, t, lp: 50000 + i))
        _ = tr.feed(ev(.synAckIn, t + 0.03, lp: 50000 + i, seq: UInt32.max))
        got = tr.feed(ev(.rstIn, t + 0.1, lp: 50000 + i, seq: 0))   // 序號繞回也要認得
        if i < 2 { check("reset #\(i + 1) not yet a candidate", got == nil) }
        check("repeated RST of one connection counts once", tr.feed(ev(.rstIn, t + 0.1, lp: 50000 + i, seq: 0)) == nil)
    }
    check("third handshake reset → candidate", got == hit)

    /// 每次都新開一條連線,然後餵 `rst`;回傳有沒有被判成候選。
    func fooled(_ rst: (Int, Double) -> [TCPEvent]) -> Bool {
        var tr = PassiveTracker()
        var any = false
        for i in 0..<6 {
            let t = Double(i) * 10
            _ = tr.feed(ev(.synOut, t, lp: 50000 + i))
            _ = tr.feed(ev(.synAckIn, t + 0.03, lp: 50000 + i, seq: 1000))
            for e in rst(i, t) where tr.feed(e) != nil { any = true }
        }
        return any
    }
    // 2026-12-23 誤判 Apple / Google / Microsoft 的那種:RST 是另一條舊連線的。
    check("RST of an older connection is not a handshake reset",
          !fooled { i, t in [ev(.rstIn, t + 0.1, lp: 40000 + i, seq: 1001)] })
    check("RST after the server sent data is a normal close",
          !fooled { i, t in [ev(.rstIn, t + 0.1, lp: 50000 + i, seq: 5321)] })
    check("RST answering our own close is not a block",
          !fooled { i, t in [ev(.closeOut, t + 0.05, lp: 50000 + i), ev(.rstIn, t + 0.1, lp: 50000 + i, seq: 1001)] })
    check("control: same shape with the right seq is a block",
          fooled { i, t in [ev(.rstIn, t + 0.1, lp: 50000 + i, seq: 1001)] })

    var spread = PassiveTracker()
    var spreadHit = false
    for i in 0..<3 {
        let t = Double(i) * 700   // 超過記憶時間,不累計
        _ = spread.feed(ev(.synOut, t))
        _ = spread.feed(ev(.synAckIn, t + 0.03, seq: 9))
        if spread.feed(ev(.rstIn, t + 0.1, seq: 10)) != nil { spreadHit = true }
    }
    check("resets far apart don't accumulate", !spreadHit)

    var bh = PassiveTracker()
    _ = bh.feed(ev(.synOut, 0, port: 22))
    _ = bh.feed(ev(.synOut, 1, port: 22))
    check("SYN retransmit x3 → timeout candidate", bh.feed(ev(.synOut, 3, port: 22)) == PassiveCandidate(ip: "192.0.2.7", port: 22, reason: .timeout))
    var par = PassiveTracker()
    let burst = (0..<6).compactMap { par.feed(ev(.synOut, Double($0) * 0.01, lp: 51000 + $0)) }
    check("parallel connections are not retransmits", burst.isEmpty)
    var refused = PassiveTracker()
    var last: PassiveCandidate?
    for i in 0..<3 {
        _ = refused.feed(ev(.synOut, Double(i), lp: 52000 + i))
        last = refused.feed(ev(.rstIn, Double(i) + 0.01, lp: 52000 + i, seq: 0))
    }
    check("SYN refused x3 → refused candidate", last?.reason == .refused)
}

print("Remote probe")
do {
    // 真的跑一次那段 python:沒人聽的埠要回不通,而且每個目標都要有答案。
    let targets = [BypassTarget(host: "127.0.0.1", port: 1), BypassTarget(host: "no-such-host.invalid", port: 443)]
    let r = run("/usr/bin/python3", ["-", "127.0.0.1,1,0", "no-such-host.invalid,443,1"], timeout: 20, input: Bypass.remoteProbe)
    check("every target gets an answer", Bypass.parseProbe(r.out, targets) == ["127.0.0.1:1": false, "no-such-host.invalid": false])
    check("garbage and out-of-range lines ignored", Bypass.parseProbe("Warning: x\nR 9 1\nR 0 1\n", targets) == ["127.0.0.1:1": true])
}

print("Bypass addresses")
check("new addresses go first, old ones kept", Bypass.mergeAddresses(old: ["a", "b"], fresh: ["c", "a"]) == ["c", "a", "b"])
check("nothing new leaves order untouched", Bypass.mergeAddresses(old: ["a", "b"], fresh: ["b"]) == ["a", "b"])
check("address list is bounded", Bypass.mergeAddresses(old: (0..<16).map(String.init), fresh: ["x"]).count == 16)

print("SelfHeal")
do {
    var h = HealCounter()
    var gaveUp = false
    for _ in 0..<4 { gaveUp = gaveUp || h.record(resolved: false, online: true) }
    check("four in a row is not enough", !gaveUp)
    check("fifth in a row gives up", h.record(resolved: false, online: true))
    var g = HealCounter()
    for _ in 0..<4 { _ = g.record(resolved: false, online: true) }
    _ = g.record(resolved: false, online: false)
    check("being offline resets the count", !g.record(resolved: false, online: true) && g.failures == 1)
    let up = IFF_UP
    check("vm bridge is not evidence of a network", !NetworkService.countsAsLive(name: "bridge100", flags: up))
    check("user bridge0 still counts", NetworkService.countsAsLive(name: "bridge0", flags: up))
    check("en0 counts", NetworkService.countsAsLive(name: "en0", flags: up))
}

print("Relay")
do {
    let rules = Relay.pfRules(port: 12300, include: ["1.2.3.4/32", "192.200.0.0/24"].compactMap { Prefix($0) },
                              exclude: ["198.51.100.1/32", "127.0.0.1/32"].compactMap { Prefix($0) })
    let lines = rules.split(separator: "\n").map(String.init)
    check("rdr per included subnet", lines.filter { $0.hasPrefix("rdr") }.count == 2)
    check("translation before filtering", lines[0].hasPrefix("rdr") && lines[1].hasPrefix("rdr") && lines[2].hasPrefix("pass"))
    check("every filter rule is final", lines.filter { $0.hasPrefix("pass") }.allSatisfy { $0.hasPrefix("pass out quick ") })
    check("exclusions first, wide prefixes last", lines[2].contains("127.0.0.1/32") && lines[3].contains("198.51.100.1/32") && lines.last!.contains("192.200.0.0/24"))
    let nested = Relay.pfRules(port: 1, include: [Prefix("0.0.0.0/0")!, Prefix("10.1.1.1/32")!], exclude: [Prefix("10.0.0.0/8")!]).split(separator: "\n").filter { $0.hasPrefix("pass") }
    check("an exclusion beats the wider include, a longer include beats it", nested[0].contains("10.1.1.1/32") && nested[1].contains("10.0.0.0/8") && nested[2].contains("0.0.0.0/0"))
    check("no includes still excludes", Relay.pfRules(port: 1, include: [], exclude: [Prefix("127.0.0.1/32")!]) == "pass out quick inet proto tcp to 127.0.0.1/32\n")

    check("stranded when source address is gone", Relay.isStranded(origin: "10.0.0.5", addresses: ["127.0.0.1", "10.1.0.9"]))
    check("not stranded while address remains", !Relay.isStranded(origin: "10.0.0.5", addresses: ["10.0.0.5", "10.1.0.9"]))
    check("unknown origin → leave it", !Relay.isStranded(origin: "", addresses: ["10.1.0.9"]))
    check("unreadable or empty addresses → leave it", !Relay.isStranded(origin: "10.0.0.5", addresses: nil) && !Relay.isStranded(origin: "10.0.0.5", addresses: ["127.0.0.1"]))

    func ok(_ s: String) -> String? { if case .success(let v) = Relay.checkRoute(s) { v } else { nil } }
    check("bare address becomes /32", ok("1.2.3.4") == "1.2.3.4/32")
    check("host bits cleared", ok("203.0.113.9/24") == "203.0.113.0/24")
    check("bad octet rejected", ok("999.1.1.1/8") == nil)
    check("everything rejected", ok("0.0.0.0/0") == nil)
    check("private rejected", ok("10.0.0.0/8") == nil)
    check("WARP resolver rejected", ok("162.159.36.0/24") == nil)
    check("ipv6 rejected", ok("2001:db8::/32") == nil)

    let log = """
    2026-12-23 11:08:28.159 Df logger[75006:f6612203] c : fatal: failed to establish ssh session (1)
    2026-12-23 11:08:28.160 Df logger[75006:f6612203]  s: warning: closed channel 438 got cmd=TCP_EOF len=0
    2026-12-23 11:08:28.170 Df logger[75006:f6612203] c : exiting
    """
    check("syslog reason prefers the fatal line", Relay.pickReason(log)?.contains("failed to establish") == true)
    check("no syslog lines → nil", Relay.pickReason("Timestamp Ty Process") == nil)
    let ls = Relay.parseListeners("p100\nn127.0.0.1:12300\nn[::1]:12300\np200\nn*:22\np1\nn*:80\n")
    check("listeners grouped by port, launchd never a target", ls == [12300: [100], 22: [200]])
    let ns = "Proto Recv-Q\ntcp4  0  0  192.168.1.5.54321  192.200.0.111.443  ESTABLISHED\ntcp4  0  0  127.0.0.1.12300  192.168.1.5.54321  ESTABLISHED\n"
    check("intercepted when the other end is local", Relay.isIntercepted(ns, source: "192.168.1.5.54321"))
    check("direct connection is not intercepted", !Relay.isIntercepted(ns, source: "192.168.1.5.5432") && !Relay.isIntercepted("tcp4 0 0 192.168.1.5.54321 192.200.0.111.443 ESTABLISHED", source: "192.168.1.5.54321"))
    check("own command line is readable", Relay.commandLine(of: getpid())?.contains("helper-tests") == true)
}

print("RelayAuto.borrowed")
do {
    let now = Date(timeIntervalSince1970: 1_000_000)
    let id = RelayAuto.Identity(gateway: "10.2.0.250", mac: "0:0:5e:0:53:1", interface: "en0")
    func pin(_ key: String, _ blocked: Bool, _ age: Double = 60) -> RelayAuto.Pin {
        .init(key: key, checked: now.addingTimeInterval(-age), blocked: blocked)
    }
    check("same gateway device elsewhere, blocked → borrow", RelayAuto.borrowed(for: id, from: [pin("10.1.0.250|0:0:5e:0:53:1", true)], now: now)?.blocked == true)
    check("never borrow 'open'", RelayAuto.borrowed(for: id, from: [pin("10.1.0.250|0:0:5e:0:53:1", false)], now: now) == nil)
    check("stale not borrowed", RelayAuto.borrowed(for: id, from: [pin("10.1.0.250|0:0:5e:0:53:1", true, 90000)], now: now) == nil)
    check("WARP pin not borrowed for WARP-off", RelayAuto.borrowed(for: id, from: [pin("10.1.0.250|0:0:5e:0:53:1|warp", true)], now: now) == nil)
    check("no mac → nothing to match", RelayAuto.borrowed(for: .init(gateway: "x", mac: "", interface: "en0"), from: [pin("y", true)], now: now) == nil)
}

print("Tools")
do {
    check("tools only come from the protected folder", [WireGuard.goPath, WireGuard.wgPath, CampusVPN.openconnectPath, Relay.sshuttlePath].compactMap { $0 }.allSatisfy { $0.hasPrefix("/usr/local/libexec/networkswitcher-tools/") })
    check("missing tool is nil, never a fallback", Tools.path("no-such-tool") == nil)
    check("VPN trusts only the exported system roots", CampusVPN.configText(user: "114AB0000").contains("no-system-trust\ncafile=/usr/local/libexec/networkswitcher-tools/roots.pem"))
    // 助手的原始碼裡不該再出現 Homebrew 的執行檔路徑(收舊行程的那份清單除外)。
    let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/Helper").standardizedFileURL
    let offenders = ((try? FileManager.default.contentsOfDirectory(at: here, includingPropertiesForKeys: nil)) ?? []).filter { f in
        ((try? String(contentsOf: f, encoding: .utf8)) ?? "").split(separator: "\n").contains { l in
            l.contains("\"/opt/homebrew") && !l.contains("sshuttleLocations")
        }
    }
    check("no Homebrew path is executed by the helper", offenders.isEmpty)
}

print("Upstream")
do {
    func bad(_ edit: (inout Upstream.Settings) -> Void) -> Bool {
        var s = Upstream.Settings(relayHost: "root@192.0.2.1", relayKey: "/Users/x/.ssh/id_ed25519",
                                  dohURL: "https://dns.example.com/q", dohHost: "dns.example.com", dohIP: "192.0.2.2")
        edit(&s)
        return Upstream.validate(s) != nil
    }
    check("normal settings pass", !bad { _ in })
    check("ssh option as host rejected", bad { $0.relayHost = "-oProxyCommand=touch /tmp/x@y" })
    check("option smuggled through key rejected", bad { $0.relayKey = "/k -oProxyCommand=id" })
    check("newline rejected", bad { $0.dohHost = "a.example\n1.2.3.4 bank.example" })
    check("custom ssh port accepted", !bad { $0.relayHost = "relay@192.0.2.1:2222" })
    check("bad port rejected", bad { $0.relayHost = "relay@192.0.2.1:99999" } && bad { $0.relayHost = "relay@192.0.2.1:22 -oX" })
    check("port split off", Relay.splitTarget("relay@192.0.2.1:2222") == ("relay@192.0.2.1", 2222))
    check("no port", Relay.splitTarget("relay@192.0.2.1") == ("relay@192.0.2.1", nil))
    check("plain http rejected", bad { $0.dohURL = "http://dns.example.com/q" })
    check("bad ip rejected", bad { $0.dohIP = "999.1.1.1" })

    let hosts = "127.0.0.1 localhost\n"
    let once = Upstream.pinned(hosts, host: "dns.example.com", ip: "192.0.2.2")
    check("pin added", once.contains("192.0.2.2  dns.example.com") && once.hasPrefix(hosts))
    check("pin is idempotent", Upstream.pinned(once, host: "dns.example.com", ip: "192.0.2.2") == once)
    check("IP endpoint needs no pin", Upstream.pinned(hosts, host: "1.1.1.1", ip: "1.1.1.1") == hosts)
    check("switching to an IP endpoint removes the old pin", !Upstream.pinned(once, host: "1.1.1.1", ip: "1.1.1.1").contains("dns.example.com"))
    check("lost end marker keeps the user's lines",
          Upstream.pinned("a\n# >>> network-switcher >>>\n9.9.9.9 mine\n", host: "", ip: "").contains("9.9.9.9 mine"))
}

print("CampusVPN")
do {
    let wrong = "POST https://x/ssl-vpn/login.esp\nAuthentication failure: Invalid username or password\nEnter login credentials\nUser input required in non-interactive mode\nFailed to complete authentication"
    check("wrong password beats the follow-up prompt", CampusVPN.classify(wrong) == .rejected)
    check("locked beats everything", CampusVPN.classify("Authentication failure: Account locked out\nUser input required in non-interactive mode") == .locked)
    check("prompt alone", CampusVPN.classify("Username: ***\nUser input required in non-interactive mode\nFailed to complete authentication") == .input)
    check("unresolvable host is a network error", CampusVPN.classify("getaddrinfo failed for host 'x'\nFailed to open HTTPS connection to x\nFailed to complete authentication") == .network)
    check("unknown output is not retried", CampusVPN.classify("something new") == .other && !CampusVPN.Failure.other.retryable)
    check("only network errors retry", [CampusVPN.Failure.rejected, .locked, .input, .other].allSatisfy { !$0.retryable } && CampusVPN.Failure.network.retryable)

    check("student id accepted", CampusVPN.credentials(user: " 114AB0000 ", password: "p w#1")?.user == "114AB0000")
    check("newline in user rejected", CampusVPN.credentials(user: "114AB0000\nscript=/tmp/x", password: "x") == nil)
    check("option as user rejected", CampusVPN.credentials(user: "--script=x", password: "x") == nil)
    check("newline in password rejected", CampusVPN.credentials(user: "114AB0000", password: "a\nb") == nil)
    check("log never shows the full id", CampusVPN.credentials(user: "114AB0000", password: "x")?.masked == "114***00")
    check("password never in the config file", !CampusVPN.configText(user: "114AB0000").contains("password"))
    check("address parsed", CampusVPN.parseAddress("Connected\nConfigured as 172.24.1.2, with SSL disconnected and ESP established") == "172.24.1.2")

    func sh(_ script: String, _ args: [String]) -> (status: Int32, out: String) {
        run("/bin/sh", ["-c", script, "sh"] + args, timeout: 20)
    }
    check("route script parses", sh("printf '%s' \"$1\" | /bin/sh -n", [CampusVPN.routeScript]).status == 0)
    let report = sh("printf '%s' \"$1\" > /tmp/ns-report.$$; /bin/sh /tmp/ns-report.$$ --cookie 'user=114AB0000&domain=a%26b&computer=<mac>' --client-ip 172.24.1.2 --md5 abc --client-os Mac | xmllint --noout - && echo VALID; rm -f /tmp/ns-report.$$", [CampusVPN.reportScript])
    check("device report is valid XML", report.out.contains("VALID"))
}

print("Shell")
do {
    check("stdin is delivered", run("/bin/cat", [], timeout: 5, input: "hello").out == "hello")
    // 主行程結束、背景子行程還握著管線:不能跟著等 5 秒。
    let t0 = Date()
    let r = run("/bin/sh", ["-c", "echo hi; sleep 5 &"], timeout: 10)
    check("inherited pipe does not block", r.out == "hi\n" && Date().timeIntervalSince(t0) < 3)
    surviveHangups()
    var pair: [Int32] = [0, 0]
    socketpair(AF_UNIX, SOCK_STREAM, 0, &pair)
    close(pair[1])
    // 沒有保護的話,這一行會直接結束測試行程(exit 141)。
    check("writing to a hung-up client is survivable", write(pair[0], "x", 1) == -1 && errno == EPIPE)
    close(pair[0])
    check("children keep the default SIGPIPE",
          run("/bin/bash", ["-c", "yes | head -1; echo ${PIPESTATUS[0]}"], timeout: 5).out == "y\n141\n")
    let t1 = Date()
    check("timeout still kills", run("/bin/sleep", ["20"], timeout: 1).status != 0 && Date().timeIntervalSince(t1) < 5)
}

print("Cached / Worker")
do {
    nonisolated(unsafe) var n = 0
    let c = Cached(ttl: 100) { () -> Int in n += 1; return n }
    check("cached value reused", c.get() == 1 && c.get() == 1)
    c.invalidate()
    check("invalidate forces a reload", c.get() == 2)
    let w = Worker("test")
    let gate = DispatchSemaphore(value: 0), started = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
    w.submit { started.signal(); gate.wait() }
    started.wait()
    let queued = w.submit { done.signal() }
    let merged = w.submit { done.signal() }
    gate.signal()
    check("one waits, the rest merge", queued && !merged && done.wait(timeout: .now() + 2) == .success
          && done.wait(timeout: .now() + 0.2) == .timedOut)
}

finish()
