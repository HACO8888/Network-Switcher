// Sources/Helper/Bypass.swift
// 逐目標自動繞道:執行層。判斷邏輯在 BypassCore.swift。
//
// 兩個來源:
//   主動  監看清單(選單「路由與網域」那份)上的每個目標,定期從各條路量一次。
//   被動  實體介面上跑 tcpdump,看到「握手階段被 reset」或「SYN 沒人回」就列為嫌疑,
//         再從跳板量一次確認,才把它導過去。
//
// 結果依**實體網路**記(閘道|MAC,不含 WARP)—— 直連量到的是那個網路擋不擋,跟 WARP 無關;
// 但決策分 WARP 開與關各一份,因為兩種狀態下的候選路不一樣(見 BypassPolicy)。
//
// 落地:
//   跳板 → bypass-routes.txt,併進 Relay.routes()(介面上標「自動」)。
//   直連 → WARP 開著時才有意義:併進 WARP 排除清單(WARP.desired 的 derpAddresses 那一類)。
//   WARP → 什麼都不做。

import Foundation

enum Bypass {
    static let statePath = "\(Relay.stateDir)/bypass-state.json"
    static let routesPath = "\(Relay.stateDir)/bypass-routes.txt"

    /// 多久重測一次。跟網路清單的釘選一樣:沒有期限的話,被判成「要繞」的目標
    /// 在網路解除封鎖之後也永遠回不來。
    static let recheckAfter: TimeInterval = 24 * 60 * 60
    /// 一輪最多主動量幾個,其餘下一輪 —— 每個目標最壞要等好幾個 6 秒逾時。
    static let perRound = 20
    /// 被動學到的路由上限(每個實體網路)。誤判的代價是那些位址繞遠路,上限讓它有界。
    static let maxPassive = 64
    /// 被動判準的版本。判準改過就加一,舊版學到的整批作廢 —— 它們是錯的判準學來的,
    /// 不清掉的話,修好判準之後那六十幾個誤判還是會一直留在跳板上。
    /// 2:改用四元組與序號認「握手階段」(見 PassiveTracker)。
    static let detectorVersion = 2
    /// 一個網域最多記幾個位址。大型服務每次解析都不同,要累積才導得全,但不能無限長。
    static let maxAddresses = 16
    /// 主動檢查多久跑一輪。每分鐘的自檢只處理被動候選。
    static let activeInterval: TimeInterval = 10 * 60

    struct Entry: Codable, Equatable {
        var host: String
        var port: Int
        /// watch(監看清單)或 passive(被動學到)
        var source: String
        var addresses: [String] = []
        var direct: Bool?
        var warp: Bool?
        var relay: Bool?
        /// WARP 關 / 開 時的決定(BypassRoute 的 rawValue)。nil = 還沒決定,維持原狀。
        var off: String?
        var on: String?
        var checked: Double = 0
        /// 使用者在介面上刪掉自動路由:這段時間內不再自動加回來。
        var suppressedUntil: Double?
        /// 被動學到的是用第幾版的判準。見 detectorVersion。
        var detector: Int?

        func decision(warp: Bool) -> String? { warp ? on : off }
        var suppressed: Bool { (suppressedUntil ?? 0) > Date().timeIntervalSince1970 }
    }

    typealias State = [String: [String: Entry]]

    /// 判斷與落地共用。用 try 不排隊:一輪要量很多東西,已經有一輪在跑時
    /// 再排一輪沒有意義,而且會塞住呼叫它的執行緒(網路變化回呼、自檢)。
    static let gate = NSRecursiveLock()

    // MARK: - 狀態檔

    static func load() -> State {
        guard let data = FileManager.default.contents(atPath: statePath),
              let state = try? JSONDecoder().decode(State.self, from: data) else { return [:] }
        let watch = Set(Relay.watchList().compactMap { BypassTarget.parse($0)?.key })
        return sanitize(state, watchKeys: watch)
    }

