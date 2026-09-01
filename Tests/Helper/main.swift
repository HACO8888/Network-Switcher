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

finish()
