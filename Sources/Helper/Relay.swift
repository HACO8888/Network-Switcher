// 跳板 — 用 sshuttle 把選定的目的地透明重導到自己的伺服器。
//
// 校網對已知 DNS/VPN 基礎設施同時做 SNI 黑名單與 IP 黑名單,
// 但 22 埠沒擋,所以 SSH 隧道兩層都繞得過。
//
// 三種模式:
//   off    全部直連
//   smart  只有路由表上的目的地走跳板(預設)
//   all    所有 TCP 走跳板
//
// 路由表由三個來源組成:種子清單、使用者手動加入、探測器自動學到的。

import Foundation

/// 跳板實際在做什麼。
enum RelayMode: String, CaseIterable {
    case off, smart, all
}

/// 使用者要的是什麼。`auto` 不是一種模式,是「由 helper 判斷該用 off 還是 smart」。
///
/// 兩層分開才講得清楚:選單要顯示「自動(目前智慧)」,而不是把
/// 使用者的選擇跟當下的結果混成同一個值 —— 混在一起的話,
/// 自動判斷把跳板關掉時,看起來就像使用者自己關的。
enum RelayPolicy: String, CaseIterable {
    case auto, off, smart, all

    /// 非 auto 的政策直接對應到一個模式。
    var fixedMode: RelayMode? { RelayMode(rawValue: rawValue) }
}

enum Relay {
    static let stateDir = "/Library/Application Support/Network Switcher"
    static let routesPath = "\(stateDir)/relay-routes.txt"
    static let watchPath = "\(stateDir)/relay-watch.txt"
    static let modePath = "\(stateDir)/relay-mode.txt"
    static let policyPath = "\(stateDir)/relay-policy.txt"
    static let networksPath = "\(stateDir)/relay-networks.txt"
    static let configPath = "\(stateDir)/relay.conf"
    static let pidPath = "/var/run/networkswitcher-sshuttle.pid"
    static let logPath = "/var/log/networkswitcher-relay.log"

    /// 已知被擋的範圍。Tailscale 控制平面固定在這一段,
    /// 只要導這一段,登入就會成功 — 資料平面走原生 UDP,校網沒擋。
    ///
    /// 被擋的不只校網:家用線路(192.168.1.x)一樣會 reset,
    /// `read tcp ...->192.200.0.111:443: read: connection reset by peer`。
    /// 開了跳板同一台機器立刻登入成功,所以這兩段是常態需要,不是校內限定。
    ///
    /// 199.165.136.0/24 是 Tailscale 的 logging 端點(log.tailscale.com
    /// 解到 199.165.136.100)。它擋住不會讓登入失敗,但客戶端會一直重試。
    static let seedRoutes = ["192.200.0.0/24", "199.165.136.0/24"]
    static let seedWatch = [
        "controlplane.tailscale.com",
        "login.tailscale.com",
        "api.tailscale.com",
        "log.tailscale.com",
    ]

    /// `all` 模式送 0/0 給 sshuttle,這些網段必須排除。
    ///
    /// 跳板主機在公網上,連不到你的區網或 tailnet。全導進去的症狀很難認:
    /// sshuttle 是本機 proxy,TCP 會**立刻**握手成功,要送資料時才發現對端
    /// 不可達 —— 看起來就是「連上了但卡住」,而不是「連不上」。
    ///
    /// 100.64/10 是 Tailscale 的 CGNAT 段,不排除的話 tailnet 內部通訊全斷。
    /// 注意 Tailscale 控制平面在 192.200.0.0/24(公網,不是 192.168/16),
    /// 所以排除私有網段不影響登入 —— 它照樣走跳板。
    static let bypassSubnets = [
        "127.0.0.0/8",          // loopback
        "10.0.0.0/8",           // RFC1918
        "172.16.0.0/12",        // RFC1918
        "192.168.0.0/16",       // RFC1918
        "100.64.0.0/10",        // CGNAT — Tailscale 就住這裡
        "169.254.0.0/16",       // link-local
        "224.0.0.0/4",          // multicast
        "255.255.255.255/32",   // broadcast
    ]

    // MARK: - DERP
    //
    // 控制平面通了不代表 Tailscale 能用。資料平面的中繼(DERP)走 TCP 443
    // 連 derpNN?.tailscale.com,同樣被 SNI 過濾切斷 —— 實測香港與東京都是
    // `read: connection reset by peer`,而同一個 IP 換成別的 SNI 就連得到,
    // 所以擋的是名字不是位址。
    //
    // 這些節點散在 28 個區域、47 個不相鄰的 /24,沒辦法用一兩條種子涵蓋。
    // 所以直接跟 tailscale 要它自己的 derp-map。

    static var sshuttlePath: String? { Tools.path("sshuttle.py") }

