// 模式定義、套用,以及「跟著網路走」。
//
// 原本的做法只把 DNS 設到「當下的主要服務」,然後就不管了。實際使用時這會靜默失效:
// 在有線網路選了「挖地道」,隔天改用手機熱點 —— 設定還留在有線那個服務上,
// Wi-Fi 這邊什麼都沒有,於是 DNS 悄悄變回 DHCP 給的明文解析器。
// 選單列圖示照樣顯示地道,人不會發現自己已經在牆內裸奔。
//
// 所以模式要記下來,並且在主要網路服務改變時自動跟上。

import Foundation
import SystemConfiguration

// C 函式指標不能捕獲上下文,所以回呼要放在檔案層級,不能掛在型別上。
private nonisolated(unsafe) var networkChangeHandler: (() -> Void)?

private let networkChangeCallback: SCDynamicStoreCallBack = { _, _, _ in
    networkChangeHandler?()
}

struct Mode {
    let id: String
    let label: String
    /// 空陣列代表交還 DHCP。
    let servers: [String]
}

let modes: [Mode] = [
    Mode(id: "outside", label: "牆外的世界", servers: ["127.0.0.2"]),
    Mode(id: "default", label: "原始狀態", servers: []),
]

enum DNSMode {
    static let stateDir = "/Library/Application Support/Network Switcher"
    static let modePath = "\(stateDir)/dns-mode.txt"

    /// 由這支程式設過的位址。判斷某個服務上的設定是不是我們留下的,
    /// 才不會去動使用者自己在系統設定裡填的 DNS。
    static let ownedServers = Set(modes.flatMap(\.servers))

    /// 已經移除的模式留下的位址(挖地道 127.0.0.1)。
    ///
    /// 只用在清理,**不能**併進 modeID 的比對 —— 併進去的話,一台停在
    /// 127.0.0.1 的機器會被認成某個已經不存在的模式,而不是 custom。
    ///
    /// 不列的話後果更糟:那些位址不再屬於 ownedServers,clearStaleSettings
    /// 會把它們當成「使用者自己填的 DNS」而永遠不動 —— 於是某個服務被釘死在
    /// 一個轉發器上,而那個轉發器的 daemon 已經跟著這次移除被刪掉了。
    static let legacyServers: Set<String> = ["127.0.0.1"]

    // MARK: - 記住使用者選的模式

    static func remember(_ id: String) {
        try? FileManager.default.createDirectory(
            atPath: stateDir, withIntermediateDirectories: true)
        try? "\(id)\n".write(toFile: modePath, atomically: true, encoding: .utf8)
    }

    static func saved() -> Mode? {
        guard let raw = try? String(contentsOfFile: modePath, encoding: .utf8) else { return nil }
        let id = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return modes.first { $0.id == id }
    }

    /// 記著的模式若已經被移除,改記成「原始狀態」。
    ///
    /// 不做的話 saved() 回 nil,reapplySavedMode 就整段跳過 —— 模式不再跟著網路走,
    /// 而且沒有任何錯誤訊息。停在 tunnel 的機器升級後會安靜地失去這個功能。
    static func migrateRemovedMode() {
        guard let raw = try? String(contentsOfFile: modePath, encoding: .utf8) else { return }
        let id = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, !modes.contains(where: { $0.id == id }) else { return }
        Log.write("記著的模式「\(id)」已經移除,改記成 default")
        remember("default")
    }

    // MARK: - 讀寫單一服務

