// Sources/Helper/WireGuard.swift
// helper 管理的 WireGuard 隧道:每條一個 wireguard-go 行程、一個 utun,條數不限。
//
// 不用 wg-quick,原因兩個,都是會直接撞上這支程式其他部分的:
//   · 設定檔有 `DNS =` 時,wg-quick 用 networksetup 改**每一個**網路服務的 DNS ——
//     跟 DNS 模式搶同一個設定,而且隧道一死就是全機 DNS 跟著死(官方 App 的第二條
//     隧道就是這樣把查詢全部拖到逾時,2026-12-15 實測)。
//   · 它加路由遇到「同一段已經有人宣告」(Tailscale 的 subnet router)會整個失敗。
// 所以這裡自己做 wg-quick 的那幾步,DNS 只為明訂的網域寫 /etc/resolver。
//
// 設定檔在 stateDir/wireguard/<代號>.conf(root 600);執行期狀態在 /var/run 底下,
// 重開機自然清空 —— 那時 wireguard-go 也都不在了,兩者一致。

import Foundation

enum WireGuard {
    static let dir = "\(Relay.stateDir)/wireguard"
    static let enabledPath = "\(dir)/enabled.txt"
    static let runDir = "/var/run/networkswitcher-wg"
    /// wireguard-go 的 UAPI socket 放這裡(它自己決定的,不能改)。刪掉它 wireguard-go 就會結束。
    static let uapiDir = "/var/run/wireguard"
    static let resolverDir = "/etc/resolver"
    /// /etc/resolver 底下我們寫的檔案第一行。沒有這行的檔案一律不碰 —— 可能是使用者自己的。
    static let resolverMarker = "# networkswitcher wg "

    static var goPath: String? {
        ["/opt/homebrew/bin/wireguard-go", "/usr/local/bin/wireguard-go"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }
    static var wgPath: String? {
        ["/opt/homebrew/bin/wg", "/usr/local/bin/wg"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// 所有會動到隧道與路由的路徑共用。socket 執行緒(使用者按開關)與自檢執行緒
    /// (每分鐘對路由)同時改同一條隧道的路由,會互相把對方剛加的刪掉。
    static let gate = NSRecursiveLock()

    private static let slugPattern = #"^[a-z0-9][a-z0-9\-]{0,31}$"#

    // MARK: - 設定檔

    static func configPath(_ slug: String) -> String { "\(dir)/\(slug).conf" }

    static func slugs() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [])
            .filter { $0.hasSuffix(".conf") }
            .map { String($0.dropLast(5)) }
            .filter { $0.range(of: slugPattern, options: .regularExpression) != nil }
            .sorted()
    }

    static func load(_ slug: String) -> Result<WGConfig, WGConfigError>? {
        guard let text = try? String(contentsOfFile: configPath(slug), encoding: .utf8) else { return nil }
        return WGConfig.parse(text, fallbackName: slug)
    }

    private static func ensureDirs() {
        let fm = FileManager.default
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true,
                                attributes: [.posixPermissions: 0o700])
        // 已經存在的目錄 createDirectory 不會改權限 —— 私鑰在裡面,補一次。
        chmod(dir, 0o700)
        try? fm.createDirectory(atPath: runDir, withIntermediateDirectories: true,
                                attributes: [.posixPermissions: 0o700])
    }