    static var tailscalePath: String? {
        ["/usr/local/bin/tailscale", "/Applications/Tailscale.app/Contents/MacOS/Tailscale"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// derp-map 上所有節點的 IPv4,轉成 /32。
    ///
    /// 收全部而不是只收「目前用到的區域」:peer 換國家就會換 region,
    /// 只收現在用到的會在對方移動時安靜失效 —— 症狀是某一台突然連不上,
    /// 而其他台都好,最難查的那種。88 條 /32 對 pf 來說微不足道。
    static func derpRoutes() -> [String] {
        guard let ts = tailscalePath else { return [] }
        let result = runAsUser(ts, ["debug", "derp-map"])
        guard result.status == 0,
              let data = result.out.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let regions = root["Regions"] as? [String: Any]
        else { return [] }

        var found: Set<String> = []
        for (_, value) in regions {
            guard let region = value as? [String: Any],
                  let nodes = region["Nodes"] as? [[String: Any]] else { continue }
            for node in nodes {
                guard let ip = node["IPv4"] as? String,
                      ip.range(of: #"^\d+\.\d+\.\d+\.\d+$"#, options: .regularExpression) != nil
                else { continue }
                found.insert("\(ip)/32")
            }
        }
        return found.sorted()
    }

    static let derpCachePath = "\(stateDir)/derp-nodes.txt"

    /// derp-map 上所有節點的位址(IPv4 與 IPv6),給 WARP 排除清單用。
    ///
    /// 為什麼要排除 DERP:WARP 對**綁實體介面**、目的地又不在排除清單上的連線,
    /// 是在 socket 層直接拒絕的(2026-12-15 實測 `connect ... Connection refused`,1 ms)——
    /// 連封包都還沒產生,sshuttle 的 pf 重導根本接不到。tailscaled 連 DERP 正是綁實體介面,
    /// 所以 WARP 開著時「開跳板」救不了 DERP,唯一的路是排除它、讓它直連。
    ///
    /// 讀不到 derp-map(Tailscale 沒開、CLI 卡住)時回傳上一次存下的清單。
    /// 回空的話,WARP 調和會把「這輪沒看到」當成「不再需要」而把排除整批刪掉 ——
    /// 偏偏 Tailscale 剛重開、最需要 DERP 的那一刻 derp-map 最常讀不到。
    static func derpAddresses() -> [String] {
        if let ts = tailscalePath {
            let result = runAsUser(ts, ["debug", "derp-map"], timeout: 15)
            if result.status == 0, let fresh = parseDERPAddresses(result.out), !fresh.isEmpty {
                let text = fresh.joined(separator: "\n") + "\n"
                if (try? String(contentsOfFile: derpCachePath, encoding: .utf8)) != text {
                    try? FileManager.default.createDirectory(atPath: stateDir, withIntermediateDirectories: true)
                    try? text.write(toFile: derpCachePath, atomically: true, encoding: .utf8)
                }
                return fresh
            }
        }
        let cached = (try? String(contentsOfFile: derpCachePath, encoding: .utf8)) ?? ""
        return cached.split(separator: "\n").map(String.init).filter { Prefix($0) != nil }
    }

    /// nil = 不是 derp-map 的 JSON。抽出來給測試釘住。
    static func parseDERPAddresses(_ json: String) -> [String]? {
        guard let data = json.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let regions = root["Regions"] as? [String: Any]
        else { return nil }
        var found: Set<String> = []
        for (_, value) in regions {
            guard let region = value as? [String: Any],
                  let nodes = region["Nodes"] as? [[String: Any]] else { continue }
            for node in nodes {
                for key in ["IPv4", "IPv6"] {
                    if let ip = node[key] as? String, let p = Prefix(ip) {
                        found.insert(p.normalized)
                    }
                }
            }
        }
        return found.sorted()
    }

    /// Tailscale 現在好不好 — 選單靠這個顯示,不必使用者自己去開 Tailscale 看。
    ///
    /// `Health` 是 Tailscale 自己的健康警告清單。控制平面或 DERP 被擋時
    /// 這裡會有東西,而 BackendState 仍然是 Running —— 兩個都要看。
    ///
    /// 有快取。選單每十秒問一次 status,而 status 是在單執行緒的 socket 迴圈裡
    /// 處理的 —— 每次都真的去跑一次 `tailscale status --json`,等於把整支 helper
    /// 的回應能力押在一個外部指令的反應速度上。標籤慢三十秒沒有人會發現。
    private static let tailscaleCache = Cached(ttl: 20) { readTailscaleState() }

    static func tailscaleState() -> (state: String, warnings: Int) { tailscaleCache.get() }

    private static func readTailscaleState() -> (state: String, warnings: Int) {
        guard let ts = tailscalePath else { return ("absent", 0) }
        let result = runAsUser(ts, ["status", "--json"], timeout: 8)
        guard result.status == 0,
              let data = result.out.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return ("unknown", 0) }
        return (root["BackendState"] as? String ?? "unknown",
                (root["Health"] as? [Any])?.count ?? 0)
    }

    /// 把 DERP 節點併進路由表。回傳這次新增了幾條。
    ///
    /// 有先後關係:derp-map 要跟控制平面拿,而控制平面本身得先通。
    /// 所以第一次是「種子讓控制平面通 → 下一輪才補得到 DERP」,
    /// 不是一次到位 —— 這也是為什麼跳板起來之後要再呼叫一次。
    @discardableResult
    static func refreshDERPRoutes() -> Int {
        let derp = derpRoutes()
        guard !derp.isEmpty else { return 0 }
        var current = Set(staticRoutes())
        let before = current.count
        current.formUnion(derp)
        guard current.count != before else { return 0 }
        writeList(routesPath, current.sorted())
        Log.write("跳板:DERP 路由 +\(current.count - before) 條(共 \(derp.count) 個節點)")
        return current.count - before
    }

    // MARK: - 設定

    /// relay.conf:安裝時寫入,格式 key=value。
    static func config() -> [String: String] {
        guard let text = try? String(contentsOfFile: configPath, encoding: .utf8) else { return [:] }
        var out: [String: String] = [:]
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1).map {
                $0.trimmingCharacters(in: .whitespaces)
            }
            if parts.count == 2, !parts[0].hasPrefix("#") { out[parts[0]] = parts[1] }
        }
        return out
    }

    /// 沒設定就是空字串,不給預設值 —— 塞一個猜的位址進去,失敗訊息會變成
    /// 「連不上某台你沒聽過的主機」,而真正的問題是 relay.conf 還沒產生。
    static var sshTarget: String { splitTarget(config()["host"] ?? "").target }

    /// `root@1.2.3.4:2222` → (`root@1.2.3.4`, 2222)。沒寫埠就是 nil(用 ssh 的預設)。
    ///
    /// 埠一律經由 sshOptions 的 `-p` 帶出去,sshTarget 不含埠 —— 它會直接當成 ssh 的參數,
    /// 而 ssh 不認得 `主機:埠` 這種寫法。
    static func splitTarget(_ raw: String) -> (target: String, port: Int?) {
        let text = raw.trimmingCharacters(in: .whitespaces)
        guard let colon = text.lastIndex(of: ":"), text.filter({ $0 == ":" }).count == 1,
              let port = Int(text[text.index(after: colon)...]), (1...65535).contains(port)
        else { return (text, nil) }
        return (String(text[..<colon]), port)
    }
    static var sshKey: String? { config()["key"] }
    /// 跳板主機自己的位址必須排除,否則 SSH 連線會被自己導進去。
    static var relayHostIP: String {
        sshTarget.split(separator: "@").last.map(String.init) ?? ""
    }

    // MARK: - 清單讀寫

    /// 種子與檔案內容取聯集。
    ///
    /// 原本是「檔案有內容就完全不看種子」。那讓種子只對全新安裝有效:
    /// 這裡新增一段已知被擋的網段,已經跑過一次的機器永遠讀不到它 ——
    /// 而那些正是最需要它的機器。症狀是改完程式、裝好了,行為卻沒變。
    ///
    /// 代價是使用者手動刪掉的種子會被加回來。可以接受:種子代表
    /// 「已知被擋的基礎設施」,不是使用者偏好。要停用整個跳板有 off 模式。
    private static func readList(_ path: String, seed: [String]) -> [String] {
        let text = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
        let items = text.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
        var merged = seed
        for item in items where !merged.contains(item) { merged.append(item) }
        return merged
    }

    private static func writeList(_ path: String, _ items: [String]) {
        try? FileManager.default.createDirectory(
            atPath: stateDir, withIntermediateDirectories: true)
        try? items.joined(separator: "\n").appending("\n").write(
            toFile: path, atomically: true, encoding: .utf8)
    }

    /// 種子、DERP、手動加的 —— 也就是會寫回 relay-routes.txt 的那份。
    ///
    /// 改清單的地方(加路由、補 DERP、探測)一定要用這個,不能用 routes():
    /// routes() 併了自動繞道的路由,拿它去寫檔的話,自動學到的位址會被寫成「手動」,
    /// 從此不受期限與重測管理,也不再標示「自動」—— 一次寫入就永久化一個可能是誤判的結果。
    static func staticRoutes() -> [String] { readList(routesPath, seed: seedRoutes) }

    /// sshuttle 實際導的:固定的加上自動繞道判定要繞的。
    static func routes() -> [String] {
        var merged = staticRoutes()
        for r in Bypass.relayRoutes() where !merged.contains(r) { merged.append(r) }
        return merged
    }
    static func watchList() -> [String] { readList(watchPath, seed: seedWatch) }

