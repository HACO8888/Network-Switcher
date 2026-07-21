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

enum RelayMode: String, CaseIterable {
    case off, smart, all
}

enum Relay {
    static let stateDir = "/Library/Application Support/DNS Switcher"
    static let routesPath = "\(stateDir)/relay-routes.txt"
    static let watchPath = "\(stateDir)/relay-watch.txt"
    static let modePath = "\(stateDir)/relay-mode.txt"
    static let configPath = "\(stateDir)/relay.conf"
    static let pidPath = "/var/run/dnsswitcher-sshuttle.pid"
    static let logPath = "/var/log/dnsswitcher-relay.log"

    /// 已知被擋的範圍。Tailscale 控制平面固定在這一段,
    /// 只要導這一段,登入就會成功 — 資料平面走原生 UDP,校網沒擋。
    static let seedRoutes = ["192.200.0.0/24"]
    static let seedWatch = [
        "controlplane.tailscale.com",
        "login.tailscale.com",
        "api.tailscale.com",
    ]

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

    static var sshTarget: String { config()["host"] ?? "root@203.0.113.10" }
    static var sshKey: String? { config()["key"] }
    /// 跳板主機自己的位址必須排除,否則 SSH 連線會被自己導進去。
    static var relayHostIP: String {
        sshTarget.split(separator: "@").last.map(String.init) ?? "203.0.113.10"
    }

    // MARK: - 清單讀寫

    private static func readList(_ path: String, seed: [String]) -> [String] {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return seed }
        let items = text.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
        return items.isEmpty ? seed : items
    }

    private static func writeList(_ path: String, _ items: [String]) {
        try? FileManager.default.createDirectory(
            atPath: stateDir, withIntermediateDirectories: true)
        try? items.joined(separator: "\n").appending("\n").write(
            toFile: path, atomically: true, encoding: .utf8)
    }

    static func routes() -> [String] { readList(routesPath, seed: seedRoutes) }
    static func watchList() -> [String] { readList(watchPath, seed: seedWatch) }

    static func mode() -> RelayMode {
        guard let raw = try? String(contentsOfFile: modePath, encoding: .utf8),
              let m = RelayMode(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines))
        else { return .off }
        return m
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

    static func stop() {
        if let pid = runningPID { terminate(pid) }
        try? FileManager.default.removeItem(atPath: pidPath)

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
        stop()
        guard target != .off else { return nil }

        let subnets = target == .all ? ["0/0"] : routes()
        guard !subnets.isEmpty else { return "路由表是空的,沒有東西需要跳板" }

        guard let sshuttle = ["/opt/homebrew/bin/sshuttle", "/usr/local/bin/sshuttle"]
            .first(where: { FileManager.default.isExecutableFile(atPath: $0) })
        else { return "找不到 sshuttle,請先執行 brew install sshuttle" }

        var sshCommand = "ssh -o StrictHostKeyChecking=accept-new -o ServerAliveInterval=20"
        if let key = sshKey { sshCommand += " -i \(key)" }

        var args = ["-r", sshTarget]
        args += subnets
        args += ["-e", sshCommand,
                 "-x", relayHostIP,
                 "--daemon", "--pidfile", pidPath]

        let result = run(sshuttle, args)
        usleep(2_500_000)      // 給它時間建立連線並套用 pf 規則
        if runningPID == nil {
            return "sshuttle 沒有起來:\(result.out.trimmingCharacters(in: .whitespacesAndNewlines))"
        }
        return nil
    }

    static func set(_ target: RelayMode) -> [String: Any] {
        if let problem = start(target) {
            return ["ok": false, "error": problem]
        }
        writeList(modePath, [target.rawValue])
        return status()
    }

    // MARK: - 探測
    //
    // 對監看清單上的目標同時試直連與經跳板。
    // 直連失敗、跳板成功 → 該主機的位址加進路由表。
    //
    // 這不是「看見所有流量」— 那需要 NetworkExtension 與簽章。
    // 它只處理你指定監看的目標。

    /// 直連能不能完成 TLS 握手。被 reset 就代表被擋。
    private static func reachableDirectly(_ host: String) -> Bool {
        let probe = run("/usr/bin/curl", [
            "-sS", "--max-time", "6", "-o", "/dev/null", "-w", "%{http_code}",
            "https://\(host)/",
        ])
        let code = Int(probe.out.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        return code > 0
    }

    private static func addresses(of host: String) -> [String] {
        let dig = run("/usr/bin/dig", ["+short", "+time=3", "+tries=1", host, "A"])
        return dig.out.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.range(of: #"^\d+\.\d+\.\d+\.\d+$"#, options: .regularExpression) != nil }
    }

    /// 回傳這輪新增了哪些路由。
    @discardableResult
    static func probe() -> [String] {
        // 探測必須看「真正的直連」結果,所以先把跳板收掉。
        let previous = mode()
        if previous != .off { stop() }
        defer { if previous != .off { start(previous) } }

        var current = Set(routes())
        var added: [String] = []

        for host in watchList() where !reachableDirectly(host) {
            for ip in addresses(of: host) {
                let route = "\(ip)/32"
                // 已經被某條種子路由涵蓋的就不重複加。
                let covered = current.contains(route)
                    || current.contains { $0.hasSuffix("/24") && ip.hasPrefix(String($0.dropLast(5))) }
                if !covered {
                    current.insert(route)
                    added.append(route)
                }
            }
        }

        if !added.isEmpty { writeList(routesPath, current.sorted()) }
        return added
    }

    static func addWatch(_ host: String) -> [String: Any] {
        let clean = host.trimmingCharacters(in: .whitespaces).lowercased()
        guard clean.range(of: #"^[a-z0-9]([a-z0-9\-\.]*[a-z0-9])?$"#,
                          options: .regularExpression) != nil else {
            return ["ok": false, "error": "網域格式不正確"]
        }
        var list = watchList()
        if !list.contains(clean) {
            list.append(clean)
            writeList(watchPath, list)
        }
        let added = probe()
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
            "relayMode": active ? current.rawValue : RelayMode.off.rawValue,
            "relayRunning": active,
            "relayRoutes": current == .all ? ["0/0"] : routes(),
            "relayWatch": watchList(),
            "relayTarget": sshTarget,
        ]
    }

    /// 開機或設定變更後,把 sshuttle 帶回記錄下來的模式。
    static func restoreSavedMode() {
        let saved = mode()
        if saved != .off { start(saved) }
    }
}