    /// nil 代表「讀不到」,跟「沒設 DNS」(空陣列)是兩件完全不同的事。
    ///
    /// 分不開的話會出人命:子指令失敗時 run() 把錯誤訊息放在 out 裡回來,
    /// 舊版直接把那串字當成 DNS 伺服器清單 —— 於是 modeID 判成 "custom",
    /// 自檢認定「模式跑掉了」,就自作主張把 DNS 重寫一遍。
    /// 使用者看到的那句 "Bad file descriptor" 只是表面,真正危險的是它會動你的網路設定。
    ///
    /// 先直接讀 SystemConfiguration:自檢每分鐘要對每個網路服務問一次,全部走
    /// `networksetup` 的話一分鐘就是十幾個子行程。讀不到才退回去問它。
    static func servers(of service: String) -> [String]? {
        if let direct = serversFromPreferences(service) { return direct }
        let result = run("/usr/sbin/networksetup", ["-getdnsservers", service])

        // 「沒設 DNS」先用這句話認出來,不看 exit code。
        // 實測這個情況 networksetup 是回 0 沒錯,但把最常見的正常狀態
        // 押在一個外部指令的 exit code 上沒有必要 —— 認這句話就夠,
        // 而真正的失敗(不論是 networksetup 自己報錯還是 run() 根本沒跑起來)
        // 都不會印出這句,一律落到下面的 status 判斷。
        if result.out.contains("aren't any DNS Servers set") { return [] }

        guard result.status == 0 else {
            let why = result.out.trimmingCharacters(in: .whitespacesAndNewlines)
            Log.write("!! 讀不到 \(service) 的 DNS 設定(status=\(result.status)):\(why.prefix(200))")
            return nil
        }
        return result.out.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// nil = 找不到這個服務或讀不到設定;有這個服務、但沒設 DNS 才是空陣列。
    private static func serversFromPreferences(_ service: String) -> [String]? {
        guard let prefs = SCPreferencesCreate(nil, "tw.haco.networkswitcher" as CFString, nil),
              let set = SCNetworkSetCopyCurrent(prefs),
              let services = SCNetworkSetCopyServices(set) as? [SCNetworkService],
              let hit = services.first(where: { SCNetworkServiceGetName($0) as String? == service }),
              let dns = SCNetworkServiceCopyProtocol(hit, kSCNetworkProtocolTypeDNS)
        else { return nil }
        guard let config = SCNetworkProtocolGetConfiguration(dns) as? [String: Any] else { return [] }
        return config[kSCPropNetDNSServerAddresses as String] as? [String] ?? []
    }

    /// 同樣地,nil 是「不知道」而不是「不是任何已知模式」。
    static func modeID(of service: String) -> String? {
        servers(of: service).map(modeID(servers:))
    }

    static func modeID(servers: [String]) -> String {
        let now = Set(servers)
        return modes.first { Set($0.servers) == now }?.id ?? "custom"
    }

    @discardableResult
    static func write(_ mode: Mode, to service: String) -> String? {
        let args = ["-setdnsservers", service] + (mode.servers.isEmpty ? ["Empty"] : mode.servers)
        let result = run("/usr/sbin/networksetup", args)
        guard result.status == 0 else {
            return result.out.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return nil
    }

    // MARK: - 清掉其他服務上的舊設定
    //
    // 只有主要服務該帶著我們的設定。留在其他服務上的舊值會在切換網路時
    // 讓機器回到一個使用者早就換掉的模式 —— 而且不會有任何提示。

    static func clearStaleSettings(except keep: String) {
        for service in allServices() where service != keep {
            // 讀不到就跳過。清除是破壞性動作,不能建立在讀失敗上。
            guard let current = servers(of: service).map(Set.init) else { continue }
            guard !current.isEmpty,
                  current.isSubset(of: ownedServers.union(legacyServers)) else { continue }
            run("/usr/sbin/networksetup", ["-setdnsservers", service, "Empty"])
            Log.write("清掉 \(service) 上的舊設定 \(current.sorted().joined(separator: ","))")
        }
    }

    /// 列出所有網路服務。優先用 SystemConfiguration,拿不到才退回文字解析。
    static func allServices() -> [String] {
        if let prefs = SCPreferencesCreate(nil, "tw.haco.networkswitcher" as CFString, nil),
           let set = SCNetworkSetCopyCurrent(prefs),
           let services = SCNetworkSetCopyServices(set) as? [SCNetworkService] {
            let names = services.compactMap { SCNetworkServiceGetName($0) as String? }
            if !names.isEmpty { return names }
        }

        let out = run("/usr/sbin/networksetup", ["-listallnetworkservices"]).out
        return out.split(separator: "\n").dropFirst()
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            // 前置星號代表這個服務被停用。
            .map { $0.hasPrefix("*") ? String($0.dropFirst()) : $0 }
    }

    // MARK: - 主要服務改變時自動跟上

    private nonisolated(unsafe) static var watcherStore: SCDynamicStore?

    /// 監看 configd 的主要服務鍵。換網路、插拔網路線、VPN 上下線都會觸發。
    static func startWatching(onChange: @escaping () -> Void) {
        networkChangeHandler = onChange

        let thread = Thread {
            var context = SCDynamicStoreContext(
                version: 0, info: nil, retain: nil, release: nil, copyDescription: nil)

            guard let store = SCDynamicStoreCreate(
                nil, "tw.haco.networkswitcher.watch" as CFString, networkChangeCallback, &context)
            else {
                Log.write("!! 網路變化監看器建立失敗,模式將不會自動跟著網路走")
                return
            }
            watcherStore = store

            let keys = ["State:/Network/Global/IPv4", "State:/Network/Global/IPv6"] as CFArray
            SCDynamicStoreSetNotificationKeys(store, keys, nil)

            guard let source = SCDynamicStoreCreateRunLoopSource(nil, store, 0) else {
                Log.write("!! 監看器 run loop source 建立失敗")
                return
            }
            CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .defaultMode)
            Log.write("網路變化監看器已啟動")
            CFRunLoopRun()
        }
        thread.name = "network-watcher"
        thread.start()
    }
}
