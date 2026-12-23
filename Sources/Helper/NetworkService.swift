// 判斷「現在上網走的是哪個網路服務」。
//
// 這是整支程式最容易壞的一步,曾經讓選單列卡在問號 —— 原本的做法是解析
// `networksetup -listnetworkserviceorder` 的文字輸出,用 `Device: enN)` 反查服務名。
// 它有兩個硬傷:
//
//   1. VPN 服務(WireGuard / Tailscale / Surfshark)在那份清單裡 `Device:` 欄位是空的。
//      只要預設路由走 utun,這個比對必定落空。
//   2. 純文字比對完全依賴 networksetup 的輸出格式與它能不能連上 configd。
//
// 現在改成三條路徑,任一條解得出來就算數,而且每條都留下紀錄 ——
// 下次再壞的時候,log 會直接說是哪一層斷的,不必再靠猜。

import Foundation
import SystemConfiguration

enum NetworkService {

    struct Resolution {
        /// 解出來的服務名稱(例如 "Wi-Fi")。三條路都失敗才是 nil。
        let name: String?
        /// 由哪一層解出來的 — 只為了寫進 log。
        let via: String
        /// 這台機器看起來有沒有在連網。用來分辨「真的沒網路」與「有網路卻解不出服務」,
        /// 前者是正常狀態,後者才是這支 daemon 壞掉了。
        let looksOnline: Bool
    }

    // MARK: - 對外入口

    /// 給選單的狀態用:只問一次、不重試、不寫 log、不 fork 子行程。
    /// 問不到就是「現在沒有網路」—— 判斷是不是 helper 自己壞了是自檢的事。
    static func current() -> String? {
        // 第二條路不能省:GlobalProtect 連著時主要服務是 `gpd.pan`,沒有名稱可讀,
        // 但主要介面仍是實體網卡,用介面反查得到(2026-12-17 實測)。
        viaDynamicStore(quiet: true) ?? viaPreferences(quiet: true)
    }

    /// 依序試三條路徑。開機初期 SystemConfiguration 可能還沒把值填好,所以短暫重試。
    static func resolve(retries: Int = 3) -> Resolution {
        for attempt in 0..<max(1, retries) {
            if let hit = attemptOnce() {
                WarnOnce.retain(prefix: "service:unresolved:", keys: [])
                return hit
            }
            if attempt < retries - 1 { usleep(400_000) }
        }

        let route = defaultRouteInterface()
        let live = liveInterfaces()
        // 判斷「該不該解得出來」不能只看 route:如果這個行程的執行環境壞到連
        // 子指令都跑不動,route 也會一起失敗,於是看起來像「本來就沒網路」,
        // 自癒因此不會被觸發 —— 那正是原本沉默壞掉十五小時的樣子。
        // getifaddrs 直接問核心,不經 configd、不 fork 子行程,壞環境下仍然可信。
        let online = route != nil || !live.isEmpty
        let evidence = "預設路由=\(route ?? "無") 介面=\(live.isEmpty ? "無" : live.joined(separator: ","))"
        // 同一種狀況只講一次。離線一個晚上原本會寫上千行同一句話(實測 1136 行),
        // 把真正有用的紀錄全部輪替掉。證據變了(例如介面出現了)才再講。
        WarnOnce.retain(prefix: "service:unresolved:", keys: ["service:unresolved:\(evidence)"])
        WarnOnce.fire("service:unresolved:\(evidence)", "!! 三條路徑都解不出網路服務(\(evidence))")
        return Resolution(name: nil, via: "全部失敗", looksOnline: online)
    }

    private static func attemptOnce() -> Resolution? {
        if let name = viaDynamicStore() {
            return Resolution(name: name, via: "SCDynamicStore", looksOnline: true)
        }
        if let name = viaPreferences() {
            return Resolution(name: name, via: "SCPreferences", looksOnline: true)
        }
        if let name = viaNetworksetup() {
            return Resolution(name: name, via: "networksetup", looksOnline: true)
        }
        return nil
    }