    /// 讀進來就先清掉不該存在的判斷。每次讀都做,所以舊版留下的錯誤紀錄不必另外遷移。
    ///
    /// - 監看清單已經刪掉的目標:它的判斷留著的話,路由也會一直留著 —— 刪了卻還在繞。
    /// - 被動學到的只認 WARP 關時的決定。WARP 開著時實體介面上的失敗是 WARP 自己的防漏
    ///   造成的(2026-12-15 實測:WARP 一開,被動偵測就把 8.8.8.8、1.1.1.1 這些
    ///   「SYN 一再沒有回應」的 DNS 伺服器導進跳板),不是網路擋。
    /// - WARP 開著時的「跳板」決定一律作廢:那時 sshuttle 的重導無效(見 BypassPolicy)。
    /// - 被動學到的過期就丟,真的還被擋的話會再學到。原本**沒有任何東西**會讓它過期 ——
    ///   主動重測只看監看清單 —— 所以文件寫的「24 小時重測」對它從來沒成立過,一次誤判就是永久。
    ///   使用者手動移除的那種留到禁止期滿,不然會提早被加回來。
    static func sanitize(_ state: State, watchKeys: Set<String>,
                         now: Double = Date().timeIntervalSince1970) -> State {
        var out: State = [:]
        for (net, entries) in state {
            var kept: [String: Entry] = [:]
            for (k, e) in entries {
                if e.source == "watch", !watchKeys.contains(k) { continue }
                if e.source == "passive" {
                    if e.off == nil || e.detector != detectorVersion { continue }
                    if now - e.checked > recheckAfter, (e.suppressedUntil ?? 0) < now { continue }
                }
                var e = e
                if e.source == "passive" { e.on = nil }
                if e.on == BypassRoute.relay.rawValue { e.on = nil }
                kept[k] = e
            }
            if !kept.isEmpty { out[net] = kept }
        }
        return out
    }

    private static func save(_ state: State) {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? enc.encode(state) else { return }
        try? FileManager.default.createDirectory(atPath: Relay.stateDir, withIntermediateDirectories: true)
        try? data.write(to: URL(fileURLWithPath: statePath), options: .atomic)
    }

    /// 目前生效、由這裡加進跳板的路由。
    static func relayRoutes() -> [String] {
        ((try? String(contentsOfFile: routesPath, encoding: .utf8)) ?? "")
            .split(separator: "\n").map(String.init).filter { Prefix($0) != nil }
    }

    /// 給 WARP 排除清單:WARP 開著時決定「直連」的 **IP 目標**。
    static func directAddresses() -> [String] {
        directEntries().filter { Prefix($0.host) != nil }
            .flatMap(\.addresses).compactMap { Prefix($0)?.normalized }
    }

    /// 給 WARP 排除清單:WARP 開著時決定「直連」的 **網域目標**,照名字排除。
    ///
    /// 不能用解析出來的 IP:大型服務每次解析給的位址不一樣(實測 Gmail 的 MX
    /// 前後兩次解成 .26 與 .27),排除的是上一次那個,連的卻是這一次這個 —— 時通時不通。
    /// `tunnel host add` 由 WARP 自己在解析時處理,不會有這個落差。
    static func directHosts() -> [String] {
        directEntries().filter { Prefix($0.host) == nil }.map(\.host)
    }

    private static func directEntries() -> [Entry] {
        guard let id = RelayAuto.identity() else { return [] }
        return (load()[id.physicalKey] ?? [:]).values.filter { $0.on == BypassRoute.direct.rawValue }
    }

    // MARK: - 量測

