// Network Switcher 特權助手
//
// 以 root 常駐(LaunchDaemon),透過 unix socket 接受選單列 App 的指令。
// 只認固定的幾個指令;參數一律過格式檢查才會碰到任何子行程(見 execute)。
//
// 這個檔案只有 socket 伺服器與啟動順序。DNS 模式的套用在 DNSApply.swift,
// 排程(每分鐘自檢、網路變化)在 Engine.swift,目前走哪個網路服務在 NetworkService.swift。

import Foundation

let socketPath = "/var/run/tw.haco.networkswitcher.sock"

// MARK: - 狀態

/// 選單每幾秒問一次,所以這條路徑上不准有慢的東西:網路服務只試一次(重試與自癒
/// 是自檢的事)、DNS 直接讀 SystemConfiguration、其餘全部走 Cached。
func status() -> [String: Any] {
    var out: [String: Any] = ["ok": true, "activity": Activity.current, "warp": WARP.displayState(),
                              "dnsHealthy": DNSHealth.healthy, "online": true, "vpn": CampusVPN.status()]
    out.merge(Relay.status()) { existing, _ in existing }

    // 沒有網路是正常狀態,不是助手壞掉。原本兩者都回 ok:false,選單於是在你拔掉
    // 網路線的時候顯示「助手連不上」—— 把人指到完全錯的方向去查。
    guard let service = NetworkService.current() else {
        out["online"] = false
        return out
    }
    out["service"] = service
    // 讀不到就回報壞掉,不要硬湊一個看起來正常的答案。
    // 舊版會把 run() 的錯誤字串當成 DNS 伺服器清單送上去,選單列於是顯示
    // 「目前:Error Domain=NSPOSIXErrorDomain Code=9 ...」—— 錯得很有自信。
    guard let current = DNSMode.servers(of: service) else {
        out["ok"] = false
        out["error"] = "讀不到 \(service) 的 DNS 設定"
        return out
    }
    let tailscale = Relay.tailscaleState()
    out["mode"] = DNSMode.modeID(servers: current)
    out["servers"] = current
    out["tailscale"] = tailscale.state
    out["tailscaleWarnings"] = tailscale.warnings
    return out
}

// MARK: - Socket 伺服器

/// 會改東西的指令一次一個。查詢不排這條隊 —— 切換模式要十幾秒,
/// 那段時間選單正是最需要知道「現在在做什麼」的時候。
let controlQueue = DispatchQueue(label: "tw.haco.networkswitcher.control")

func reply(_ fd: Int32, _ payload: [String: Any]) {
    guard var data = try? JSONSerialization.data(withJSONObject: payload) else { return }
    data.append(0x0A)
    data.withUnsafeBytes { raw in
        var sent = 0
        // 一次 write 不保證寫完;對方掛斷就放棄,那是它的事。
        while sent < raw.count {
            let n = write(fd, raw.baseAddress! + sent, raw.count - sent)
            if n < 0, errno == EINTR { continue }
            if n <= 0 { return }
            sent += n
        }
    }
}

/// 讀一行指令。讀到換行為止,上限 64 KB —— config-set 的酬載含 URL 與主機位址,
/// wg-import 帶整份 WireGuard 設定(base64 之後再大三分之一),一次 read() 不保證拿到全部。
/// 截斷之後指令仍然「格式正確」,只是值少了一截,錯得很安靜。
func readCommand(_ fd: Int32) -> String {
    var data = [UInt8]()
    var buf = [UInt8](repeating: 0, count: 8192)
    while data.count < 65536 {
        let n = read(fd, &buf, buf.count)
        if n <= 0 { break }
        data.append(contentsOf: buf[0..<n])
        if data.last == 0x0A { break }
    }
    return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
}

/// 只讀、不改任何東西的指令。nil = 不是查詢。
func query(_ command: String) -> [String: Any]? {
    switch command {
    case "status": status()
    case "config": Upstream.status()
    case "relay-list": Relay.classified()
    case "wg-list": WireGuard.list()
    default: nil
    }
}