    // MARK: - 路徑 1:SCDynamicStore
    //
    // 直接問 configd「現在的主要服務是哪個」。這正是系統自己的判斷,
    // 對 VPN、utun、任何介面一律有效,而且不必解析任何文字。

    private static func viaDynamicStore(quiet: Bool = false) -> String? {
        guard let store = SCDynamicStoreCreate(nil, "tw.haco.networkswitcher" as CFString, nil, nil)
        else {
            if !quiet { Log.write("SCDynamicStore 建立失敗") }
            return nil
        }

        // IPv4 優先;純 IPv6 的網路(校網以外偶爾會遇到)退而求其次。
        for family in ["IPv4", "IPv6"] {
            let key = "State:/Network/Global/\(family)" as CFString
            guard let global = SCDynamicStoreCopyValue(store, key) as? [String: Any],
                  let uuid = global["PrimaryService"] as? String
            else { continue }

            let setupKey = "Setup:/Network/Service/\(uuid)" as CFString
            if let setup = SCDynamicStoreCopyValue(store, setupKey) as? [String: Any],
               let name = setup["UserDefinedName"] as? String, !name.isEmpty {
                return name
            }
            if !quiet {
                // 某些 VPN(例如 GlobalProtect 的 gpd.pan)是動態服務,本來就沒有設定可讀。
                WarnOnce.fire("service:unnamed:\(uuid)",
                              "SCDynamicStore 拿到 \(family) PrimaryService=\(uuid),但讀不到服務名稱")
            }
        }
        return nil
    }

    // MARK: - 路徑 2:SCPreferences
    //
    // configd 的動態值讀不到時,改讀設定檔裡的服務清單,
    // 用主要介面的 BSD 名稱(en0 / utun4)反查。

    private static func viaPreferences(quiet: Bool = false) -> String? {
        guard let device = primaryInterface() ?? (quiet ? nil : defaultRouteInterface()) else { return nil }
        guard let prefs = SCPreferencesCreate(nil, "tw.haco.networkswitcher" as CFString, nil),
              let set = SCNetworkSetCopyCurrent(prefs),
              let services = SCNetworkSetCopyServices(set) as? [SCNetworkService]
        else {
            if !quiet { Log.write("SCPreferences 讀不到服務清單") }
            return nil
        }

        for service in services {
            guard let interface = SCNetworkServiceGetInterface(service),
                  let bsd = SCNetworkInterfaceGetBSDName(interface) as String?,
                  bsd == device,
                  let name = SCNetworkServiceGetName(service) as String?
            else { continue }
            return name
        }
        return nil
    }

    /// configd 記錄的主要介面。比 route 更貼近系統自己的判斷。
    private static func primaryInterface() -> String? {
        guard let store = SCDynamicStoreCreate(nil, "tw.haco.networkswitcher" as CFString, nil, nil)
        else { return nil }
        for family in ["IPv4", "IPv6"] {
            let key = "State:/Network/Global/\(family)" as CFString
            if let global = SCDynamicStoreCopyValue(store, key) as? [String: Any],
               let device = global["PrimaryInterface"] as? String, !device.isEmpty {
                return device
            }
        }
        return nil
    }

    // MARK: - 路徑 3:networksetup 文字解析
    //
    // 最後的退路 —— 原本唯一的做法。configd 整個連不上時它同樣會失敗,
    // 但兩條 SC 路徑若因權限或時序拿不到值,這條仍可能通。