    private static func resolveA(_ host: String) -> [String] {
        if Prefix(host) != nil { return [host] }
        let dig = run("/usr/bin/dig", ["+short", "+time=3", "+tries=1", host, "A"], timeout: 10)
        return dig.out.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.range(of: #"^\d+\.\d+\.\d+\.\d+$"#, options: .regularExpression) != nil }
    }

    /// `iface` 有值 = 綁實體介面(量直連),nil = 走預設路由(WARP 開著時就是量 WARP)。
    private static func probeLocal(_ t: BypassTarget, iface: String?) -> Bool {
        if t.usesTLS {
            var args = ["-sS", "-k", "-o", "/dev/null", "-m", "6", "-w", "%{http_code}"]
            if let iface { args += ["--interface", iface] }
            args.append("https://\(t.host):\(t.port)/")
            let r = run("/usr/bin/curl", args, timeout: 12)
            // 有 HTTP 狀態碼就是 TLS 握完了 —— 4xx/5xx 也算通,擋的是連線不是內容。
            return (Int(r.out.trimmingCharacters(in: .whitespacesAndNewlines).suffix(3)) ?? 0) > 0
        }
        var args = ["-z", "-G", "5", "-w", "5"]
        if let iface { args += ["-b", iface] }
        args += [t.host, String(t.port)]
        return run("/usr/bin/nc", args, timeout: 12).status == 0
    }

    /// 在跳板主機上跑的量測。只用 python3 的標準模組:sshuttle 本來就需要它,所以一定有。
    ///
    /// 原本是拼 `curl` 與 `bash -c '</dev/tcp/…'`。Alpine、容器、NAS 常常兩個都沒有,
    /// 那時每個目標都回「不通」,自動繞道從此不會選跳板 —— 而且沒有任何錯誤訊息。
    ///
    /// 整批有一個總期限。`create_connection` 的逾時是**每個位址**各算一次,一個有四個位址的網站
    /// 就要等 24 秒,而外面的 SSH 只等 40 秒 —— 幾個不通的目標就能讓整批連同通的一起作廢。
    ///
    /// 有 ssl 模組就握完 TLS(帶 SNI、不驗憑證,跟本機那邊用 `curl -k` 量的是同一件事);
    /// 沒有的話(精簡版 python)退而求其次只看 TCP 連不連得上。
    static let remoteProbe = """
        import os, socket, sys, threading, time
        try:
            import ssl
        except ImportError:
            ssl = None
        done = {}
        def probe(i, host, port, tls):
            try:
                s = socket.create_connection((host, int(port)), 6)
                s.settimeout(6)
                if tls == "1" and ssl:
                    c = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
                    c.check_hostname = False
                    c.verify_mode = ssl.CERT_NONE
                    s = c.wrap_socket(s, server_hostname=host)
                s.close()
                done[i] = 1
            except Exception:
                pass
        targets = [a.rsplit(",", 2) for a in sys.argv[1:]]
        deadline = time.time() + 8
        for i, a in enumerate(targets):
            j = threading.Thread(target=probe, args=[i] + a)
            j.daemon = True
            j.start()
        while len(done) < len(targets) and threading.active_count() > 1 and time.time() < deadline:
            time.sleep(0.05)
        for i in range(len(targets)):
            print("R %d %d" % (i, done.get(i, 0)))
        sys.stdout.flush()
        os._exit(0)

        """

    /// 在跳板主機上量一批目標,一條 SSH 連線、平行跑。
    ///
    /// 回傳 key → 通不通;SSH 本身失敗回空字典(= 沒量到,不是「都不通」)。
    /// host 已經過 BypassTarget.parse 的嚴格格式檢查,才敢放進遠端的指令列。
    private static func probeRelay(_ targets: [BypassTarget]) -> [String: Bool] {
        guard !targets.isEmpty, !Relay.sshTarget.isEmpty else { return [:] }
        let list = targets.map { "\($0.host),\($0.port),\($0.usesTLS ? 1 : 0)" }
        let r = run("/usr/bin/ssh", Relay.sshOptions + [Relay.sshTarget, "python3", "-"] + list,
                    timeout: 40, input: remoteProbe)
        return parseProbe(r.out, targets)
    }

    static func parseProbe(_ output: String, _ targets: [BypassTarget]) -> [String: Bool] {
        var out: [String: Bool] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            let p = line.split(separator: " ")
            guard p.count == 3, p[0] == "R", let i = Int(p[1]), targets.indices.contains(i) else { continue }
            out[targets[i].key] = p[2] == "1"
        }
        return out
    }

    // MARK: - 主動

