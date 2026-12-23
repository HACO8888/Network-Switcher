// DNS 模式的套用與自癒。原本在 main.swift;搬出來是因為測試不編 main.swift(它有頂層程式碼)。

import Foundation

// MARK: - 撐不住就讓 launchd 換個環境重來
//
// 這支 daemon 開機時起得很早(實測在 configd 起來後一秒),曾經整整壞了十五小時:
// 解析網路服務的呼叫一直失敗,而 daemon 自己活得好好的,所以 KeepAlive 也不會重拉它。
// 有預設路由卻連續解不出服務,就是這個進程的執行環境壞了 —— 這種狀態靠自己修不回來,
// 直接退出讓 launchd 用乾淨的環境重啟,比繼續假裝正常有用。

/// 「連續五次」的計數,抽成值型別是為了測得到。
struct HealCounter {
    static let threshold = 5
    private(set) var failures = 0

    /// 回傳 true = 該退出了。
    ///
    /// `online == false` 要**歸零**,不能只是跳過:跳過的話計數會跨越好幾段離線期一路累積,
    /// 2026-12-23 的 log 就是 08:51、08:59、09:03 各記一次 —— 三次完全不相干的換網路,
    /// 湊滿五次就把自己重啟,順便砍斷所有經跳板的連線。
    mutating func record(resolved: Bool, online: Bool) -> Bool {
        guard !resolved, online else { failures = 0; return false }
        failures += 1
        return failures >= Self.threshold
    }
}

enum SelfHeal {
    private nonisolated(unsafe) static var counter = HealCounter()

    /// **只由每分鐘的自檢呼叫。** 原本選單的 status 也會算進來(每十秒一次),
    /// 「連續五次」於是從五分鐘縮成五十秒 —— 睡醒之後 Wi-Fi 慢一點連上就足以觸發。
    static func record(_ resolution: NetworkService.Resolution) {
        let before = counter.failures
        let giveUp = counter.record(resolved: resolution.name != nil, online: resolution.looksOnline)
        if counter.failures == 0 {
            if before > 0, resolution.name != nil {
                Log.write("網路服務恢復解析(先前連續失敗 \(before) 次)")
            }
            return
        }
        Log.write("有預設路由卻解不出網路服務(第 \(counter.failures)/\(HealCounter.threshold) 次)")
        if giveUp {
            Log.write("!! 執行環境判定為壞掉,主動退出讓 launchd 重啟")
            // Log 是非同步寫的,立刻 exit 會把這句話丟掉 —— 而它是唯一的死因紀錄。
            Log.flush()
            exit(70)
        }
    }
}

// MARK: - 輔助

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

/// 切換前先確認解析器真的會回答,免得靜默切到一個在這個環境根本不通的 DNS。
///
/// 轉發器冷啟動時第一次查詢要先建 TLS 連線,實測超過兩秒 —— 原本的 `+time=2 +tries=1`
/// 會把還活著、只是還沒暖機的轉發器誤判成死的,於是切換被擋下來。所以給足時間並重試。
func resolverAlive(_ address: String) -> Bool {
    for attempt in 0..<2 {
        let probe = run("/usr/bin/dig",
                        ["+short", "+time=6", "+tries=1", "@\(address)", "example.com"])
        if probe.status == 0,
           !probe.out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return true
        }
        if attempt == 0 { Log.write("解析器 \(address) 第一次沒回應,重試") }
    }
    Log.write("!! 解析器 \(address) 兩次都沒回應")
    return false
}

// MARK: - 套用模式

