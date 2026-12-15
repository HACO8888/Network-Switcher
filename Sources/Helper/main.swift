// Network Switcher 特權助手
//
// 以 root 常駐(LaunchDaemon),透過 unix socket 接受選單列 App 的指令。
// 只認四個固定模式,不接受任意參數 — 沒有指令注入面。
//
// 模式定義與套用在 DNSMode.swift,判斷目前走哪個網路服務在 NetworkService.swift。

import Foundation

let socketPath = "/var/run/tw.haco.networkswitcher.sock"

// MARK: - 撐不住就讓 launchd 換個環境重來
//
// 這支 daemon 開機時起得很早(實測在 configd 起來後一秒),曾經整整壞了十五小時:
// 解析網路服務的呼叫一直失敗,而 daemon 自己活得好好的,所以 KeepAlive 也不會重拉它。
// 有預設路由卻連續解不出服務,就是這個進程的執行環境壞了 —— 這種狀態靠自己修不回來,
// 直接退出讓 launchd 用乾淨的環境重啟,比繼續假裝正常有用。

enum SelfHeal {
    private static let threshold = 5
    private nonisolated(unsafe) static var consecutiveFailures = 0

    static func record(_ resolution: NetworkService.Resolution) {
        guard resolution.name == nil else {
            if consecutiveFailures > 0 {
                Log.write("網路服務恢復解析(先前連續失敗 \(consecutiveFailures) 次)")
            }
            consecutiveFailures = 0
            return
        }
        // 連一個帶位址的介面都沒有,就是真的沒網路 — 這是正常狀態,不該重啟。
        guard resolution.looksOnline else { return }

        consecutiveFailures += 1
        Log.write("有預設路由卻解不出網路服務(第 \(consecutiveFailures)/\(threshold) 次)")
        if consecutiveFailures >= threshold {
            Log.write("!! 執行環境判定為壞掉,主動退出讓 launchd 重啟")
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
    SelfHeal.record(resolution)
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
        Log.write("\(reason):解不出網路服務,先不動")
        return
    }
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

func status() -> [String: Any] {
    let resolution = NetworkService.resolve()
    SelfHeal.record(resolution)
    guard let service = resolution.name else {
        var out: [String: Any] = ["ok": false, "error": "找不到目前使用中的網路服務"]
        out.merge(Relay.status()) { existing, _ in existing }
        return out
    }
    // 讀不到就回報壞掉,不要硬湊一個看起來正常的答案。
    // 舊版會把 run() 的錯誤字串當成 DNS 伺服器清單送上去,選單列於是顯示
    // 「目前:Error Domain=NSPOSIXErrorDomain Code=9 ...」—— 錯得很有自信。
    guard let id = DNSMode.modeID(of: service), let current = DNSMode.servers(of: service) else {
        var out: [String: Any] = ["ok": false, "error": "讀不到 \(service) 的 DNS 設定"]
        out.merge(Relay.status()) { existing, _ in existing }
        return out
    }
    let tailscale = Relay.tailscaleState()
    var out: [String: Any] = [
        "ok": true, "mode": id, "service": service, "servers": current,
        "tailscale": tailscale.state, "tailscaleWarnings": tailscale.warnings,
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
        // config-set 的酬載含 URL 與主機位址,256 會被截斷 ——
        // 截斷之後指令仍然「格式正確」,只是值少了一截,錯得很安靜。
        //
        // wg-import 帶整份 WireGuard 設定(base64 之後再大三分之一),而一次 read()
        // 不保證拿到全部 —— 讀到換行為止,上限 64 KB。
        var data = [UInt8]()
        var buf = [UInt8](repeating: 0, count: 8192)
        while data.count < 65536 {
            let n = read(client, &buf, buf.count)
            if n <= 0 { break }
            data.append(contentsOf: buf[0..<n])
            if data.last == 0x0A { break }
        }
        let line = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = line.split(separator: " ", maxSplits: 1).map(String.init)

        switch parts.first {
        case "status":
            reply(client, status())
        case "set" where parts.count == 2:
            reply(client, apply(modeID: parts[1]))
        case "relay" where parts.count == 2:
            if let target = RelayPolicy(rawValue: parts[1]) {
                var out = Relay.setPolicy(target)
                if out["ok"] as? Bool == true { out.merge(status()) { a, _ in a } }
                reply(client, out)
            } else {
                reply(client, ["ok": false, "error": "不認識的跳板設定"])
            }
        case "config":
            reply(client, Upstream.status())
        case "config-set" where parts.count == 2:
            reply(client, Upstream.apply(parts[1]))
        case "relay-list":
            reply(client, Relay.classified())
        case "route-add" where parts.count == 2:
            reply(client, Relay.addRoute(parts[1]))
        case "route-del" where parts.count == 2:
            reply(client, Relay.removeRoute(parts[1]))
        case "watch-del" where parts.count == 2:
            reply(client, Relay.removeWatch(parts[1]))
        case "relay-add" where parts.count == 2:
            reply(client, Relay.addWatch(parts[1]))
        case "relay-probe":
            var out = Relay.status()
            out["added"] = Bypass.evaluate(reason: "手動重測", force: true)
            reply(client, out)
        case "wg-list":
            reply(client, WireGuard.list())
        case "wg-import" where parts.count == 2:
            reply(client, WireGuard.importConfig(parts[1]))
        case "wg-up" where parts.count == 2 && WireGuard.valid(parts[1]):
            if let problem = WireGuard.up(parts[1]) {
                reply(client, ["ok": false, "error": problem])
            } else {
                reply(client, WireGuard.list())
            }
        case "wg-down" where parts.count == 2 && WireGuard.valid(parts[1]):
            WireGuard.down(parts[1])
            reply(client, WireGuard.list())
        case "wg-delete" where parts.count == 2:
            reply(client, WireGuard.delete(parts[1]))
        default:
            reply(client, ["ok": false, "error": "指令格式錯誤"])
        }
        close(client)
    }
}

// MARK: - 啟動

Log.write("──── helper 啟動 ────")

// 升級路徑:記著的模式若是已經被移除的那兩個,先改記成 default,
// 否則 saved() 回 nil,模式跟隨會安靜地整段失效。
DNSMode.migrateRemovedMode()

// /etc/hosts 的釘選改由 helper 維護(它本來就是 root)。開機對一次:
// 使用者可能在別的地方改過,或升級後區塊還掛著舊名稱。
Upstream.reconcile()

// 換網路、插拔網路線、VPN 上下線都會觸發。稍等一下再動,
// 讓 DHCP 跑完、介面拿到位址,免得套用到一個還沒準備好的服務上。
DNSMode.startWatching {
    DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
        // WARP 連上/斷開本身就是網路變更 —— 快取裡的 WARP 狀態此刻必定過時。
        WARP.invalidateState()
        reapplySavedMode(reason: "網路變更")
        // 換網路是最需要重新判斷的時刻。不強制重測 —— 清單上已知的網路
        // 直接套用,才不會每次插拔網路線都先卡好幾秒的偵測。
        RelayAuto.evaluate(reason: "網路變更")
        // VPN 上下線也會走到這裡 —— 新建的 WireGuard 設定第一次連線前就該被排除,
        // 不然它的第一次握手會被包進 WARP。
        WARP.reconcile(reason: "網路變更")
        // 換網路 = 換一份判斷(依實體網路記)。WARP 開關也算 —— 候選路不同。
        Bypass.evaluate(reason: "網路變更")
    }
}

// 開機時網路通常還沒好,所以晚一點再對一次 —— 這也是開機後模式能回到位的關鍵。
DispatchQueue.global().asyncAfter(deadline: .now() + 8) {
    reapplySavedMode(reason: "啟動")
}

// 定期自檢。兩件事都不能只靠 App:
//   · 壞掉的偵測 —— 上次就是選單列沒開、沒人呼叫 status(),它壞了十五小時沒被發現。
//   · 模式跟隨 —— 監看器只在主要服務換掉時觸發,同一個服務底下換了網路(換 Wi-Fi 基地台)
//     不會發出通知,得靠這裡補上。
// 模式已經正確時只讀設定、不發查詢,所以這個迴圈很便宜。
Thread.detachNewThread {
    while true {
        Thread.sleep(forTimeInterval: 60)
        SelfHeal.record(NetworkService.resolve())
        reapplySavedMode(reason: "定期自檢")
        // 跳板開著且網路沒換的話這裡什麼都不做 —— 偵測必須停掉跳板才準,
        // 每分鐘停一次等於每分鐘砍斷一次所有經跳板的連線。
        RelayAuto.evaluate(reason: "定期自檢")
        Relay.supervise()
        // 跳板在跑卻沒導走流量 —— 那是 pf 被別人蓋掉了,不是它死了,
        // 所以 supervise() 看不出來(行程還在)。
        RelayAuto.repairRedirectIfBroken()
        // WARP 排除清單每分鐘對一次。沒有差異時只讀不寫,不會打擾 WARP。
        WARP.reconcile(reason: "定期自檢")
        // helper 管理的 WireGuard:掉了重開;路由重疊時重新挑活著的那條 ——
        // Tailscale 或 WARP 一變,哪條活著就可能跟著變。
        WireGuard.supervise()
        // 逐目標自動繞道:被動偵測每分鐘處理一批候選,主動量測每十分鐘一輪。
        Bypass.tick()
    }
}

// 從已知狀態開始,不要繼承任何東西。
//
// helper 換名稱、當掉、或被 launchctl bootout 的時候,sshuttle 是獨立行程,
// 不會跟著結束 —— 而它的 pidfile 若一併被刪掉(升級腳本就會),新 helper
// 連「有東西在跑」都看不出來,更管不到它。
//
// 那個孤兒的 pf 規則還在重導流量,於是自動判斷會量到「這個網路沒有擋」
// (因為探測封包被孤兒導走了),把跳板關掉 —— 介面顯示「全部直連」,
// 實際上有一個沒人管的行程在導你的流量。這是實際踩到的,不是假想。
// 啟動工作丟背景,socket 立刻 bind。
//
// 順序寫反的代價是使用者直接看得到的:restoreSavedMode 在 auto 政策下會跑完整
// 偵測(兩次 curl 各上限 8 秒),必要時再啟動 sshuttle(等 pidfile 最多 15 秒)。
// serve() 排在它後面的話,這整段期間 socket 根本還沒建立 —— 選單列顯示
// 「助手連不上」、驗證腳本報「助手沒有回應」,而 helper 其實好好的,
// 只是還沒輪到它 bind。實測從啟動到 socket 出現差了 8 秒。
DispatchQueue.global().async {
    Relay.stop()
    Relay.restoreSavedMode()
}
// 跟跳板分開一條佇列:跳板的啟動在 auto 政策下要跑完整偵測(十幾秒),
// WireGuard 不該排在它後面等。
DispatchQueue.global().async {
    WireGuard.restore()
}
serve()