    static func enabled() -> Set<String> {
        let text = (try? String(contentsOfFile: enabledPath, encoding: .utf8)) ?? ""
        return Set(text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") })
    }

    private static func setEnabled(_ slug: String, _ on: Bool) {
        var all = enabled()
        if on { all.insert(slug) } else { all.remove(slug) }
        ensureDirs()
        try? (all.sorted().joined(separator: "\n") + "\n")
            .write(toFile: enabledPath, atomically: true, encoding: .utf8)
    }

    // MARK: - 執行期

    private static func nameFile(_ slug: String) -> String { "\(runDir)/\(slug).name" }
    private static func routesFile(_ slug: String) -> String { "\(runDir)/\(slug).routes" }

    /// 這條隧道現在的 utun。名稱檔在、介面在、UAPI socket 也在,三者都成立才算在跑 ——
    /// 只看名稱檔的話,wireguard-go 當掉之後它還躺在那裡,我們會對一個不存在的介面加路由。
    static func interface(of slug: String) -> String? {
        guard let raw = try? String(contentsOfFile: nameFile(slug), encoding: .utf8) else { return nil }
        let iface = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard iface.hasPrefix("utun"),
              FileManager.default.fileExists(atPath: "\(uapiDir)/\(iface).sock"),
              run("/sbin/ifconfig", [iface], timeout: 5).status == 0
        else { return nil }
        return iface
    }

    /// 我們加過的路由。一行一筆:`<kind> <prefix> <via>`
    ///   global  非 scoped 路由,via = 介面
    ///   scoped  `-ifscope` 路由,via = 介面(給綁介面的探測用)
    ///   host    全隧道時端點的例外,via = 實體閘道
    struct Installed: Hashable {
        let kind: String
        let prefix: String
        let via: String
        var line: String { "\(kind) \(prefix) \(via)" }
    }

    private static func readInstalled(_ slug: String) -> Set<Installed> {
        let text = (try? String(contentsOfFile: routesFile(slug), encoding: .utf8)) ?? ""
        var out: Set<Installed> = []
        for line in text.split(separator: "\n") {
            let p = line.split(separator: " ").map(String.init)
            if p.count == 3 { out.insert(Installed(kind: p[0], prefix: p[1], via: p[2])) }
        }
        return out
    }

    private static func writeInstalled(_ slug: String, _ set: Set<Installed>) {
        ensureDirs()
        try? (set.map(\.line).sorted().joined(separator: "\n") + "\n")
            .write(toFile: routesFile(slug), atomically: true, encoding: .utf8)
    }

    // MARK: - 路由指令

    private static func routeArgs(_ verb: String, _ r: Installed) -> [String]? {
        guard let p = Prefix(r.prefix) else { return nil }
        var args = ["-q", "-n", verb, p.isV6 ? "-inet6" : "-inet"]
        if r.kind == "scoped" { args += ["-ifscope", r.via] }
        let isHost = p.length == (p.isV6 ? 128 : 32)
        args += isHost ? ["-host", p.address] : ["-net", p.normalized]
        args += r.kind == "host" ? [r.via] : ["-interface", r.via]
        return args
    }

    @discardableResult
    private static func addRoute(_ r: Installed) -> Bool {
        guard let args = routeArgs("add", r) else { return false }
        let res = run("/sbin/route", args, timeout: 10)
        // 已經存在(例如 helper 重啟後重建)當成功 —— 那正是我們要的狀態。
        if res.status == 0 || res.out.contains("File exists") { return true }
        WarnOnce.fire("wg:route:add:\(r.line)", "WireGuard:加路由 \(r.prefix) → \(r.via) 失敗 — \(res.out.prefix(120))")
        return false
    }

    private static func deleteRoute(_ r: Installed) {
        guard let args = routeArgs("delete", r) else { return }
        run("/sbin/route", args, timeout: 10)
    }

    /// 綁介面送兩個 ping。綁介面是重點:不綁的話量到的是「目前路由表選的那條」,
    /// 不是「這個介面活不活」—— 正好是我們要判斷的東西被自己的路由蓋掉。
    private static func alive(_ target: String, via iface: String) -> Bool {
        guard let p = Prefix(target), !p.isV6 else { return false }
        return run("/sbin/ping", ["-c", "2", "-t", "4", "-b", iface, target], timeout: 8).status == 0
    }

    // MARK: - 跟官方 App 撞端點

    /// 官方 App(或任何 NetworkExtension VPN)目前連著、端點跟這份設定相同的服務名稱。
    ///
    /// 同一把金鑰從兩個地方同時連,對端只認最後一次握手的來源位址,
    /// 兩邊會輪流搶 —— 看起來是「兩條都時通時不通」,很難聯想到是重複連線。
    private static func clashingNEService(_ cfg: WGConfig) -> String? {
        let ours = Set(cfg.endpoints.map { VPNEndpoints.stripPort($0).lowercased() })
        guard !ours.isEmpty else { return nil }
        let list = run("/usr/sbin/scutil", ["--nc", "list"], timeout: 10)
        guard list.status == 0 else { return nil }
        for line in list.out.split(separator: "\n") where line.contains("(Connected)") {
            guard let name = VPNEndpoints.parseServiceNames(String(line)).first else { continue }
            let show = run("/usr/sbin/scutil", ["--nc", "show", name], timeout: 10)
            if let remote = VPNEndpoints.parseRemoteAddress(show.out),
               ours.contains(VPNEndpoints.stripPort(remote).lowercased()) {
                return name
            }
        }
        return nil
    }

    // MARK: - 上線 / 下線

    /// 回傳 nil 代表成功,否則是給使用者看的原因。
    @discardableResult
    static func up(_ slug: String) -> String? {
        gate.lock()
        defer { gate.unlock() }

        guard let loaded = load(slug) else { return "找不到隧道 \(slug)" }
        let cfg: WGConfig
        switch loaded {
        case .success(let c): cfg = c
        case .failure(let e): return "\(slug) 的設定檔有問題:\(e)"
        }
        guard let go = goPath, let wg = wgPath else {
            return "找不到 wireguard-go 或 wg,請先執行 brew install wireguard-tools wireguard-go"
        }

        if let iface = interface(of: slug) {
            reconcileRoutes(slug, cfg, iface)
            setEnabled(slug, true)
            return nil
        }

        if let clash = clashingNEService(cfg) {
            return "官方 App 的「\(clash)」正連著同一個端點,同一把金鑰不能兩邊同時連 —— 先在 WireGuard App 斷開它"
        }

        ensureDirs()
        // 上一輪殘留的(wireguard-go 當掉、helper 被砍)先收乾淨,否則路由還指著不存在的介面。
        teardown(slug)

        let nameFile = nameFile(slug)
        let started = run(go, ["utun"], timeout: 20, env: ["WG_TUN_NAME_FILE": nameFile])
        var iface: String?
        for _ in 0..<20 {
            if let raw = try? String(contentsOfFile: nameFile, encoding: .utf8) {
                let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if name.hasPrefix("utun") { iface = name; break }
            }
            usleep(150_000)
        }
        guard let iface else {
            return "wireguard-go 沒有起來:\(started.out.trimmingCharacters(in: .whitespacesAndNewlines).prefix(160))"
        }

        if let problem = configure(slug, cfg, iface, wg) {
            teardown(slug)
            return problem
        }

        for a in cfg.addresses {
            guard let p = Prefix(a) else { continue }
            let args = p.isV6 ? [iface, "inet6", a, "alias"] : [iface, "inet", a, p.address, "alias"]
            let r = run("/sbin/ifconfig", args, timeout: 10)
            if r.status != 0 { Log.write("!! WireGuard \(cfg.name):設定位址 \(a) 失敗 — \(r.out.prefix(120))") }
        }
        // 1420 是 WireGuard 的慣例值(1500 減掉 IPv6 + UDP + WireGuard 標頭)。
        run("/sbin/ifconfig", [iface, "mtu", String(cfg.mtu ?? 1420)], timeout: 10)
        run("/sbin/ifconfig", [iface, "up"], timeout: 10)

        reconcileRoutes(slug, cfg, iface)
        applyResolvers(slug, cfg)
        setEnabled(slug, true)
        Log.write("WireGuard「\(cfg.name)」已連線 · \(iface)")
        return nil
    }

    /// 把金鑰與 peer 交給 wireguard-go。主機名端點也是在這一刻解析的,之後不會再解一次。
    private static func configure(_ slug: String, _ cfg: WGConfig, _ iface: String, _ wg: String) -> String? {
        // 私鑰只在這個檔案存在的一瞬間落地,而且是 root 600、在 root 700 的目錄裡。
        let setconf = "\(runDir)/\(slug).setconf"
        FileManager.default.createFile(atPath: setconf, contents: Data(cfg.wgText.utf8),
                                       attributes: [.posixPermissions: 0o600])
        let applied = run(wg, ["setconf", iface, setconf], timeout: 15)
        try? FileManager.default.removeItem(atPath: setconf)
        return applied.status == 0 ? nil
            : "wg setconf 失敗:\(applied.out.trimmingCharacters(in: .whitespacesAndNewlines).prefix(160))"
    }

    /// 端點是主機名、對方換了 IP:WireGuard 只在設定當下解析一次,之後會一直對著舊位址握手,
    /// 介面看起來好好的卻永遠不通。握手停了才查,而且**位址真的不同**才重設。
    private static func followEndpoint(_ slug: String, _ cfg: WGConfig, _ iface: String) {
        guard let wg = wgPath, (handshakeAge(iface) ?? .max) > 180 else { return }
        let names = cfg.endpoints.map(VPNEndpoints.stripPort).filter { Prefix($0) == nil }
        guard !names.isEmpty else { return }
        let current = run(wg, ["show", iface, "endpoints"], timeout: 5)
        guard current.status == 0 else { return }
        let inUse = Set(current.out.split(whereSeparator: \.isNewline)
            .compactMap { $0.split(separator: "\t").last.map { VPNEndpoints.stripPort(String($0)) } })
        for name in names {
            let fresh = VPNEndpoints.resolve(name)
            // 解不出來就不動 —— 多半是 DNS 還沒好,不是對方搬家。
            guard !fresh.isEmpty, inUse.isDisjoint(with: fresh) else { continue }
            Log.write("WireGuard「\(cfg.name)」:端點 \(name) 換到 \(fresh.joined(separator: " ")),重新設定")
            if let problem = configure(slug, cfg, iface, wg) { Log.write("!! WireGuard「\(cfg.name)」:\(problem)") }
            return
        }
    }

    static func down(_ slug: String) {
        gate.lock()
        defer { gate.unlock() }
        let name = (try? load(slug)?.get().name) ?? slug
        teardown(slug)
        setEnabled(slug, false)
        Log.write("WireGuard「\(name)」已斷線")
    }

    /// 收掉一條隧道的所有痕跡:路由、resolver、wireguard-go。不改 enabled ——
    /// 呼叫端決定這是「使用者關掉」還是「重建前清場」。
    private static func teardown(_ slug: String) {
        for r in readInstalled(slug) { deleteRoute(r) }
        try? FileManager.default.removeItem(atPath: routesFile(slug))
        removeResolvers(slug)

        if let raw = try? String(contentsOfFile: nameFile(slug), encoding: .utf8) {
            let iface = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            // 名稱檔可能是殘留的:這條當掉之後,utun 編號會被回收給下一個要的人。
            // 另一條我們的隧道正在用同一個編號的話,刪 socket 等於把**它**砍掉 ——
            // 每分鐘的自檢重開這條之前都會先清場,那會變成兩條輪流互砍。
            let claimedByOther = slugs().contains { other in
                other != slug && (try? String(contentsOfFile: nameFile(other), encoding: .utf8))?
                    .trimmingCharacters(in: .whitespacesAndNewlines) == iface
            }
            if claimedByOther {
                try? FileManager.default.removeItem(atPath: nameFile(slug))
                return
            }
            let sock = "\(uapiDir)/\(iface).sock"
            // 先記下是誰開著 socket —— 刪掉之後就查不到了。
            let pids = run("/usr/sbin/lsof", ["-t", sock], timeout: 5).out
                .split(separator: "\n").compactMap { Int32($0.trimmingCharacters(in: .whitespaces)) }
            // wg-quick 的做法:刪 UAPI socket,wireguard-go 會自己收掉介面結束。
            try? FileManager.default.removeItem(atPath: sock)
            for _ in 0..<20 where run("/sbin/ifconfig", [iface], timeout: 5).status == 0 {
                usleep(150_000)
            }
            for pid in pids where kill(pid, 0) == 0 { kill(pid, SIGTERM) }
        }
        try? FileManager.default.removeItem(atPath: nameFile(slug))
    }

    // MARK: - 路由

    /// 這條隧道該有的路由跟實際加過的對帳:多的刪、少的補。每分鐘自檢也會走這裡,
    /// 所以重疊時的「挑活著的那條」會跟著狀況變。
    static func reconcileRoutes(_ slug: String, _ cfg: WGConfig, _ iface: String) {
        gate.lock()
        defer { gate.unlock() }

        let installed = readInstalled(slug)
        let table = RouteTable.parse(run("/usr/sbin/netstat", ["-rn", "-f", "inet"], timeout: 10).out)
        var want: Set<Installed> = []

        for text in cfg.allowedIPs {
            guard let p = Prefix(text) else { continue }

            // scoped 路由一律加:它不影響一般流量的選路,只讓「綁這個介面」的探測找得到路。
            // 沒有它,同一段被別人宣告時,我們連自己這條活不活都量不到。
            want.insert(Installed(kind: "scoped", prefix: p.normalized, via: iface))

            if p.length == 0 {
                // 全隧道:兩個 /1 蓋過預設路由而不取代它(斷線時預設路由還在),
                // 端點本身要走實體閘道,否則握手封包會被導進自己的隧道。
                for half in [p.halves?.0, p.halves?.1].compactMap({ $0 }) {
                    want.insert(Installed(kind: "global", prefix: half.normalized, via: iface))
                }
                if let gw = RelayAuto.identity()?.gateway {
                    for ep in cfg.endpoints {
                        for addr in VPNEndpoints.resolve(VPNEndpoints.stripPort(ep)) where !(Prefix(addr)?.isV6 ?? true) {
                            want.insert(Installed(kind: "host", prefix: "\(addr)/32", via: gw))
                        }
                    }
                }
                continue
            }

            let others = RouteTable.others(for: p, in: table, excluding: iface)
            guard let other = others.first else {
                want.insert(Installed(kind: "global", prefix: p.normalized, via: iface))
                continue
            }

            // 同一段已經有別的介面宣告(實測:Tailscale 的 gw-site1 跟 SITE1 MGMT
            // 都是 10.20.0.0/24)。挑活著的那條,用長一位的兩條前綴壓過去 ——
            // 不刪對方的路由,我們撤掉時它自然恢復。
            guard let (lo, hi) = p.halves else {
                // 「維持現狀」要真的把自己原本那條留下來 —— 不放進 want,下面的對帳就會把它刪掉。
                // 2026-12-15 實測:官方 App 的同名隧道被啟動,帶著同樣四條 /32 上線,
                // 這裡只寫了「維持現狀」卻沒保留,OFFICE 2 的路由被自己刪光,斷線一分鐘。
                if let mine = installed.first(where: { $0.kind == "global" && $0.prefix == p.normalized }) {
                    want.insert(mine)
                }
                WarnOnce.fire("wg:overlap:host:\(p.normalized)",
                              "WireGuard「\(cfg.name)」:\(p.normalized) 已經由 \(other) 宣告,單一主機無法切半,維持現狀")
                continue
            }
            let target = cfg.probeTarget(for: p)
            let choice = OverlapPolicy.choose(oursAlive: alive(target, via: iface),
                                              theirs: other, theirsAlive: alive(target, via: other))
            let via: String?
            switch choice {
            case .ours: via = iface
            case .theirs(let o):
                // 對方的路由本身就是非 scoped 的話它已經在作用,不必再加。
                let theirsActive = table.contains { $0.prefix == p && $0.interface == o && !$0.scoped }
                via = theirsActive ? nil : o
            case .keep:
                // 兩邊都量不到:沿用上一輪的決定,不要猜。
                let previous = installed.first { $0.kind == "global" && $0.prefix == lo.normalized }
                via = previous?.via
            }
            if let via {
                want.insert(Installed(kind: "global", prefix: lo.normalized, via: via))
                want.insert(Installed(kind: "global", prefix: hi.normalized, via: via))
            }
            let label: String
            switch choice {
            case .ours: label = "走 WireGuard(\(iface))"
            case .theirs(let o): label = "走 \(o)(WireGuard 這邊量不到 \(target))"
            case .keep: label = "兩邊都量不到 \(target),維持現狀"
            }
            // 結論變了才寫 log:每分鐘都在跑。
            WarnOnce.retain(prefix: "wg:overlap:\(slug):\(p.normalized):", keys: ["wg:overlap:\(slug):\(p.normalized):\(label)"])
            WarnOnce.fire("wg:overlap:\(slug):\(p.normalized):\(label)",
                          "WireGuard「\(cfg.name)」:\(p.normalized) 跟 \(other) 重疊,\(label)")
        }

        for r in installed.subtracting(want) { deleteRoute(r) }
        var landed = installed.intersection(want)
        for r in want.subtracting(installed) where addRoute(r) { landed.insert(r) }
        if landed != installed { writeInstalled(slug, landed) }
    }

    // MARK: - DNS:只為明訂的網域

    private static func applyResolvers(_ slug: String, _ cfg: WGConfig) {
        guard !cfg.dns.isEmpty, !cfg.domains.isEmpty else { return }
        try? FileManager.default.createDirectory(atPath: resolverDir, withIntermediateDirectories: true)
        let body = "\(resolverMarker)\(slug)\n" + cfg.dns.map { "nameserver \($0)\n" }.joined()
        for domain in cfg.domains {
            let clean = domain.lowercased()
            guard clean.range(of: #"^[a-z0-9]([a-z0-9\-\.]*[a-z0-9])?$"#, options: .regularExpression) != nil
            else { continue }
            let path = "\(resolverDir)/\(clean)"
            // 已經有別人的檔案就不蓋 —— 可能是使用者手寫的。
            if let existing = try? String(contentsOfFile: path, encoding: .utf8),
               !existing.hasPrefix(resolverMarker) {
                WarnOnce.fire("wg:resolver:\(clean)", "WireGuard「\(cfg.name)」:\(path) 不是我們寫的,不覆蓋")
                continue
            }
            try? body.write(toFile: path, atomically: true, encoding: .utf8)
        }
    }

    private static func removeResolvers(_ slug: String) {
        let mine = "\(resolverMarker)\(slug)\n"
        for name in (try? FileManager.default.contentsOfDirectory(atPath: resolverDir)) ?? [] {
            let path = "\(resolverDir)/\(name)"
            if let text = try? String(contentsOfFile: path, encoding: .utf8), text.hasPrefix(mine) {
                try? FileManager.default.removeItem(atPath: path)
            }
        }
    }

    // MARK: - 匯入 / 刪除

    /// payload 是 base64 的 JSON `{"name": ..., "conf": ...}` —— socket 協定是一行一個指令,
    /// 設定檔本身有換行。
    static func importConfig(_ payload: String) -> [String: Any] {
        guard let data = Data(base64Encoded: payload),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: String],
              let conf = json["conf"]
        else { return ["ok": false, "error": "匯入資料格式不對"] }
        let fallback = (json["name"] ?? "tunnel").trimmingCharacters(in: .whitespaces)

        let cfg: WGConfig
        switch WGConfig.parse(conf, fallbackName: fallback.isEmpty ? "tunnel" : fallback) {
        case .success(let c): cfg = c
        case .failure(let e): return ["ok": false, "error": "\(e)"]
        }

        gate.lock()
        defer { gate.unlock() }
        ensureDirs()
        let base = WGConfig.slug(cfg.name)
        var slug = base
        var n = 2
        while FileManager.default.fileExists(atPath: configPath(slug)) {
            slug = "\(base.prefix(29))-\(n)"
            n += 1
        }
        // 顯示名稱寫進檔案,之後列出來才不會變成代號。
        let text = conf.range(of: #"(?m)^\s*#\s*Name\s*="#, options: .regularExpression) != nil
            ? conf : "# Name = \(cfg.name)\n" + conf
        guard FileManager.default.createFile(atPath: configPath(slug), contents: Data(text.utf8),
                                             attributes: [.posixPermissions: 0o600])
        else { return ["ok": false, "error": "寫不進 \(configPath(slug))"] }
        Log.write("WireGuard:匯入「\(cfg.name)」(\(slug))")
        var out = list()
        out["imported"] = slug
        return out
    }

    static func delete(_ slug: String) -> [String: Any] {
        guard valid(slug) else { return ["ok": false, "error": "找不到隧道 \(slug)"] }
        gate.lock()
        defer { gate.unlock() }
        teardown(slug)
        setEnabled(slug, false)
        try? FileManager.default.removeItem(atPath: configPath(slug))
        Log.write("WireGuard:刪除 \(slug)")
        return list()
    }

    static func valid(_ slug: String) -> Bool {
        slug.range(of: slugPattern, options: .regularExpression) != nil
            && FileManager.default.fileExists(atPath: configPath(slug))
    }

    // MARK: - 給 WARP 排除清單

    /// 所有 helper 管理的隧道端點(不論開著與否 —— 跟 scutil 那邊一樣,
    /// 第一次連線前就要排除好,否則第一次握手會被包進 WARP)。
    static func endpoints() -> [VPNEndpoint] {
        var out: [VPNEndpoint] = []
        for slug in slugs() {
            guard case .success(let cfg)? = load(slug) else { continue }
            for ep in cfg.endpoints {
                let host = VPNEndpoints.stripPort(ep)
                out.append(VPNEndpoint(service: "wg:\(cfg.name)", host: host,
                                       addresses: VPNEndpoints.resolve(host)))
            }
        }
        return out
    }

    // MARK: - 監看

    /// 開機或 helper 重啟後:該開的帶起來。wireguard-go 是獨立行程,helper 重啟時
    /// 它還活著 —— 那種就只重新對帳路由,不要砍掉重練(會斷線)。
    static func restore() {
        for slug in enabled().sorted() where valid(slug) {
            gate.lock()
            defer { gate.unlock() }
            guard enabled().contains(slug) else { continue }
            if let problem = up(slug) {
                Log.write("!! 啟動:WireGuard \(slug) 帶不起來 — \(problem)")
            }
        }
    }

    /// 每分鐘:掉了的重開,活著的重新對帳路由(重疊時挑活著的那條)。
    static func supervise() {
        for slug in enabled().sorted() where valid(slug) {
            // 一條一條拿鎖,而且拿到之後重看一次還要不要開。清單是迴圈開始時讀的,
            // 前一條在 ping 或解析的幾秒內,使用者可能剛好關掉這一條 ——
            // 不重看就會把它當成「掉了」又連回去,還順便把開關寫回開。
            gate.lock()
            defer { gate.unlock() }
            guard enabled().contains(slug) else { continue }
            if let iface = interface(of: slug) {
                guard case .success(let cfg)? = load(slug) else { continue }
                // 上線時擋得住官方 App,上線之後擋不住:有人在 App 裡按了連線,同一把金鑰就兩邊搶。
                // 不替使用者斷掉它(那是使用者明確按下去的),但要留下線索 —— 症狀是兩邊時通時不通,
                // 很難聯想到是重複連線。
                if let clash = clashingNEService(cfg) {
                    WarnOnce.fire("wg:clash:\(slug)",
                                  "!! WireGuard「\(cfg.name)」:官方 App 的「\(clash)」也連上同一個端點,同一把金鑰兩邊會互搶 —— 斷開其中一邊")
                } else {
                    WarnOnce.clear("wg:clash:\(slug)")
                }
                followEndpoint(slug, cfg, iface)
                reconcileRoutes(slug, cfg, iface)
            } else if let problem = up(slug) {
                WarnOnce.fire("wg:supervise:\(slug)", "!! WireGuard \(slug) 掉了,重開失敗 — \(problem)")
            } else {
                WarnOnce.clear("wg:supervise:\(slug)")
                Log.write("WireGuard \(slug) 掉了,已重新開起來")
            }
        }
    }

    // MARK: - 狀態

    private static func handshakeAge(_ iface: String) -> Int? {
        guard let wg = wgPath else { return nil }
        let r = run(wg, ["show", iface, "latest-handshakes"], timeout: 5)
        guard r.status == 0 else { return nil }
        let latest = r.out.split(separator: "\n")
            .compactMap { $0.split(separator: "\t").last.flatMap { TimeInterval($0) } }
            .max() ?? 0
        guard latest > 0 else { return nil }
        return Int(Date().timeIntervalSince1970 - latest)
    }

    static func list() -> [String: Any] {
        let on = enabled()
        var items: [[String: Any]] = []
        for slug in slugs() {
            var item: [String: Any] = ["slug": slug, "enabled": on.contains(slug)]
            switch load(slug) {
            case .success(let cfg)?:
                item["name"] = cfg.name
                item["addresses"] = cfg.addresses
                item["allowedIPs"] = cfg.allowedIPs
                item["endpoints"] = cfg.endpoints
                item["domains"] = cfg.domains
            case .failure(let e)?:
                item["name"] = slug
                item["error"] = "\(e)"
            case nil:
                item["name"] = slug
            }
            if let iface = interface(of: slug) {
                item["interface"] = iface
                if let age = handshakeAge(iface) { item["handshakeAge"] = age }
                item["routes"] = readInstalled(slug).filter { $0.kind != "scoped" }
                    .map { "\($0.prefix) → \($0.via)" }.sorted()
            }
            items.append(item)
        }
        return ["ok": true, "tunnels": items,
                "toolsReady": goPath != nil && wgPath != nil]
    }
}
