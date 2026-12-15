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

    static var sshuttlePath: String? {
        ["/opt/homebrew/bin/sshuttle", "/usr/local/bin/sshuttle"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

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
        let result = run(ts, ["debug", "derp-map"])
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
            let result = run(ts, ["debug", "derp-map"], timeout: 15)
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
    private nonisolated(unsafe) static var tailscaleCache: (value: (state: String, warnings: Int), at: Date)?

    static func tailscaleState() -> (state: String, warnings: Int) {
        if let cached = tailscaleCache, Date().timeIntervalSince(cached.at) < 30 {
            return cached.value
        }
        let fresh = readTailscaleState()
        tailscaleCache = (fresh, Date())
        return fresh
    }

    private static func readTailscaleState() -> (state: String, warnings: Int) {
        guard let ts = tailscalePath else { return ("absent", 0) }
        let result = run(ts, ["status", "--json"], timeout: 8)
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
    static var sshTarget: String { config()["host"] ?? "" }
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
        // auto 的重新判斷要停跳板、跑兩次探測、再開回來,前後大約二十秒。
        // 這裡是 socket 伺服器的執行緒,而它是序列處理的 —— 同步做完的話
        // 這二十秒內 helper 對所有指令都不回應,連選單十秒一次的輪詢都會塞住。
        // 所以丟到背景做,先把當下狀態回給使用者,結果由下一次輪詢帶出來。
        DispatchQueue.global().async {
            RelayAuto.evaluate(reason: "使用者切到自動", forceProbe: true)
        }
        return status()
    }

    // MARK: - sshuttle 生命週期

    static var runningPID: Int32? {
        guard let raw = try? String(contentsOfFile: pidPath, encoding: .utf8),
              let pid = Int32(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              kill(pid, 0) == 0
        else { return nil }
        return pid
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
    private static func firewallChildren() -> [Int32] {
        guard let sshuttle = sshuttlePath else { return [] }
        return run("/bin/ps", ["-ax", "-o", "pid=,command="]).out
            .split(separator: "\n")
            .filter { $0.contains(sshuttle) && $0.contains("--firewall") }
            .compactMap { Int32($0.trimmingCharacters(in: .whitespaces)
                .split(separator: " ").first ?? "") }
    }

    static func stop() {
        processGate.lock()
        defer { processGate.unlock() }
        if let pid = runningPID { terminate(pid) }
        try? FileManager.default.removeItem(atPath: pidPath)
        for pid in firewallChildren() { terminate(pid) }
        writeList(modePath, [RelayMode.off.rawValue])

        // 硬砍或當掉時 anchor 會留下,繼續重導到一個沒人接的埠 —— 看起來像
        // 「關掉了但行為還在」。所以依 anchor 反查真正佔用重導埠的行程收乾淨。
        //
        // 不用 `pkill -f sshuttle`:任何命令列剛好含這個字的無關行程都會被誤殺。
        for anchor in liveAnchors() {
            if let port = anchor.split(separator: "-").last {
                let pids = run("/usr/sbin/lsof",
                               ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN", "-t"]).out
                for raw in pids.split(separator: "\n") {
                    if let pid = Int32(raw.trimmingCharacters(in: .whitespaces)) { terminate(pid) }
                }
            }
            run("/sbin/pfctl", ["-a", anchor, "-F", "all"])
        }
    }

    @discardableResult
    static func start(_ target: RelayMode) -> String? {
        processGate.lock()
        defer { processGate.unlock() }

        stop()
        guard target != .off else { return nil }

        guard !sshTarget.isEmpty else {
            return "還沒設定跳板主機 —— 填好 config.sh 再跑一次 sudo ./install.sh"
        }
        let subnets = target == .all ? ["0/0"] : routes()
        guard !subnets.isEmpty else { return "路由表是空的,沒有東西需要跳板" }

        guard let sshuttle = sshuttlePath
        else { return "找不到 sshuttle,請先執行 brew install sshuttle" }

        var sshCommand = "ssh -o StrictHostKeyChecking=accept-new -o ServerAliveInterval=20"
        if let key = sshKey { sshCommand += " -i \(key)" }

        var args = ["-r", sshTarget]
        args += subnets
        args += ["-e", sshCommand]
        args += ["-x", relayHostIP]
        // smart 模式的路由是明訂的,使用者要導什麼是他的事,不代為排除。
        if target == .all {
            for net in bypassSubnets { args += ["-x", net] }
        }
        args += ["--daemon", "--pidfile", pidPath]

        // 先單獨試一次 SSH。
        //
        // sshuttle 會 daemonize,ssh 的錯誤跟著子行程的 stderr 一起消失 ——
        // 失敗時 run() 拿回來的是**空字串**,log 只會寫「sshuttle 沒有起來:」
        // 後面什麼都沒有。實際踩到的例子:跳板主機重建之後 host key 換了,
        // `StrictHostKeyChecking=accept-new` 正確地拒絕連線,但那句
        // `Host key verification failed` 從來沒有出現在任何地方。
        //
        // 多花兩秒換一句看得懂的錯誤,值得。
        var probeArgs = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=8",
                         "-o", "StrictHostKeyChecking=accept-new"]
        if let key = sshKey { probeArgs += ["-i", key] }
        probeArgs += [sshTarget, "true"]
        let probe = run("/usr/bin/ssh", probeArgs, timeout: 20)
        if probe.status != 0 {
            let why = probe.out.split(separator: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && !$0.hasPrefix("Warning: Permanently added") }
                .last ?? "沒有錯誤訊息"
            return "連不上跳板主機 \(sshTarget):\(why)"
        }

        let result = run(sshuttle, args, timeout: 60)

        // 等 pidfile 出現,不要用固定秒數。路由多的時候(補完 DERP 大約 95 條)
        // 它要建 SSH 連線再逐條寫 pf 規則,原本寫死的 2.5 秒會在還沒好的時候
        // 判定失敗 —— 而 sshuttle 其實正常起來了,於是狀態變成「回報開不起來,
        // 但背景真的有一個在跑」,下一輪還會再開一個。
        for _ in 0..<60 {
            if runningPID != nil {
                // 起來了就把實際模式寫進狀態檔。
                //
                // 少了這行,自動判斷開的跳板不會被記錄 —— 因為只有 set() 會寫,
                // 而 RelayAuto 走的是 start()。症狀是 status() 回報
                // `mode: off` 但 `running: true`,介面顯示「全部直連」
                // 而跳板其實開著,兩邊各說各話。
                writeList(modePath, [target.rawValue])
                return nil
            }
            usleep(250_000)
        }
        return "sshuttle 沒有起來:\(result.out.trimmingCharacters(in: .whitespacesAndNewlines))"
    }

    static func set(_ target: RelayMode) -> [String: Any] {
        // 手動釘死的模式不經過 RelayAuto,所以 DERP 的補齊要在這裡做一次。
        // 少了這步的症狀是「Tailscale 連得上但一直有 relay server unavailable」——
        // 控制平面通了,資料平面的中繼卻停在幾個月前的節點清單上。
        if target != .off { refreshDERPRoutes() }
        if let problem = start(target) {
            return ["ok": false, "error": problem]
        }
        writeList(modePath, [target.rawValue])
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

    private static let cidrPattern = #"^\d{1,3}(\.\d{1,3}){3}/\d{1,2}$"#

    static func classified() -> [String: Any] {
        let seeds = Set(seedRoutes)
        let derp = Set(derpRoutes())
        let manual = Set(staticRoutes())
        let items: [[String: String]] = routes().map { route in
            let kind = seeds.contains(route) ? "seed"
                : (derp.contains(route) ? "derp" : (manual.contains(route) ? "custom" : "auto"))
            return ["cidr": route, "kind": kind]
        }
        let watchSeeds = Set(seedWatch)
        let watch: [[String: String]] = watchList().map { host in
            ["host": host, "kind": watchSeeds.contains(host) ? "seed" : "custom"]
        }
        return ["ok": true, "routeItems": items, "watchItems": watch]
    }

    static func addRoute(_ raw: String) -> [String: Any] {
        var cidr = raw.trimmingCharacters(in: .whitespaces)
        // 只給單一位址就當成 /32 —— 使用者想加的通常是「這台主機」。
        if cidr.range(of: #"^\d{1,3}(\.\d{1,3}){3}$"#, options: .regularExpression) != nil {
            cidr += "/32"
        }
        guard cidr.range(of: cidrPattern, options: .regularExpression) != nil else {
            return ["ok": false, "error": "格式要像 10.0.0.0/8 或 1.2.3.4"]
        }
        var list = Set(staticRoutes())
        guard !list.contains(cidr) else { return classified() }
        list.insert(cidr)
        writeList(routesPath, list.sorted())
        Log.write("路由 +\(cidr)(手動)")
        if runningPID != nil { start(mode()) }   // 不重開的話 pf 規則不會更新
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
        if runningPID != nil { start(mode()) }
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
        let added = Bypass.evaluate(reason: "新增監看", force: true, only: clean)
        var out = status()
        out["added"] = added
        out["blocked"] = !added.isEmpty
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
            "relayWatch": watchList(),
            "relayTarget": sshTarget,
            "relayNetwork": RelayAuto.currentNetworkLabel(),
            "relayVerdict": RelayAuto.currentVerdict(),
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
        guard let fixed = policy().fixedMode, fixed != .off else { return }
        guard runningPID == nil else { return }
        if let problem = start(fixed) {
            Log.write("!! 跳板(\(fixed.rawValue))掉了,重開失敗 — \(problem)")
        } else {
            Log.write("跳板(\(fixed.rawValue))掉了,已重新開起來")
        }
    }

    /// 開機或設定變更後,把 sshuttle 帶回該有的狀態。
    static func restoreSavedMode() {
        guard policy() != .auto else {
            RelayAuto.evaluate(reason: "啟動", forceProbe: true)
            return
        }
        let saved = mode()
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