    static func mode() -> RelayMode {
        guard let raw = try? String(contentsOfFile: modePath, encoding: .utf8),
              let m = RelayMode(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines))
        else { return .off }
        return m
    }

    /// 預設是 auto:第一次安裝的人不必知道跳板是什麼就會得到正確行為。
    static func policy() -> RelayPolicy {
        guard let raw = try? String(contentsOfFile: policyPath, encoding: .utf8),
              let p = RelayPolicy(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines))
        else { return .auto }
        return p
    }

    static func setPolicy(_ p: RelayPolicy) -> [String: Any] {
        writeList(policyPath, [p.rawValue])
        if let fixed = p.fixedMode {
            return set(fixed)
        }
        // auto 的重新判斷要量好幾秒。丟到背景做,先把當下狀態回給使用者;
        // 進行中的事由 status 的 activity 帶出來,選單會顯示。
        DispatchQueue.global().async {
            RelayAuto.evaluate(reason: "使用者切到自動", forceProbe: true)
        }
        return status()
    }

    // MARK: - sshuttle 生命週期

    /// 正在跑的 sshuttle。**要確認那個 PID 真的是 sshuttle**,不能只看它活著:
    /// PID 會被回收。它當掉之後號碼被別人拿走的話,只看 `kill(pid, 0)` 會以為跳板還在 ——
    /// 而下一次 stop() 會以 root 身分把那個無關的行程砍掉。
    static var runningPID: Int32? {
        guard let raw = try? String(contentsOfFile: pidPath, encoding: .utf8),
              let pid = Int32(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              pid > 1, kill(pid, 0) == 0, commandLine(of: pid)?.contains("sshuttle") == true
        else { return nil }
        return pid
    }

    /// 直接問核心,不 fork `ps` —— 這條在 status 的路徑上。
    static func commandLine(of pid: Int32) -> String? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return nil }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size > 4 else { return nil }
        // 前四個位元組是 argc,後面是用 NUL 分隔的執行檔路徑與參數(再後面是環境變數)。
        let argc = buf.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
        let parts = buf[4..<size].split(separator: 0).prefix(argc + 1)
        return parts.map { String(decoding: $0, as: UTF8.self) }.joined(separator: " ")
    }

    private static func terminate(_ pid: Int32) {
        kill(pid, SIGTERM)
        for _ in 0..<25 {                       // 最多等 5 秒讓它自己還原 pf
            usleep(200_000)
            if kill(pid, 0) != 0 { return }
        }
        kill(pid, SIGKILL)
    }

    /// sshuttle 把規則放在名為 `sshuttle-<重導埠>` 的 pf anchor 裡。
    private static func liveAnchors() -> [String] {
        run("/sbin/pfctl", ["-s", "Anchors"]).out
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.range(of: #"^sshuttle6?-\d+$"#, options: .regularExpression) != nil }
    }

    /// 所有會動到 sshuttle 行程的路徑共用這一把。
    ///
    /// 動它的地方有五個:自動判斷、看門狗、探測、加路由、使用者切設定 ——
    /// 分別跑在自檢執行緒、網路變化回呼與 socket 執行緒上。沒有序列化的話
    /// 兩邊可能同時 start(),於是兩個 sshuttle 搶同一個 pidfile:
    /// 收得掉的只有其中一個,另一個變成沒人管的孤兒,還留著 pf anchor 繼續重導。
    ///
    /// 用可重入鎖 —— RelayAuto 會在持有它的狀態下呼叫 start()/stop()。
    static let processGate = NSRecursiveLock()

    /// sshuttle 的特權子行程。主行程收掉之後它會活下來,而 pf 規則是它寫的 ——
    /// 留著就是一個沒人管、卻還在重導流量的行程。
    ///
    /// 比對條件同時要求 sshuttle 的執行檔路徑與 `--firewall`,不是只認 "sshuttle"
    /// 這個字:任何命令列剛好提到它的無關行程都會被誤殺(終端機裡打過的指令、
    /// 這支程式自己的 log 檢視器都中招過)。
    /// 舊版直接跑 Homebrew 的那份,升級之後可能還有它留下的行程要收。
    private static let sshuttleLocations = ["\(Tools.dir)/sshuttle.py", "/opt/homebrew/bin/sshuttle", "/usr/local/bin/sshuttle"]

    private static func firewallChildren() -> [Int32] {
        return run("/bin/ps", ["-ax", "-o", "pid=,command="]).out
            .split(separator: "\n")
            .filter { line in Self.sshuttleLocations.contains { line.contains($0) } && line.contains("--firewall") }
            .compactMap { Int32($0.trimmingCharacters(in: .whitespaces)
                .split(separator: " ").first ?? "") }
    }

    static func stop() {
        processGate.lock()
        defer { processGate.unlock() }
        // 先取消監看再收 —— 自己收掉的不是「意外中斷」,不能觸發重開。
        exitWatch?.cancel()
        exitWatch = nil
        try? FileManager.default.removeItem(atPath: originPath)
        if let pid = runningPID { terminate(pid) }
        try? FileManager.default.removeItem(atPath: pidPath)
        for pid in firewallChildren() { terminate(pid) }
        writeList(modePath, [RelayMode.off.rawValue])

        // 硬砍或當掉時 anchor 會留下,繼續重導到一個沒人接的埠 —— 看起來像
        // 「關掉了但行為還在」。所以依 anchor 反查真正佔用重導埠的行程收乾淨。
        //
        // 不用 `pkill -f sshuttle`:任何命令列剛好含這個字的無關行程都會被誤殺。
        //
        // 空的 anchor 移除不掉、只會越積越多(見 docs/internals.md「pf anchor 會累積」),
        // 所以聽埠的行程只查**一次**、清過的不再清。原本每個 anchor 各跑一次 lsof,
        // 十幾個加起來要好幾秒,機器忙的時候四十秒 —— 而開跳板前後會收好幾次。
        let anchors = liveAnchors().filter { !flushedAnchors.contains($0) }
        guard !anchors.isEmpty else { return }
        let listeners = parseListeners(run("/usr/sbin/lsof", ["-nP", "-iTCP", "-sTCP:LISTEN", "-Fpn"], timeout: 15).out)
        for anchor in anchors {
            if let port = anchor.split(separator: "-").last.flatMap({ Int($0) }) {
                for pid in listeners[port] ?? [] { terminate(pid) }
            }
            if run("/sbin/pfctl", ["-a", anchor, "-F", "all"]).status == 0 { flushedAnchors.insert(anchor) }
        }
    }

    /// 已經清空的 anchor。開新的跳板時整份作廢 —— 新的 sshuttle 可能重用同一個埠。
    /// 只在 processGate 裡面動它。
    private nonisolated(unsafe) static var flushedAnchors: Set<String> = []

    /// `lsof -Fpn` 的輸出:`p<pid>` 一行,之後每個 socket 一行 `n<位址>:<埠>`。
    static func parseListeners(_ output: String) -> [Int: [Int32]] {
        var out: [Int: [Int32]] = [:]
        var pid: Int32 = 0
        for line in output.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("p") { pid = Int32(line.dropFirst()) ?? 0 }
            else if line.hasPrefix("n"), pid > 1, let port = line.split(separator: ":").last.flatMap({ Int($0) }),
                    out[port]?.contains(pid) != true { out[port, default: []].append(pid) }
        }
        return out
    }

    // MARK: - 真的有在導嗎

    /// 直接問「連線有沒有進到跳板」。nil = 判斷不出來。
    ///
    /// 開一條連線到一定會被導的位址,再看系統的連線表:被導走的話,會有另一端出現在
    /// 127.0.0.1(sshuttle 收下的那一頭),對方正好是我們這條連線的位址與埠。
    ///
    /// 不看「被擋的網站通不通」:網路根本沒擋的時候直連也會通,於是重導壞了也量不出來 ——
    /// 2026-12-23 就是這樣,跳板「開著」、面板也這麼說,流量其實全部直連。
    static func intercepting() -> Bool? {
        guard runningPID != nil else { return nil }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(443).bigEndian
        // 種子路由裡的位址。不必真的有人在聽:被導的話,握手是本機的 sshuttle 完成的。
        guard inet_pton(AF_INET, "192.200.0.111", &addr.sin_addr) == 1,
              fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { return nil }
        let size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let started = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, size) }
        }
        // 沒有網路(ENETUNREACH 之類)是「不知道」,不是「沒在導」。
        guard started == 0 || errno == EINPROGRESS else { return nil }
        var p = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        _ = poll(&p, 1, 3000)

        var mine = sockaddr_in()
        var length = size
        let named = withUnsafeMutablePointer(to: &mine) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        guard named == 0, mine.sin_port != 0 else { return nil }
        var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &mine.sin_addr, &text, socklen_t(text.count)) != nil else { return nil }
        let table = run("/usr/sbin/netstat", ["-anp", "tcp"], timeout: 10)
        guard table.status == 0 else { return nil }
        return isIntercepted(table.out, source: "\(String(cString: text)).\(UInt16(bigEndian: mine.sin_port))")
    }

    /// `tcp4  0  0  127.0.0.1.12300  192.168.1.5.54321  ESTABLISHED`
    static func isIntercepted(_ netstat: String, source: String) -> Bool {
        netstat.split(whereSeparator: \.isNewline).contains { line in
            let c = line.split(separator: " ", omittingEmptySubsequences: true)
            return c.count >= 5 && c[3].hasPrefix("127.0.0.1.") && c[4] == source
        }
    }

    /// 每次連跳板主機都用這組選項(sshuttle 自己的 ssh、開跳板前的試連、遠端量測)。
    ///
    /// ServerAlive 15×3:斷線最慢 45 秒會被發現。更短的話 Wi-Fi 稍微卡一下就把整條跳板收掉;
    /// 換網路這種「一定斷了」的情況不靠它,見 dropIfStranded。
    static var sshOptions: [String] {
        var o = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=8", "-o", "StrictHostKeyChecking=accept-new",
                 "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=3"]
        // 全部共用一條連線:開跳板前的試連、sshuttle、遠端量測。
        //
        // 不共用的話每開一次就是兩條新連線,量測再一條。主機常有連線次數限制(我們自己的
        // server/harden.sh 就設了 `ufw limit 22/tcp`:30 秒六次),換網路時連試幾次就會被擋,
        // 看起來是 `Connection refused` 或「broken pipe」。2026-12-13 起的十天被自家主機擋了 492 次。
        if prepareSocketDir() {
            o += ["-o", "ControlMaster=auto", "-o", "ControlPath=\(socketDir)/%C", "-o", "ControlPersist=120"]
        }
        if let port = splitTarget(config()["host"] ?? "").port { o += ["-p", String(port)] }
        if let key = sshKey, !key.isEmpty { o += ["-i", key] }
        return o
    }

    private static let socketDir = "/var/run/networkswitcher-ssh"

    /// 拿得到這個 socket 就能用這條連線在跳板主機上執行指令,所以目錄只能有 root 進得去。
    private static func prepareSocketDir() -> Bool {
        try? FileManager.default.createDirectory(atPath: socketDir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        return chmod(socketDir, 0o700) == 0 && chown(socketDir, 0, 0) == 0
    }

    /// 共用連線是從哪個本機位址連出去的(空字串 = 不知道)。
    private static let sharedOrigin = Locked("")

    /// 收掉共用的那條。網路換了之後它是死的,而後來的人會乖乖排在它後面等到逾時。
    private static func closeShared() {
        guard !sshTarget.isEmpty else { return }
        run("/usr/bin/ssh", ["-O", "exit"] + sshOptions + [sshTarget], timeout: 5)
        sharedOrigin.value = ""
    }

    /// 開跳板前試連一次。失敗就收掉共用連線、從頭連,再試一次 ——
    /// 睡醒之後那條多半已經斷了,只是還沒有人發現。
    private static func tryRelayHost() -> (status: Int32, out: String) {
        let first = run("/usr/bin/ssh", sshOptions + [sshTarget, "true"], timeout: 12)
        if first.status == 0 {
            if sharedOrigin.value.isEmpty { sharedOrigin.value = currentAddress() }
            return first
        }
        closeShared()
        let second = run("/usr/bin/ssh", sshOptions + [sshTarget, "true"], timeout: 20)
        if second.status == 0 { sharedOrigin.value = currentAddress() }
        return second
    }

    @discardableResult
    static func start(_ target: RelayMode) -> String? {
        guard target != .off else { stop(); return nil }
        processGate.lock()
        defer { processGate.unlock() }
        return Activity.during("正在開跳板") {
            let problem = launch(target)
            lastProblem.value = problem ?? ""
            if problem == nil { WarnOnce.retain(prefix: "relay:start:", keys: []) }
            return problem
        }
    }

    /// 上一次開跳板失敗的原因(空字串 = 沒有失敗),給選單說明「為什麼沒開」。
    private static let lastProblem = Locked("")

    /// 呼叫端已經拿著 processGate。
    private static func launch(_ target: RelayMode, retrying: Bool = false) -> String? {
        guard !sshTarget.isEmpty else {
            return "還沒設定跳板主機 —— 填好 config.sh 再跑一次 sudo ./install.sh"
        }
        let subnets = target == .all ? ["0/0"] : routes()
        guard !subnets.isEmpty else { return "路由表是空的,沒有東西需要跳板" }

        guard let sshuttle = sshuttlePath
        else { return Tools.missing("sshuttle", "sshuttle") }

        // 先單獨試一次 SSH。
        //
        // sshuttle 會 daemonize,ssh 的錯誤跟著子行程的 stderr 一起消失 ——
        // 失敗時 run() 拿回來的是**空字串**,log 只會寫「sshuttle 沒有起來:」
        // 後面什麼都沒有。實際踩到的例子:跳板主機重建之後 host key 換了,
        // `StrictHostKeyChecking=accept-new` 正確地拒絕連線,但那句
        // `Host key verification failed` 從來沒有出現在任何地方。
        //
        // **要在 stop() 之前試。** 原本是先收掉舊的再試連,於是重開的空窗多了整個
        // SSH 握手的時間;更糟的是連不上時,一條本來好好的跳板已經被自己拆了。
        let probe = tryRelayHost()
        if probe.status != 0 {
            let why = probe.out.split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && !$0.hasPrefix("Warning: Permanently added") }
                .last ?? "沒有錯誤訊息"
            return "連不上跳板主機 \(sshTarget):\(why)"
        }

        stop()

        var args = ["-r", sshTarget]
        args += subnets
        args += ["-e", (["ssh"] + sshOptions).joined(separator: " ")]
        args += ["-x", relayHostIP]
        // smart 模式的路由是明訂的,使用者要導什麼是他的事,不代為排除。
        if target == .all {
            for net in bypassSubnets + CampusVPN.reservedNetworks() { args += ["-x", net] }
        }
        args += ["--daemon", "--pidfile", pidPath]

        let result = run(sshuttle, args, timeout: 60)

        // 等 pidfile 出現,不要用固定秒數。路由多的時候(補完 DERP 大約 95 條)
        // 它要建 SSH 連線再逐條寫 pf 規則,原本寫死的 2.5 秒會在還沒好的時候
        // 判定失敗 —— 而 sshuttle 其實正常起來了,於是狀態變成「回報開不起來,
        // 但背景真的有一個在跑」,下一輪還會再開一個。
        for _ in 0..<60 {
            if let pid = runningPID {
                // 起來了就把實際模式寫進狀態檔。
                //
                // 少了這行,自動判斷開的跳板不會被記錄 —— 因為只有 set() 會寫,
                // 而 RelayAuto 走的是 start()。症狀是 status() 回報
                // `mode: off` 但 `running: true`,介面顯示「全部直連」
                // 而跳板其實開著,兩邊各說各話。
                writeList(modePath, [target.rawValue])
                flushedAnchors.removeAll()
                rememberOrigin()
                watchExit(of: pid)
                return confirmOrRepair(target, retrying: retrying)
            }
            usleep(250_000)
        }
        let said = result.out.trimmingCharacters(in: .whitespacesAndNewlines)
        return "sshuttle 沒有起來:\(said.isEmpty ? syslogReason() : said)"
    }

    /// 開不起來時寫 log。同一個原因只在第一次講,之後每半小時提醒一次 ——
    /// 現在失敗會連試好幾次,每次都寫的話同一句話會洗掉別的紀錄。
    static func reportStartFailure(_ context: String, _ problem: String) {
        WarnOnce.fire("relay:start:\(problem)", "!! \(context) — \(problem)", every: 30)
    }

    /// `--daemon` 會讓 sshuttle 把所有訊息改送 syslog(經 `logger`),所以它死在背景時
    /// stdout 一個字都沒有。2026-12-12 到 12-23 有 9 次「沒有起來:」後面是空的,
    /// 事後完全查不出原因 —— 失敗的當下去系統 log 把它撈回來。
    private static func syslogReason() -> String {
        let r = run("/usr/bin/log", ["show", "--last", "1m", "--style", "compact",
                                     "--predicate", "process == \"logger\""], timeout: 15)
        return pickReason(r.out) ?? "沒有錯誤訊息(系統 log 裡也沒有)"
    }

    /// 優先挑看起來像死因的那一行;`closed channel` 是正常關連線的雜訊。
    static func pickReason(_ log: String) -> String? {
        let lines = log.split(whereSeparator: \.isNewline).compactMap { line -> String? in
            guard line.contains("logger["), let r = line.range(of: "] ") else { return nil }
            let text = line[r.upperBound...].trimmingCharacters(in: .whitespaces)
            return text.isEmpty || text.contains("closed channel") ? nil : text
        }
        let bad = ["fatal", "error", "denied", "refused", "timed out", "unreachable", "failed"]
        return lines.last { l in bad.contains { l.lowercased().contains($0) } } ?? lines.last
    }

    /// 行程起來了不等於有作用:換上我們自己的規則(見 pfRules),再當場驗一次。
    ///
    /// **不要用 `pfctl -f /etc/pf.conf` 重建主規則。** 原本是那樣修的,確實會好 —— 因為它把排在
    /// 後面的東西全清掉了,包括網路共享的 NAT。跳板是好了,虛擬機可能就斷網了。
    private static func confirmOrRepair(_ target: RelayMode, retrying: Bool) -> String? {
        // sshuttle 是先變成背景行程、才寫規則。要等它寫完再換,不然會反過來被它蓋掉。
        for _ in 0..<40 {
            if let anchor = currentAnchor(), !run("/sbin/pfctl", ["-a", anchor, "-s", "rules"]).out
                .split(whereSeparator: \.isNewline).filter({ $0.hasPrefix("pass") }).isEmpty { break }
            usleep(250_000)
        }
        if !loadRules(target == .all ? ["0.0.0.0/0"] : routes(), all: target == .all) {
            Log.write("!! 換不上跳板的規則,先用 sshuttle 自己的")
        }
        // WARP 連著時重導本來就無效,驗了也沒有意義(見 BypassPolicy)。
        guard !WARP.connectedForIdentity(), intercepting() == false else { return nil }
        guard !retrying else {
            Log.write("!! 跳板起來了,但流量沒有進來")
            return nil
        }
        // 主規則裡沒有我們的 anchor(別人重寫過整份):重開一次,sshuttle 會重新掛上去。
        Log.write("跳板起來了,但流量沒有進來,再開一次")
        return launch(target, retrying: true)
    }

    // MARK: - 斷了要馬上知道

    private nonisolated(unsafe) static var exitWatch: DispatchSourceProcess?

    /// sshuttle 一結束就補開,不等每分鐘的自檢。
    ///
    /// SSH 斷線 → sshuttle 自己結束 → 被導的目的地全部變回直連(也就是被擋)。
    /// 原本要等下一輪自檢才補,平均空窗半分鐘,而使用者看到的就是「Tailscale 又斷了」。
    private static func watchExit(of pid: Int32) {
        exitWatch?.cancel()
        let since = Date()
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global())
        source.setEventHandler {
            source.cancel()
            // 一開就死(pf 設不起來、主機端拒絕)的話,馬上補開只會變成停不下來的迴圈 ——
            // 每輪都連兩次 SSH,主機的 fail2ban 會把這台封掉。
            let shortLived = Date().timeIntervalSince(since) < 60
            WarnOnce.fire("relay:died:\(shortLived)", "!! 跳板意外中斷(sshuttle \(pid) 結束),"
                          + (shortLived ? "開起來不到一分鐘就斷,30 秒後再試" : "馬上補開"), every: shortLived ? 30 : 1)
            DispatchQueue.global().asyncAfter(deadline: .now() + (shortLived ? 30 : 0)) { recover(attempt: 0) }
        }
        exitWatch = source
        source.resume()
    }

    private static func recover(attempt: Int) {
        Engine.relay.submit {
            RelayAuto.evaluate(reason: "重試")
            supervise()
            retryIfDown(attempt: attempt + 1)
        }
    }

    /// 該開著卻沒開起來:隔 3、6、9 秒再試,都不行才交給每分鐘的自檢。
    ///
    /// 剛換網路的那幾秒介面有位址、路由卻還沒好,ssh 會立刻回 `Network is unreachable`
    /// (log 裡 28 次)。原本這一次失敗就要等滿一分鐘 —— 網路其實三秒後就好了。
    static func retryIfDown(attempt: Int = 1) {
        guard attempt <= 3, runningPID == nil, wanted else { return }
        DispatchQueue.global().asyncAfter(deadline: .now() + Double(attempt) * 3) {
            guard runningPID == nil else { return }
            recover(attempt: attempt)
        }
    }

    /// 照目前的設定與判斷,跳板該不該開著。
    static var wanted: Bool { wanted(verdict: RelayAuto.currentVerdict()) }

    /// status 走這條,帶快取的判斷進來 —— 現讀要跑 route、arp、warp-cli。
    private static func wanted(verdict: @autoclosure () -> String) -> Bool {
        if let fixed = policy().fixedMode { return fixed != .off }
        return Bypass.needsRelay() || verdict() == "blocked"
    }

    /// 開跳板時這台用的本機位址。放 /var/run:跟著 sshuttle 活,helper 重啟也讀得到。
    private static let originPath = "/var/run/networkswitcher-sshuttle.origin"

    private static func currentAddress() -> String {
        guard let interface = NetworkService.defaultRouteInterface() else { return "" }
        return NetworkService.ipv4Addresses()?.first { $0.interface == interface }?.address ?? ""
    }

    private static func rememberOrigin() {
        let address = currentAddress()
        guard !address.isEmpty else { return }
        try? address.write(toFile: originPath, atomically: true, encoding: .utf8)
    }

    /// SSH 連線綁著一個本機位址。那個位址已經不在任何介面上 = 連線必死,只是還沒有人告訴它。
    /// nil(問不到)與空清單都當成「不知道」,不動。
    static func isStranded(origin: String, addresses: [String]?) -> Bool {
        guard !origin.isEmpty, let addresses else { return false }
        let real = addresses.filter { !$0.hasPrefix("127.") && !$0.hasPrefix("169.254.") }
        return !real.isEmpty && !real.contains(origin)
    }

    /// 換了網路、舊位址沒了:收掉跳板,讓後面的判斷重開。
    ///
    /// 不做的話,sshuttle 會抱著一條死掉的 SSH 活到 ServerAlive 逾時,這段時間它照樣接手
    /// 所有被導的連線(本機握手立刻成功)然後什麼都送不出去 —— 看起來是「連得上但卡住」。
    /// 自動判斷也救不了:它只看行程在不在,而行程還在。
    static func dropIfStranded() {
        processGate.lock()
        defer { processGate.unlock() }
        if isStranded(origin: sharedOrigin.value, addresses: NetworkService.ipv4Addresses()?.map(\.address)) { closeShared() }
        guard runningPID != nil else { return }
        let origin = ((try? String(contentsOfFile: originPath, encoding: .utf8)) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard isStranded(origin: origin, addresses: NetworkService.ipv4Addresses()?.map(\.address)) else { return }
        Log.write("跳板的 SSH 是從 \(origin) 連出去的,這個位址已經不在了 —— 收掉重開")
        stop()
    }

    // MARK: - 改路由不重開

    /// 跟 sshuttle(methods/pf.py)同一套規則,但過濾規則多了 `quick`。
    ///
    /// pf 平常是**最後一條符合的算數**,而別人的 anchor 可能排在我們後面。2026-12-23 查到的就是:
    /// macOS 的網路共享(OrbStack 之類的虛擬機會叫起它)把 `com.apple.internet-sharing` 掛在最後,
    /// 裡面的 `pass` 蓋掉我們的 `route-to lo0` —— sshuttle 活著、規則也都在,流量卻全部直連。
    /// `quick` 是符合就定案,後面排什麼都不影響。
    ///
    /// 所以順序也要反過來:前綴長的在前,同長度時排除放在前面 —— 跳板主機自己的 /32 才排除得掉。
    static func pfRules(port: Int, include: [Prefix], exclude: [Prefix]) -> String {
        let all = (include.map { (p: $0, out: false) } + exclude.map { (p: $0, out: true) })
            .sorted { (-$0.p.length, $0.out ? 0 : 1, $0.p.normalized) < (-$1.p.length, $1.out ? 0 : 1, $1.p.normalized) }
        let rdr = all.filter { !$0.out }.map {
            "rdr pass on lo0 inet proto tcp from ! 127.0.0.1 to \($0.p.normalized) -> 127.0.0.1 port \(port)"
        }
        let pass = all.map {
            $0.out ? "pass out quick inet proto tcp to \($0.p.normalized)"
                : "pass out quick route-to lo0 inet proto tcp to \($0.p.normalized) keep state"
        }
        return (rdr + pass).joined(separator: "\n") + "\n"
    }

    /// 正在跑的 sshuttle 用的 anchor。重導埠從行程反查,不從 anchor 清單猜 ——
    /// 舊的 anchor 會留下空殼(見 docs/internals.md「pf anchor 會累積」)。
    private static func currentAnchor() -> String? {
        guard let pid = runningPID else { return nil }
        let listening = parseListeners(run("/usr/sbin/lsof", ["-nP", "-a", "-p", "\(pid)", "-iTCP", "-sTCP:LISTEN", "-Fpn"],
                                           timeout: 10).out)
        let anchors = Set(liveAnchors())
        return listening.keys.map { "sshuttle-\($0)" }.first { anchors.contains($0) }
    }

    /// 把正在跑的跳板換成另一組路由,**不重開 sshuttle**。回傳有沒有成功。
    ///
    /// sshuttle 只在啟動時讀一次路由,所以原本每改一條就整個重開 —— 而重開等於把所有
    /// 正在經過跳板的連線(包括 Tailscale 的 DERP)全部砍斷。被動偵測每學到一個位址就來一次,
    /// 八天內 97 次。其實要改的只有它寫進 pf 的規則:`pfctl -a <anchor> -f` 是原子替換,
    /// 已經建立的連線靠 state 走,不受影響;sshuttle 那端則是問 pf 原本的目的地是哪裡,
    /// 不在乎路由清單長什麼樣。
    private static func loadRules(_ subnets: [String], all: Bool = false) -> Bool {
        guard let anchor = currentAnchor(), let port = anchor.split(separator: "-").last.flatMap({ Int($0) })
        else { return false }
        // 跳板主機解不出來就別動:少了那條排除,SSH 會被自己導進去,當場斷線。
        let host = VPNEndpoints.resolve(relayHostIP).compactMap(Prefix.init).filter { !$0.isV6 }
        guard !host.isEmpty else { return false }

        let rules = pfRules(port: port,
                            include: subnets.compactMap(Prefix.init).filter { !$0.isV6 }.map(\.network),
                            exclude: host + [Prefix("127.0.0.1/32")!]
                                + (all ? (bypassSubnets + CampusVPN.reservedNetworks()).compactMap(Prefix.init) : []))
        let path = "/var/run/networkswitcher-pf.rules"
        guard FileManager.default.createFile(atPath: path, contents: Data(rules.utf8),
                                             attributes: [.posixPermissions: 0o600]) else { return false }
        defer { try? FileManager.default.removeItem(atPath: path) }
        let r = run("/sbin/pfctl", ["-a", anchor, "-f", path], timeout: 15)
        if r.status != 0 { Log.write("!! 熱更新跳板路由失敗:\(r.out.suffix(200))") }
        return r.status == 0
    }

    /// 路由清單改過之後呼叫。跳板沒開就什麼都不做(下次開的時候自然會讀到)。
    @discardableResult
    static func syncRoutes() -> String? {
        processGate.lock()
        defer { processGate.unlock() }
        guard runningPID != nil, mode() == .smart else { return nil }
        if loadRules(routes()) { return nil }
        // 熱更新不成才退回重開:連線會斷一次,但至少路由是對的。
        return start(.smart)
    }

    /// 暫時不導任何東西來量直連,量完恢復。已經在跳板上的連線不受影響。
    ///
    /// 偵測一定要在「不經跳板」的狀態下做,原本的做法是整個停掉 —— 於是每天重測一次、
    /// 每次按重新偵測,就把所有經跳板的連線砍斷一次。
    static func whileSuspended<T>(_ work: () -> T) -> T {
        processGate.lock()
        defer { processGate.unlock() }
        guard runningPID != nil else { return work() }
        if mode() == .smart, loadRules([]) {
            defer { if !loadRules(routes()) { restart(.smart) } }
            return work()
        }
        let before = mode()
        stop()
        defer { restart(before) }
        return work()
    }

    /// 規則已經被清掉之後的重開:**失敗就收掉**,不能留著舊行程。
    ///
    /// start() 失敗時會保留還在跑的舊跳板 —— 平常這是對的,但規則已經是空的時候,
    /// 留下來的是一個「活著、卻什麼都沒在導」的行程,而自檢只看行程在不在,會一直當它正常。
    static func restart(_ target: RelayMode) {
        processGate.lock()
        defer { processGate.unlock() }
        guard let problem = start(target) else { return }
        reportStartFailure("跳板重開失敗,先收掉等重試", problem)
        stop()
    }

    static func set(_ target: RelayMode) -> [String: Any] {
        // 手動釘死的模式不經過 RelayAuto,所以 DERP 的補齊要在這裡做一次。
        // 少了這步的症狀是「Tailscale 連得上但一直有 relay server unavailable」——
        // 控制平面通了,資料平面的中繼卻停在幾個月前的節點清單上。
        if target != .off { refreshDERPRoutes() }
        // 「有沒有在跑」與「開」要在同一把鎖裡。分開的話,看的時候沒在跑、等到鎖時自檢已經
        // 開好了,於是把剛開好的那條收掉再開一次(2026-12-23:37 秒開好、38 秒就被關)。
        processGate.lock()
        defer { processGate.unlock() }
        // 已經是這個模式就只更新路由 —— 從「自動(目前智慧)」改成「智慧」不該斷線。
        if target == .smart, runningPID != nil, mode() == .smart {
            if let problem = syncRoutes() { return ["ok": false, "error": problem] }
            return status()
        }
        if let problem = start(target) {
            return ["ok": false, "error": problem]
        }
        return status()
    }

    // MARK: - 探測
    //
    // 監看清單上的目標由 Bypass(逐目標自動繞道)負責量測與落地。
    // 原本這裡的 probe() 只會「直連不通就加進跳板」:不分 WARP 開關(WARP 開著時
    // 量到的是 WARP 不是直連)、只加不撤(網路解除封鎖之後永遠回不來),
    // 而且直接寫進手動路由 —— 三件事 Bypass 都改掉了。

    // MARK: - 管理路由與監看清單
    //
    // 路由有三種來源,能不能刪不一樣:
    //   seed    程式裡的已知被擋網段 — 刪了會被 readList 的聯集加回來
    //   derp    跟 derp-map 要的 — 刪了下次補 DERP 會再進來
    //   custom  你自己加的或探測器學到的 — 這種才刪得掉
    //
    // 讓使用者按一個註定失效的刪除鈕,比不給他按更糟:東西消失了、
    // 過一分鐘又出現,而畫面上沒有任何東西解釋為什麼。

    private static let derpDisplay = Cached(ttl: 300) { Set(derpRoutes()) }

    static func classified() -> [String: Any] {
        let seeds = Set(seedRoutes)
        let derp = derpDisplay.get()
        let manual = Set(staticRoutes())
        let items: [[String: String]] = routes().map { route in
            let kind = seeds.contains(route) ? "seed"
                : (derp.contains(route) ? "derp" : (manual.contains(route) ? "custom" : "auto"))
            return ["cidr": route, "kind": kind]
        }
        let watchSeeds = Set(seedWatch)
        // 判斷結果一起帶回去 —— 只列出名字的話,使用者看不出這個目標現在走哪條路。
        let decisions = Bypass.decisions()
        let watch: [[String: String]] = watchList().map { host in
            ["host": host, "kind": watchSeeds.contains(host) ? "seed" : "custom",
             "route": decisions[BypassTarget.parse(host)?.key ?? host] ?? "unknown"]
        }
        return ["ok": true, "routeItems": items, "watchItems": watch]
    }

    /// 手動加的路由要過的檢查。成功回正規化之後的網段,失敗回給使用者看的原因。
    ///
    /// 原本只用正規表示式看「像不像」,`999.1.1.1/8` 也會通過 —— 而 sshuttle 讀到一條
    /// 不合法的路由就整個起不來,一個打錯的字會讓跳板從此開不了。
    static func checkRoute(_ raw: String) -> Result<String, WGConfigError> {
        guard let p = Prefix(raw.trimmingCharacters(in: .whitespaces)), !p.isV6 else {
            return .failure(.invalid("格式要像 203.0.113.0/24 或 1.2.3.4(只支援 IPv4)"))
        }
        let net = p.network
        if net.length < 8 {
            return .failure(.invalid("\(net.normalized) 範圍太大。要全部走跳板請把跳板切到「全部」"))
        }
        if bypassSubnets.contains(where: { Prefix($0)?.overlaps(net) ?? false }) {
            return .failure(.invalid("\(net.normalized) 是私有或保留網段,跳板主機在公網上連不到它"))
        }
        // 見 docs/internals.md「不要把 WARP 的解析器導進跳板」:加了 WARP 會永遠連不上。
        if WARP.resolverGuard.contains(where: { Prefix($0)?.overlaps(net) ?? false }) {
            return .failure(.invalid("\(net.normalized) 含有 WARP 自己的解析器,導進跳板會讓 WARP 連不上"))
        }
        return .success(net.normalized)
    }

    static func addRoute(_ raw: String) -> [String: Any] {
        let cidr: String
        switch checkRoute(raw) {
        case .success(let c): cidr = c
        case .failure(let e): return ["ok": false, "error": "\(e)"]
        }
        var list = Set(staticRoutes())
        guard !list.contains(cidr) else { return classified() }
        list.insert(cidr)
        writeList(routesPath, list.sorted())
        Log.write("路由 +\(cidr)(手動)")
        if let problem = syncRoutes() { return ["ok": false, "error": "已加入,但套用失敗:\(problem)"] }
        return classified()
    }

    static func removeRoute(_ raw: String) -> [String: Any] {
        let cidr = raw.trimmingCharacters(in: .whitespaces)
        if seedRoutes.contains(cidr) {
            return ["ok": false, "error": "\(cidr) 是內建的已知被擋網段,刪掉會被自動加回來"]
        }
        // DERP 刪得掉 —— 只有在跳板重開時才會補回來,而那只發生在
        // 判定這個網路會擋的時候。硬性擋下的話,換到不擋的網路之後
        // 那些舊節點就永遠清不掉了。
        // 自動繞道加的:不能直接刪(下一輪又會被判回來),改成「這段時間內不要再自動加」。
        if Bypass.relayRoutes().contains(cidr), !staticRoutes().contains(cidr) {
            return Bypass.suppress(cidr) ? classified()
                : ["ok": false, "error": "\(cidr) 是自動繞道的路由,但找不到對應的判斷紀錄"]
        }
        var list = Set(staticRoutes())
        guard list.remove(cidr) != nil else { return ["ok": false, "error": "路由表上沒有 \(cidr)"] }
        writeList(routesPath, list.sorted())
        Log.write("路由 -\(cidr)")
        if let problem = syncRoutes() { return ["ok": false, "error": "已移除,但套用失敗:\(problem)"] }
        return classified()
    }

    static func removeWatch(_ raw: String) -> [String: Any] {
        let host = raw.trimmingCharacters(in: .whitespaces).lowercased()
        if seedWatch.contains(host) {
            return ["ok": false, "error": "\(host) 是內建的監看目標,刪掉會被自動加回來"]
        }
        var list = watchList()
        guard let index = list.firstIndex(of: host) else {
            return ["ok": false, "error": "監看清單上沒有 \(host)"]
        }
        list.remove(at: index)
        writeList(watchPath, list)
        Log.write("監看 -\(host)")
        // 它帶出來的自動路由要跟著撤。等下一輪量測才撤的話,畫面上會是「目標刪了、路由還在」。
        Bypass.refreshRoutes()
        return classified()
    }

    static func addWatch(_ host: String) -> [String: Any] {
        // 跟 Bypass 用同一支解析:監看目標會被拼進跳板主機上的 shell 指令,格式檢查只能有一份。
        guard let target = BypassTarget.parse(host) else {
            return ["ok": false, "error": "格式要像 example.com、example.com:8443 或 192.0.2.7:22"]
        }
        let clean = target.key
        var list = watchList()
        if !list.contains(clean) {
            list.append(clean)
            writeList(watchPath, list)
        }
        Activity.during("正在測試 \(clean)") {
            _ = Bypass.evaluate(reason: "新增監看", force: true, only: clean)
        }
        var out = classified()
        out["tested"] = clean
        out["route"] = Bypass.decisions()[clean] ?? "unknown"
        return out
    }

    // MARK: - 狀態

    static func status() -> [String: Any] {
        let active = runningPID != nil
        let current = mode()
        return [
            "ok": true,
            "relayPolicy": policy().rawValue,
            "relayMode": active ? current.rawValue : RelayMode.off.rawValue,
            "relayRunning": active,
            "relayRoutes": current == .all ? ["0/0"] : routes(),
            "relayAuto": Bypass.relayRoutes().count,
            "relayWatch": watchList(),
            "relayTarget": sshTarget,
            "relayWanted": wanted(verdict: RelayAuto.displayVerdict()),
            "relayProblem": active ? "" : lastProblem.value,
            "relayNetwork": RelayAuto.currentNetworkLabel(),
            "relayVerdict": RelayAuto.displayVerdict(),
        ]
    }

    /// 手動釘死的政策沒有人看著。
    ///
    /// sshuttle 的 SSH 一斷它自己就結束 —— 換網路、睡醒、伺服器打個嗝都會 ——
    /// 而 restoreSavedMode() 只在 helper 啟動時跑一次。於是使用者看到的是
    /// 「跳板自己從智慧變回關閉」:設定其實沒變,是行程沒了,而 status()
    /// 的模式是從行程算出來的,所以照實回報成 off。
    ///
    /// auto 政策不走這裡 —— RelayAuto 自己會發現狀態與判斷不符並補開。
    static func supervise() {
        processGate.lock()
        defer { processGate.unlock() }
        // 政策要在拿到鎖**之後**讀:等鎖的這段時間使用者可能已經改了。
        guard let fixed = policy().fixedMode else { return }
        if fixed == .off {
            if runningPID != nil {
                stop()
                Log.write("跳板設定是關閉卻還在跑,已收掉")
            }
            return
        }
        guard runningPID == nil else { return }
        if let problem = start(fixed) {
            reportStartFailure("跳板(\(fixed.rawValue))掉了,重開失敗", problem)
        } else {
            Log.write("跳板(\(fixed.rawValue))掉了,已重新開起來")
        }
    }

    /// 開機或 helper 重啟後,把 sshuttle 帶回該有的狀態。
    ///
    /// **還活著的就接手,不要砍掉重練。** sshuttle 是獨立行程,helper 重啟(升級、當掉)
    /// 時它不會跟著死。原本一啟動就無條件 stop(),於是 helper 每重啟一次,
    /// 所有經跳板的連線就斷一次 —— 2026-12-23 那八天裡是 54 次。
    ///
    /// 當初無條件清場防的是**孤兒**:pidfile 不見了、行程還在、pf 規則還在重導,
    /// 於是自動判斷量到「這個網路沒有擋」(探測封包被孤兒導走了)而把跳板關掉 ——
    /// 介面顯示「全部直連」,實際上有一個沒人管的行程在導流量。孤兒沒有可用的 pidfile,
    /// runningPID 認不出它,所以下面那條路照樣會清。
    static func restoreSavedMode() {
        if let pid = runningPID, mode() != .off, policy().fixedMode.map({ $0 == mode() }) ?? true {
            processGate.lock()
            watchExit(of: pid)
            processGate.unlock()
            Log.write("啟動:接手正在跑的跳板(\(mode().rawValue),pid \(pid))")
            dropIfStranded()
            syncRoutes()
            RelayAuto.evaluate(reason: "啟動")
            supervise()
            return
        }
        let saved = policy().fixedMode
        stop()
        closeShared()   // 上一支 helper 留下的,不知道是從哪個網路連的
        guard let saved else {
            RelayAuto.evaluate(reason: "啟動")
            return
        }
        guard saved != .off else { return }

        // 啟動時要重試,而且失敗一定要寫 log。
        //
        // 2026-09-04 實測:`sudo ./install.sh` 重啟 helper,啟動路徑先 stop() 把舊的 sshuttle
        // 收掉(syslog 01:19:46 `exiting on signal 15`),接著 start() 失敗 —— 但原本這行
        // 把回傳的錯誤字串直接丟掉,log 一個字都沒有。跳板就這樣空了一分鐘,直到
        // supervise() 在 01:20:49 才補回來;這一分鐘裡 WARP 開著,Tailscale 對每一個
        // DERP 區域都跳「Relay Server Unavailable」。使用者看到的是 Tailscale 壞了,
        // 實際上是 helper 自己把跳板砍掉又沒開回來,還沒留下任何線索。
        //
        // 這裡跑在背景佇列(main.swift 把 restoreSavedMode 丟進 DispatchQueue.global()),
        // 所以 sleep 不會擋住 socket。三次、各隔五秒,夠跨過網路服務還沒解出來、
        // WARP 正在重連這類暫態;三次都不行就交給每分鐘的 supervise(),而且原因已經在 log 裡。
        for attempt in 1...3 {
            guard let problem = start(saved) else {
                Log.write("啟動:跳板(\(saved.rawValue))已開" + (attempt > 1 ? "(第 \(attempt) 次才成功)" : ""))
                return
            }
            Log.write("!! 啟動:跳板(\(saved.rawValue))開不起來(第 \(attempt)/3 次)— \(problem)")
            if attempt < 3 { Thread.sleep(forTimeInterval: 5) }
        }
    }
}