    private static func viaNetworksetup() -> String? {
        guard let device = defaultRouteInterface() ?? primaryInterface() else { return nil }

        let order = run("/usr/sbin/networksetup", ["-listnetworkserviceorder"])
        guard order.status == 0, !order.out.isEmpty else {
            Log.write("networksetup 執行失敗(status=\(order.status)):\(order.out.prefix(200))")
            return nil
        }

        // 格式:"(1) Wi-Fi" 後面接 "(Hardware Port: Wi-Fi, Device: en0)"
        var pendingName: String?
        for raw in order.out.split(separator: "\n") {
            let line = String(raw)
            if line.hasPrefix("("), let close = line.firstIndex(of: ")") {
                let name = line[line.index(after: close)...].trimmingCharacters(in: .whitespaces)
                if !name.isEmpty, !line.contains("Hardware Port:") { pendingName = name }
            }
            if line.contains("Device: \(device))"), let name = pendingName {
                return name
            }
        }
        return nil
    }

    // MARK: - 共用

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
    ///
    /// 虛擬機的橋接(`bridge100` 起跳)、`vmenet`、`awdl`/`llw`(AirDrop)也不算:
    /// 它們的位址是這台機器自己給自己的,拔掉網路線照樣在。2026-12-23 實測離線時
    /// `預設路由=無 介面=bridge100,bridge101,bridge102`,每次離線都被當成「helper 壞了」。
    /// 使用者自己建的橋接是 `bridge0`,那可能真的是上網的介面,所以只排除三位數編號的。
    static func countsAsLive(name: String = "", flags: Int32) -> Bool {
        if name.range(of: #"^(bridge\d{3}|vmenet|awdl|llw|ap\d)"#, options: .regularExpression) != nil {
            return false
        }
        return flags & IFF_UP != 0 && flags & IFF_LOOPBACK == 0 && flags & IFF_POINTOPOINT == 0
    }

    /// 這台機器現在所有的 IPv4 位址。nil = 問不到(跟「一個都沒有」不同)。
    static func ipv4Addresses() -> [(interface: String, address: String)]? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return nil }
        defer { freeifaddrs(head) }
        var out: [(String, String)] = []
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let sa = entry.pointee.ifa_addr, Int32(sa.pointee.sa_family) == AF_INET else { continue }
            var addr = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &addr, &buf, socklen_t(buf.count)) != nil else { continue }
            out.append((String(cString: entry.pointee.ifa_name), String(cString: buf)))
        }
        return out
    }

    /// 目前帶著可用位址的介面(不含 loopback 與 link-local)。
    ///
    /// 這是唯一一個不依賴 configd、也不依賴 fork 子行程的訊號,所以拿它來判斷
    /// 「這台機器是不是其實有網路」最可靠 —— 前兩者都可能跟著執行環境一起壞掉。
    static func liveInterfaces() -> [String] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }

        var found: Set<String> = []
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(entry.pointee.ifa_flags)
            let name = String(cString: entry.pointee.ifa_name)
            guard countsAsLive(name: name, flags: flags), let sa = entry.pointee.ifa_addr else { continue }

            switch Int32(sa.pointee.sa_family) {
            case AF_INET:
                let addr = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                    $0.pointee.sin_addr.s_addr.bigEndian
                }
                // 169.254/16 是拿不到 DHCP 時自己編的,不算真的連上網路。
                if addr >> 16 != 0xA9FE { found.insert(name) }
            case AF_INET6:
                let isLinkLocal = sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                    $0.pointee.sin6_addr.__u6_addr.__u6_addr8.0 == 0xFE
                        && ($0.pointee.sin6_addr.__u6_addr.__u6_addr8.1 & 0xC0) == 0x80
                }
                if !isLinkLocal { found.insert(name) }
            default:
                continue
            }
        }
        return found.sorted()
    }

    /// 預設路由走哪個介面。
    static func defaultRouteInterface() -> String? {
        for family in ["-inet", "-inet6"] {
            let route = run("/sbin/route", ["-n", "get", family, "default"])
            guard route.status == 0,
                  let line = route.out.split(separator: "\n")
                      .first(where: { $0.contains("interface:") }),
                  let device = line.split(separator: ":").last?
                      .trimmingCharacters(in: .whitespaces),
                  !device.isEmpty
            else { continue }
            return device
        }
        return nil
    }
}
