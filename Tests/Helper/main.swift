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

finish()