func execute(_ command: String, _ argument: String?) -> [String: Any] {
    switch (command, argument) {
    case ("set", let id?):
        return Activity.during("正在切換 DNS") { apply(modeID: id) }
    case ("relay", let raw?):
        guard let target = RelayPolicy(rawValue: raw) else {
            return ["ok": false, "error": "不認識的跳板設定"]
        }
        var out = Activity.during("正在切換跳板") { Relay.setPolicy(target) }
        if out["ok"] as? Bool == true { out.merge(status()) { a, _ in a } }
        return out
    case ("relay-redetect", nil):
        return RelayAuto.redetect()
    case ("config-set", let payload?):
        return Upstream.apply(payload)
    case ("route-add", let cidr?):
        return Relay.addRoute(cidr)
    case ("route-del", let cidr?):
        return Relay.removeRoute(cidr)
    case ("watch-del", let host?):
        return Relay.removeWatch(host)
    case ("relay-add", let host?):
        return Relay.addWatch(host)
    case ("relay-probe", nil):
        let added = Bypass.evaluate(reason: "手動重測", force: true)
        var out = Relay.status()
        out["added"] = added
        return out
    case ("bypass-clear", nil):
        return Bypass.clearLearned()
    case ("warp", let state?) where state == "on" || state == "off":
        return WARP.setConnected(state == "on")
    case ("vpn-up", let payload?):
        return CampusVPN.connect(payload)
    case ("vpn-down", nil):
        return CampusVPN.disconnect()
    case ("wg-import", let payload?):
        return WireGuard.importConfig(payload)
    case ("wg-up", let slug?) where WireGuard.valid(slug):
        if let problem = WireGuard.up(slug) { return ["ok": false, "error": problem] }
        return WireGuard.list()
    case ("wg-down", let slug?) where WireGuard.valid(slug):
        WireGuard.down(slug)
        return WireGuard.list()
    case ("wg-delete", let slug?):
        return WireGuard.delete(slug)
    default:
        return ["ok": false, "error": "指令格式錯誤"]
    }
}

func serveClient(_ client: Int32) {
    defer { close(client) }

    // 連上來卻不說話、或不收回應的客戶端不能永遠佔著一條執行緒。
    var limit = timeval(tv_sec: 5, tv_usec: 0)
    setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))

    let parts = readCommand(client).split(separator: " ", maxSplits: 1).map(String.init)
    guard let command = parts.first else { return }
    let argument = parts.count == 2 ? parts[1] : nil

    if argument == nil, let answer = query(command) {
        reply(client, answer)
    } else {
        reply(client, controlQueue.sync { execute(command, argument) })
    }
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
    guard bound == 0, listen(fd, 32) == 0 else { exit(1) }

    // 只讓 admin 群組的使用者下指令。
    chmod(socketPath, 0o660)
    let adminGID: gid_t = getgrnam("admin")?.pointee.gr_gid ?? 80
    chown(socketPath, 0, adminGID)

    ensureLoopbackAlias()

    let clients = DispatchQueue(label: "tw.haco.networkswitcher.clients", qos: .userInitiated,
                                attributes: .concurrent)
    while true {
        let client = accept(fd, nil, nil)
        if client < 0 {
            // fd 用光之類的錯誤會立刻再發生一次,不歇一下就是一條燒滿 CPU 的迴圈。
            if errno != EINTR { usleep(100_000) }
            continue
        }
        clients.async { serveClient(client) }
    }
}

// MARK: - 啟動

surviveHangups()
Log.write("──── helper 啟動 ────")

// 升級路徑:記著的模式若是已經被移除的那兩個,先改記成 default,
// 否則 saved() 回 nil,模式跟隨會安靜地整段失效。
DNSMode.migrateRemovedMode()

// /etc/hosts 的釘選改由 helper 維護(它本來就是 root)。開機對一次:
// 使用者可能在別的地方改過,或升級後區塊還掛著舊名稱。
Upstream.reconcile()

// 換網路、插拔網路線、VPN 上下線都會觸發。要做哪些事、什麼順序,見 Engine.run。
DNSMode.startWatching { Engine.networkChanged() }

// 開機時網路通常還沒好,所以晚一點再對一次 —— 這也是開機後模式能回到位的關鍵。
DispatchQueue.global().asyncAfter(deadline: .now() + 8) {
    Engine.dns.submit { reapplySavedMode(reason: "啟動") }
}

// 定期自檢。兩件事都不能只靠 App:
//   · 壞掉的偵測 —— 上次就是選單列沒開、沒人呼叫 status(),它壞了十五小時沒被發現。
//   · 模式跟隨 —— 監看器只在主要服務換掉時觸發,同一個服務底下換了網路(換 Wi-Fi 基地台)
//     不會發出通知,得靠這裡補上。
Engine.startRoutine()

// 啟動工作丟背景,socket 立刻 bind。
//
// 順序寫反的代價是使用者直接看得到的:restoreSavedMode 在 auto 政策下可能要跑完整
// 偵測(兩次 curl 各上限 8 秒),必要時再啟動 sshuttle(等 pidfile 最多 15 秒)。
// serve() 排在它後面的話,這整段期間 socket 根本還沒建立 —— 選單列顯示
// 「助手連不上」、驗證腳本報「助手沒有回應」,而 helper 其實好好的,
// 只是還沒輪到它 bind。實測從啟動到 socket 出現差了 8 秒。
Engine.relay.submit { Relay.restoreSavedMode() }
// 跟跳板分開一條佇列:跳板的啟動可能要十幾秒,WireGuard 不該排在它後面等。
Engine.wireguard.submit { WireGuard.restore() }
CampusVPN.restore()
serve()