    private static let lastActive = Locked<Date?>(nil)
    /// 上一輪主動量測時的網路識別(含 WARP)。跟現在不同就立刻重量,不等十分鐘 ——
    /// 網路變化的回呼不一定接得住(WARP 狀態有快取、回呼也可能撞上正在跑的一輪)。
    private static let lastEvaluatedKey = Locked<String?>(nil)

    /// 平行做完一批,順序照輸入。一個不通的目標要等滿 6 秒逾時,十一個排隊就是一分多鐘;
    /// 那段時間 gate 被佔住,換網路的重新判斷整個被跳過。
    private static func parallel<T, U>(_ items: [T], _ work: @escaping (T) -> U) -> [U] {
        var out = [U?](repeating: nil, count: items.count)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: items.count) { i in
            let r = work(items[i])
            lock.lock()
            out[i] = r
            lock.unlock()
        }
        return out.compactMap { $0 }
    }

    /// - Parameter force: 不管期限,全部重量(使用者按「測試」或剛加監看目標)。
    @discardableResult
    static func evaluate(reason: String, force: Bool = false, only: String? = nil) -> [String] {
        // 使用者按的要等到輪到它,不能因為背景剛好有一輪在跑就默默什麼都沒做。
        if force { gate.lock() } else { guard gate.try() else { return [] } }
        defer { gate.unlock() }
        guard let id = RelayAuto.identity(), !id.interface.isEmpty else { return [] }
        lastActive.value = Date()
        lastEvaluatedKey.value = id.key

        var state = load()
        var net = state[id.physicalKey] ?? [:]
        let now = Date().timeIntervalSince1970

        let targets = Relay.watchList().compactMap(BypassTarget.parse)
            .filter { only == nil || $0.key == only }
        let due = Array(targets.filter { t in
            guard let e = net[t.key] else { return true }
            return force || now - e.checked > recheckAfter || e.decision(warp: id.warp) == nil
        }.prefix(perRound))

        // 正在繞的網域每一輪重新解析,新位址併進去。只記判斷當下那幾個的話,
        // DNS 一輪替,連的就是沒被導的那個 —— 症狀是「明明在繞,卻時通時不通」。
        let dueKeys = Set(due.map(\.key))
        let relayed = targets.filter {
            !dueKeys.contains($0.key) && !$0.isIP
                && net[$0.key]?.decision(warp: id.warp) == BypassRoute.relay.rawValue
        }
        var refreshed = false
        for (t, fresh) in zip(relayed, parallel(relayed) { resolveA($0.host) }) {
            guard var e = net[t.key] else { continue }
            let merged = mergeAddresses(old: e.addresses, fresh: fresh)
            if merged != e.addresses { e.addresses = merged; net[t.key] = e; refreshed = true }
        }
        if refreshed { state[id.physicalKey] = net; save(state) }
        guard !due.isEmpty else { return applyRoutes(id) }

        // 已經被跳板導走的目標,直連量不到(pf 會把綁介面的探測也攔下來)。
        // 期限到了要重量的,先把它們的路由撤下來,量完再決定 ——
        // 不然被判成「要繞」的目標永遠證明不了自己已經不用繞。
        let static_ = Set(Relay.staticRoutes()).compactMap(Prefix.init)
        if Relay.runningPID != nil {
            let current = Set(relayRoutes())
            let mine = due.flatMap { net[$0.key]?.addresses ?? [] }.map { "\($0)/32" }
            let keep = current.subtracting(mine)
            if keep.count != current.count {
                writeRoutes(keep.sorted())
                Relay.syncRoutes()
            }
        }

        let relayRunning = Relay.runningPID != nil
        // nil = 還在種子 / DERP / 手動路由裡,pf 會攔,量到的是跳板不是直連 —— 不量、也不重新決定,
        // 沿用舊的判斷。拿「直連沒量到」去重新選路,會把它判成跳板(實測 DERP 就這樣被誤判過)。
        // WARP 開著時 pf 重導本來就無效,沒有攔截這回事。
        let measured: [(key: String, entry: Entry?)] = parallel(due) { t in
            var e = net[t.key] ?? Entry(host: t.host, port: t.port, source: "watch")
            let addresses = resolveA(t.host)
            // 這一次解不出來不代表沒有位址:清掉的話,正在繞的路由會跟著消失。
            if !addresses.isEmpty { e.addresses = addresses }
            if !id.warp, relayRunning,
               e.addresses.contains(where: { a in static_.contains { $0.contains(a) } }) {
                return (t.key, nil)
            }
            if !id.warp {
                e.direct = probeLocal(t, iface: id.interface)
            } else if e.on == BypassRoute.direct.rawValue {
                // 已經排除在 WARP 外:現在量得到直連了(這正是「先排除再實測」的第二步)。
                e.direct = probeLocal(t, iface: id.interface)
            } else {
                e.warp = probeLocal(t, iface: nil)
            }
            return (t.key, e)
        }
        let results = Dictionary(measured.compactMap { m in m.entry.map { (m.key, $0) } },
                                 uniquingKeysWith: { a, _ in a })
        // 跳板只在 WARP 關著時有用(見 BypassPolicy);直連已經通的也不必問,省一條 SSH。
        let needRelay = id.warp ? [] : due.filter { t in
            guard let e = results[t.key] else { return false }
            return e.direct != true
        }
        let relayResults = probeRelay(needRelay)

        var changed: [String] = []
        for t in due {
            guard var e = results[t.key] else { continue }
            if let r = relayResults[t.key] { e.relay = r }
            // 排除之後實測直連也不通:撤掉排除,這個目標在 WARP 開著時沒有路可走。
            // 不撤的話它會一直佔著排除清單,而且以為自己是「直連」。
            if id.warp, e.on == BypassRoute.direct.rawValue, e.direct == false {
                e.on = nil
                e.checked = now
                net[t.key] = e
                changed.append(t.key)
                Log.write("自動繞道:\(reason) \(t.key) 排除 WARP 後直連也不通,撤回排除")
                continue
            }
            let pick = BypassPolicy.choose(warpOn: id.warp, direct: e.direct,
                                           warp: id.warp ? e.warp : nil, relay: e.relay)
            let before = e.decision(warp: id.warp)
            if let pick {
                if id.warp { e.on = pick.rawValue } else { e.off = pick.rawValue }
            }
            e.checked = now
            if e.decision(warp: id.warp) != before {
                changed.append(t.key)
                Log.write("自動繞道:\(reason) \(t.key) → \(e.decision(warp: id.warp) ?? "不明")"
                          + "(直連 \(fmt(e.direct)) · WARP \(id.warp ? fmt(e.warp) : "關") · 跳板 \(fmt(e.relay)))")
            }
            net[t.key] = e
        }
        state[id.physicalKey] = net
        save(state)
        let added = applyRoutes(id)
        return changed.isEmpty ? [] : added
    }

    /// 新的排前面,舊的留著,總數有上限。內容沒變就原樣回傳(順序不同不算變)。
    static func mergeAddresses(old: [String], fresh: [String]) -> [String] {
        let new = fresh.filter { !old.contains($0) }
        return new.isEmpty ? old : Array((new + old).prefix(maxAddresses))
    }

    private static func fmt(_ b: Bool?) -> String { b.map { $0 ? "通" : "不通" } ?? "沒量" }

    // MARK: - 落地

    private static func writeRoutes(_ routes: [String]) {
        try? FileManager.default.createDirectory(atPath: Relay.stateDir, withIntermediateDirectories: true)
        try? (routes.joined(separator: "\n") + "\n").write(toFile: routesPath, atomically: true, encoding: .utf8)
    }

    /// 依目前網路與 WARP 狀態算出該走跳板的位址,有變才寫檔與重開跳板。回傳新增的路由。
    @discardableResult
    static func applyRoutes(_ id: RelayAuto.Identity) -> [String] {
        let net = load()[id.physicalKey] ?? [:]
        // 已經被種子、DERP 或手動路由涵蓋的不重複加。
        let covered = Relay.staticRoutes().compactMap(Prefix.init)
        var want: Set<String> = []
        for e in net.values where e.decision(warp: id.warp) == BypassRoute.relay.rawValue && !e.suppressed {
            for a in e.addresses where Prefix(a) != nil && !covered.contains(where: { $0.contains(a) }) {
                want.insert("\(a)/32")
            }
        }
        let current = Set(relayRoutes())
        guard want != current else { return [] }
        writeRoutes(want.sorted())
        let plus = want.subtracting(current), minus = current.subtracting(want)
        if !plus.isEmpty { Log.write("自動繞道:跳板路由 +\(plus.sorted().joined(separator: " "))") }
        if !minus.isEmpty { Log.write("自動繞道:跳板路由 -\(minus.sorted().joined(separator: " "))") }
        ensureRelay()
        return want.subtracting(current).sorted()
    }

    /// 有自動繞道的路由,自動政策下就一定要有跳板。
    static func needsRelay() -> Bool { !relayRoutes().isEmpty }

    /// 路由變了之後讓跳板跟上:已經在跑就只換規則(不斷線),該開沒開就開,沒人需要就關。
    private static func ensureRelay() {
        // 整段拿著鎖,而且政策與判斷都在鎖內讀 —— 理由見 RelayAuto.evaluate。
        Relay.processGate.lock()
        defer { Relay.processGate.unlock() }
        switch Relay.policy() {
        case .off, .all:
            return   // 使用者釘死:關掉就是關掉;all 本來就全導
        case .smart:
            Relay.syncRoutes()
        case .auto:
            let verdict = RelayAuto.currentVerdict()
            if needsRelay() || verdict == "blocked" {
                if let problem = Relay.runningPID == nil ? Relay.start(.smart) : Relay.syncRoutes() {
                    Relay.reportStartFailure("自動繞道:需要跳板但開不起來", problem)
                }
            } else if Relay.runningPID != nil {
                // 只有**確定**沒擋才收。判斷過期或還沒測過是「不知道」,收了等於猜它沒擋。
                guard verdict == "open" else { Relay.syncRoutes(); return }
                Relay.stop()
                Log.write("自動繞道:沒有目標需要跳板,網路也沒擋 Tailscale,已關閉跳板")
            }
        }
    }

    /// 監看清單改過之後:不量測,只照現有的判斷重算路由。
    static func refreshRoutes() {
        guard let id = RelayAuto.identity() else { return }
        gate.lock()
        defer { gate.unlock() }
        applyRoutes(id)
    }

    /// 使用者按「清除學到的」:這個網路上被動學到的全部丟掉,從頭來。
    static func clearLearned() -> [String: Any] {
        gate.lock()
        defer { gate.unlock() }
        var state = load()
        let before = state.values.reduce(0) { $0 + $1.values.filter { $0.source == "passive" }.count }
        for (net, entries) in state { state[net] = entries.filter { $0.value.source != "passive" } }
        save(state)
        Log.write("自動繞道:使用者清除被動學到的 \(before) 筆")
        if let id = RelayAuto.identity() { applyRoutes(id) }
        return Relay.classified()
    }

    /// 使用者在介面上刪掉一條自動路由:那個位址 24 小時內不再自動加回來。
    static func suppress(_ cidr: String) -> Bool {
        guard let p = Prefix(cidr), let id = RelayAuto.identity() else { return false }
        gate.lock()
        defer { gate.unlock() }
        var state = load()
        var net = state[id.physicalKey] ?? [:]
        var hit = false
        for (k, e) in net where e.addresses.contains(where: { p.contains($0) }) {
            var e = e
            e.suppressedUntil = Date().timeIntervalSince1970 + recheckAfter
            net[k] = e
            hit = true
        }
        guard hit else { return false }
        state[id.physicalKey] = net
        save(state)
        Log.write("自動繞道:\(cidr) 由使用者移除,24 小時內不再自動加回")
        applyRoutes(id)
        return true
    }

    // MARK: - 被動

    private static let passiveLock = NSLock()
    private nonisolated(unsafe) static var tracker = PassiveTracker()
    private nonisolated(unsafe) static var candidates: [PassiveCandidate] = []
    private nonisolated(unsafe) static var capture: Process?
    private nonisolated(unsafe) static var captureIface: String?
    private nonisolated(unsafe) static var captureLocal: String?
    private nonisolated(unsafe) static var lineBuffer = Data()

    /// 確保 tcpdump 跑在目前的實體介面上。換介面(插拔網路線)就換一支。
    private static func superviseCapture(_ id: RelayAuto.Identity) {
        let tcpdump = "/usr/sbin/tcpdump"
        guard FileManager.default.isExecutableFile(atPath: tcpdump) else { return }
        let local = run("/usr/sbin/ipconfig", ["getifaddr", id.interface], timeout: 5).out
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard Prefix(local) != nil else { return }

        passiveLock.lock()
        let same = capture?.isRunning == true && captureIface == id.interface && captureLocal == local
        passiveLock.unlock()
        if same { return }

        stopCapture()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tcpdump)
        // 只要 SYN、FIN 與 RST:一般資料封包一個都不看,量少、也不碰到內容。
        // `-S` 印絕對序號 —— 判斷「對方送過資料沒有」要拿 RST 的序號跟 SYN-ACK 的比。
        p.arguments = ["-l", "-n", "-tt", "-S", "-i", id.interface,
                       "tcp[tcpflags] & (tcp-syn|tcp-fin|tcp-rst) != 0"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        pipe.fileHandleForReading.readabilityHandler = { h in
            let chunk = h.availableData
            if chunk.isEmpty { h.readabilityHandler = nil; return }
            ingest(chunk, local: local)
        }
        do { try p.run() } catch {
            WarnOnce.fire("bypass:tcpdump", "!! 被動偵測:tcpdump 起不來 — \(error)")
            return
        }
        WarnOnce.clear("bypass:tcpdump")
        passiveLock.lock()
        capture = p
        captureIface = id.interface
        captureLocal = local
        tracker = PassiveTracker()
        passiveLock.unlock()
        Log.write("被動偵測:監看 \(id.interface)(\(local))")
    }

    private static func stopCapture() {
        passiveLock.lock()
        let p = capture
        capture = nil
        captureIface = nil
        lineBuffer.removeAll()
        passiveLock.unlock()
        if let p, p.isRunning { p.terminate() }
    }

    private static func ingest(_ chunk: Data, local: String) {
        passiveLock.lock()
        defer { passiveLock.unlock() }
        lineBuffer.append(chunk)
        while let nl = lineBuffer.firstIndex(of: 0x0A) {
            let line = String(decoding: lineBuffer[lineBuffer.startIndex..<nl], as: UTF8.self)
            lineBuffer.removeSubrange(lineBuffer.startIndex...nl)
            guard let e = TCPDumpLine.parse(line, local: local),
                  !BypassPolicy.ignorable(e.remote),
                  let c = tracker.feed(e) else { continue }
            if !candidates.contains(where: { $0.ip == c.ip && $0.port == c.port }), candidates.count < 200 {
                candidates.append(c)
            }
        }
        // 沒有換行的超長殘渣不是 tcpdump 的正常輸出,丟掉免得無限長大。
        if lineBuffer.count > 65536 { lineBuffer.removeAll() }
    }

    /// 被動候選 → 確認 → 落地。每分鐘最多處理 10 個。
    private static func processCandidates(_ id: RelayAuto.Identity) {
        guard !id.warp else { return }
        passiveLock.lock()
        let batch = Array(candidates.prefix(10))
        candidates.removeFirst(batch.count)
        passiveLock.unlock()
        guard !batch.isEmpty else { return }

        // 這些位址有自己的路,不該被被動偵測改:跳板主機、DERP、VPN 端點、已經在跳板上的。
        var skip = Set<String>()
        skip.formUnion(VPNEndpoints.resolve(Relay.relayHostIP))
        skip.formUnion(Relay.derpAddresses().compactMap { Prefix($0)?.address })
        let routed = Relay.routes().compactMap(Prefix.init)

        var state = load()
        var net = state[id.physicalKey] ?? [:]
        let passiveCount = net.values.filter { $0.source == "passive" }.count
        guard passiveCount < maxPassive else { return }
        let now = Date().timeIntervalSince1970

        let fresh = batch.compactMap { c -> (PassiveCandidate, BypassTarget)? in
            guard let t = BypassTarget.parse("\(c.ip):\(c.port)") else { return nil }
            if skip.contains(c.ip) || routed.contains(where: { $0.contains(c.ip) }) { return nil }
            if let e = net[t.key], e.suppressed || now - e.checked < 30 * 60 { return nil }
            return (c, t)
        }
        guard !fresh.isEmpty else { return }

        // 這條線自己都不穩的時候,什麼都會「SYN 沒人回」。先確認直連的對照組是通的,
        // 不然一次 Wi-Fi 不穩就會把當下連的每個網站都判成被擋。
        guard probeLocal(BypassTarget(host: "www.cloudflare.com", port: 443), iface: id.interface) else { return }

        // SYN 沒人回或被拒的,自己再試一次:可能只是對方剛好掛了一下。
        // 握手階段被 reset 的試了也沒用 —— 我們只有 IP、沒有名稱,而擋的是名稱。
        let toConfirm = zip(fresh, parallel(fresh) { c, _ in
            c.reason != .reset && probeLocal(BypassTarget(host: c.ip, port: c.port), iface: id.interface)
        }).filter { !$0.1 }.map(\.0)
        guard !toConfirm.isEmpty else { return }

        // 被動學到的只有 IP,不知道原本的名稱,所以跳板那邊量的是「不帶 SNI 的 TLS / TCP 連得上」——
        // 只是確認跳板到得了它,被擋的證據已經在 tcpdump 那邊收齊了。
        let relay = probeRelay(toConfirm.map(\.1))

        var learned = 0
        for (c, t) in toConfirm where relay[t.key] == true && passiveCount + learned < maxPassive {
            var e = net[t.key] ?? Entry(host: t.host, port: t.port, source: "passive")
            e.addresses = [c.ip]
            e.relay = true
            e.direct = false
            e.off = BypassRoute.relay.rawValue
            e.detector = detectorVersion
            e.checked = now
            net[t.key] = e
            learned += 1
            let what = switch c.reason {
            case .reset: "握手階段一再被 reset"
            case .timeout: "SYN 一再沒有回應"
            case .refused: "連線一再被拒絕"
            }
            Log.write("被動偵測:\(t.key) \(what),"
                      + "跳板連得上 → 改走跳板")
        }
        guard learned > 0 else { return }
        state[id.physicalKey] = net
        save(state)
        applyRoutes(id)
    }

    // MARK: - 排程

    /// 每分鐘的自檢呼叫。
    static func tick() {
        guard let id = RelayAuto.identity(), !id.interface.isEmpty else { return }
        // WARP 開著時實體介面上的失敗是 WARP 的防漏造成的,不是網路擋 —— 被動偵測整個停掉,
        // 已經收進來的候選也丟掉(它們多半是 WARP 剛連上那幾秒收到的)。
        if id.warp {
            stopCapture()
            passiveLock.lock()
            candidates.removeAll()
            passiveLock.unlock()
        } else {
            superviseCapture(id)
        }
        if gate.try() {
            processCandidates(id)
            gate.unlock()
        }
        if lastEvaluatedKey.value != id.key {
            evaluate(reason: id.warp ? "WARP 連上" : "網路或 WARP 改變")
        } else if lastActive.value.map({ Date().timeIntervalSince($0) > activeInterval }) ?? true {
            evaluate(reason: "定期自檢")
        }
    }

    // MARK: - 給介面

    /// 目標 → 目前的決定(direct / warp / relay)。「路由與網域」視窗靠它說明每個目標走哪條路。
    static func decisions() -> [String: String] {
        guard let id = RelayAuto.identity() else { return [:] }
        return (load()[id.physicalKey] ?? [:]).compactMapValues { $0.decision(warp: id.warp) }
    }
}