func apply(modeID: String) -> [String: Any] {
    guard let mode = modes.first(where: { $0.id == modeID }) else {
        return ["ok": false, "error": "不認識的模式"]
    }

    let resolution = NetworkService.resolve()
    guard let service = resolution.name else {
        return ["ok": false, "error": "找不到目前使用中的網路服務"]
    }

    ensureLoopbackAlias()

    if let resolver = mode.servers.first, !resolverAlive(resolver) {
        return ["ok": false, "error": "\(mode.label) 的轉發器沒有回應,已保留原設定"]
    }

    if let problem = DNSMode.write(mode, to: service) {
        return ["ok": false, "error": "設定失敗:\(problem)"]
    }

    // 記住選擇,換網路時才知道要回到哪個模式。
    DNSMode.remember(mode.id)
    DNSMode.clearStaleSettings(except: service)
    flushSystemCache()
    Log.write("已切到「\(mode.label)」· \(service)(由 \(resolution.via) 解出)")

    // 寫完之後回讀。讀不到就照實說 —— 設定其實已經下去了,只是這一刻確認不了。
    guard let id = DNSMode.modeID(of: service), let current = DNSMode.servers(of: service) else {
        return ["ok": false, "error": "已套用「\(mode.label)」,但讀不回設定確認"]
    }
    return ["ok": true, "mode": id, "service": service, "servers": current]
}

/// 解析路徑變了才寫 log。每分鐘都記一次會把檔案洗掉,但完全不記又看不出
/// 到底是哪一層在撐 —— 尤其開機那次,那是判斷病根在哪的唯一依據。
enum ResolutionTrail {
    private nonisolated(unsafe) static var lastVia: String?

    static func note(_ resolution: NetworkService.Resolution, service: String) {
        guard lastVia != resolution.via else { return }
        lastVia = resolution.via
        Log.write("網路服務由 \(resolution.via) 解出:\(service)")
    }
}

/// 主要網路服務換了之後,把使用者選的模式套到新的服務上。
func reapplySavedMode(reason: String) {
    let resolution = NetworkService.resolve()
    guard let service = resolution.name else {
        // 沒有網路時每分鐘都會走到這裡 —— 只在狀況剛發生時講一次。
        WarnOnce.fire("dns:noservice", "\(reason):解不出網路服務,先不動")
        return
    }
    WarnOnce.clear("dns:noservice")
    ResolutionTrail.note(resolution, service: service)

    // 殘留的清理不能綁在「有沒有記住的模式」上。舊版沒有記錄機制,留下的設定
    // 會一直躺在其他介面上 —— 插上網路線就莫名其妙切到一個沒人選過的模式。
    // 規則很簡單:任何時候只有主要服務該帶我們的設定。
    DNSMode.clearStaleSettings(except: service)

    guard let mode = DNSMode.saved() else { return }

    // 讀不到現況就什麼都別做。
    //
    // 這裡是整支程式最危險的一行。`modeID` 一旦變成 optional,
    // `modeID(of:) != mode.id` 在讀失敗時會是 true —— 於是「我不知道現在是什麼模式」
    // 被當成「模式不對,快修」,daemon 就在自己已經半殘的狀態下去重寫使用者的 DNS。
    // 不知道的時候,正確的動作是不動。
    guard let currentID = DNSMode.modeID(of: service) else {
        Log.write("\(reason):讀不到 \(service) 目前的 DNS 設定,不動它")
        return
    }
    guard currentID != mode.id else { return }

    // 自動套用比手動切換更需要保守 —— 使用者沒按任何東西,不能因此把他的網路弄斷。
    // 轉發器還沒起來就在這裡擋掉,寧可留在 DHCP 也不要無法上網。
    if let resolver = mode.servers.first, !resolverAlive(resolver) {
        Log.write("\(reason):「\(mode.label)」的 \(resolver) 在這個網路解不到,維持 \(service) 原設定")
        return
    }

    if let problem = DNSMode.write(mode, to: service) {
        Log.write("\(reason):套用到 \(service) 失敗 — \(problem)")
        return
    }
    DNSMode.clearStaleSettings(except: service)
    flushSystemCache()
    Log.write("\(reason):已把「\(mode.label)」套到 \(service)")
}
