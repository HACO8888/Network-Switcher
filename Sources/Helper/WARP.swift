// Sources/Helper/WARP.swift
// 讓 Cloudflare WARP 的排除清單跟得上這台機器的其他隧道。
//
// WARP 是預設出口。任何**不該**走它的東西 —— 跳板主機的 SSH、每一條 WireGuard 的端點、
// Tailscale 的 IPv6 段與登入主機 —— 都得在它的 split tunnel 排除,否則會變成隧道套隧道:
// 輕則慢,重則像 WireGuard 那樣直接 100% 掉包(2026-09-02 實測)。
//
// 這裡做的是「調和」不是「設定」:每分鐘讀現況、算差集、只補缺的、只移自己加過的。
// 使用者或 WARP 預設放進去的東西(RFC1918、100.64/10)一概不碰、也不記帳 ——
// 記了就會在哪天「不再需要」時被誤刪。
//
// 兩條硬規則,理由都寫在 README「跟 Cloudflare WARP 共存」:
//   1. 跟跳板路由重疊的網段不加。WARP 的排除是用路由切割實作的,
//      會把 sshuttle 的 pf 重導蓋掉 —— IPv4 控制平面就是這樣壞過。
//   2. WARP 自己的解析器不加。導走它的 DNS,WARP 會永遠卡在 Connectivity check failed。

import Foundation

struct WARPSet: Equatable {
    var ranges: Set<String> = []
    var hosts: Set<String> = []
    var fallbacks: Set<String> = []

    var isEmpty: Bool { ranges.isEmpty && hosts.isEmpty && fallbacks.isEmpty }

    /// 逐欄位的集合運算,給「不完整那一輪」組合 ledger 用(WARP.applyIncomplete)。
    func union(_ other: WARPSet) -> WARPSet {
        WARPSet(ranges: ranges.union(other.ranges), hosts: hosts.union(other.hosts),
                fallbacks: fallbacks.union(other.fallbacks))
    }
    func intersection(_ other: WARPSet) -> WARPSet {
        WARPSet(ranges: ranges.intersection(other.ranges), hosts: hosts.intersection(other.hosts),
                fallbacks: fallbacks.intersection(other.fallbacks))
    }
}

enum WARP {
    static let cli = "/usr/local/bin/warp-cli"
    static let ledgerPath = "\(Relay.stateDir)/warp-excludes.txt"

    /// Tailscale 的 IPv6:sshuttle 只送 IPv4 路由,這幾段沒人跟它搶,排除是安全的。
    static let tailscaleRanges = ["fd7a:115c:a1e0::/48", "2606:b740:49::/48", "2606:b740:1::/48"]
    static let tailscaleHosts = ["controlplane.tailscale.com", "login.tailscale.com",
                                 "log.tailscale.com", "api.tailscale.com"]
    /// 消費者版的 fallback 只收網域,沒有「指到哪台」—— 落到系統解析器,
    /// 而 Tailscale 起來時系統本來就有 ts.net → 100.100.100.100 的 scoped resolver。
    static let fallbackDomains = ["ts.net"]
    /// WARP 的 DoH 解析器。見檔頭第 2 條。
    static let resolverGuard = ["162.159.36.1/32", "162.159.46.1/32",
                                "2606:4700:4700::1111/128", "2606:4700:4700::1001/128"]

    // MARK: - 解析 warp-cli 的輸出

    static func parseAccountType(_ registrationShow: String) -> String? {
        value(after: "Account type:", in: registrationShow)
    }

    /// `warp-cli settings` 有一行 `Exclude mode, with hosts/ips:` 或 `Include mode, ...`。
    /// Include 模式下 add-range 的語意整個相反(變成「只走 WARP 的清單」),所以必須分辨。
    static func parseIsExcludeMode(_ settings: String) -> Bool? {
        if settings.contains("Exclude mode") { return true }
        if settings.contains("Include mode") { return false }
        return nil
    }

    static func parseConnected(_ status: String) -> Bool? {
        guard let s = value(after: "Status update:", in: status) else { return nil }
        return s.hasPrefix("Connected")
    }

    /// `tunnel ip list` / `tunnel host list` / `dns fallback list` 都是「一行標題、之後每行縮排一項」,
    /// CLI 加的會帶 ` (CLI exclude)`。
    static func parseListSection(_ output: String) -> Set<String> {
        var out: Set<String> = []
        for line in output.split(separator: "\n") {
            guard line.hasPrefix(" ") || line.hasPrefix("\t") else { continue }
            var item = line.trimmingCharacters(in: .whitespaces)
            if let paren = item.range(of: " (") { item = String(item[..<paren.lowerBound]) }
            if !item.isEmpty { out.insert(item) }
        }
        return out
    }

    private static func value(after key: String, in text: String) -> String? {
        for line in text.split(separator: "\n") where line.contains(key) {
            let v = line.replacingOccurrences(of: key, with: "").trimmingCharacters(in: .whitespaces)
            if !v.isEmpty { return v }
        }
        return nil
    }

    // MARK: - 期望集合

    /// 回傳期望集合,以及因為兩條硬規則被丟掉的項目(呼叫端要 log)。
    static func desired(endpoints: [VPNEndpoint], relayHost: String,
                        relayRoutes: [String]) -> (set: WARPSet, dropped: [String]) {
        var set = WARPSet(ranges: Set(tailscaleRanges.compactMap { Prefix($0)?.normalized }),
                          hosts: Set(tailscaleHosts), fallbacks: Set(fallbackDomains))
        var dropped: [String] = []
        let blocked = relayRoutes.compactMap(Prefix.init) + resolverGuard.compactMap(Prefix.init)

        var candidates = endpoints.flatMap(\.addresses)
        if !relayHost.isEmpty { candidates.append(relayHost) }
        for text in candidates {
            guard let p = Prefix(text) else { continue }
            if blocked.contains(where: { $0.overlaps(p) }) {
                dropped.append(p.normalized)
            } else {
                set.ranges.insert(p.normalized)
            }
        }
        return (set, dropped)
    }

    // MARK: - 差集

    /// add    = 期望有、現況沒有
    /// remove = 記帳上有、期望已經沒有、而且現況還在(別對不存在的東西下 remove)
    /// ledger = 執行完之後該記住的:就是期望集合本身(包含原本就在、這次「採用」的)
    static func plan(desired: WARPSet, current: WARPSet, ledger: WARPSet)
        -> (add: WARPSet, remove: WARPSet, ledger: WARPSet) {
        let add = WARPSet(ranges: desired.ranges.subtracting(current.ranges),
                          hosts: desired.hosts.subtracting(current.hosts),
                          fallbacks: desired.fallbacks.subtracting(current.fallbacks))
        let remove = WARPSet(
            ranges: ledger.ranges.subtracting(desired.ranges).intersection(current.ranges),
            hosts: ledger.hosts.subtracting(desired.hosts).intersection(current.hosts),
            fallbacks: ledger.fallbacks.subtracting(desired.fallbacks).intersection(current.fallbacks))
        return (add, remove, desired)
    }

    /// incomplete 那一輪把 remove 清空:desired 少一項不代表「不再需要」,
    /// 可能只是這輪資訊不完整(DNS、relay.conf、scutil 任一讀失敗)。加是安全的(下一輪重算),
    /// 刪不是 —— 刪掉端點排除等於把它包回 WARP,而那正是本來要防的事。
    ///
    /// ledger 也要跟著調整:`plan` 算出來的 ledger 就是 desired,但 desired 這輪漏了一項,
    /// 若照原樣寫入 ledger,下一輪就會把「其實還在、只是這輪沒看到」的項目判定成「該刪」——
    /// 所以把 ledger 補回「原本記帳上有、現況也還在」的那部分(ledger ∩ current);
    /// 現況已經不在的不補,免得復活一個其實已經被使用者手動清掉的項目。
    static func applyIncomplete(_ step: (add: WARPSet, remove: WARPSet, ledger: WARPSet),
                                incomplete: Bool, ledger: WARPSet, current: WARPSet)
        -> (add: WARPSet, remove: WARPSet, ledger: WARPSet) {
        guard incomplete else { return step }
        var result = step
        result.remove = WARPSet()
        result.ledger = result.ledger.union(ledger.intersection(current))
        return result
    }

    // MARK: - 記帳:只移除自己加過的

    /// 一行一項:`range <cidr>` / `host <name>` / `fallback <domain>`。
    static func encodeLedger(_ set: WARPSet) -> String {
        var lines = ["# helper 加進 WARP 排除清單的項目。只有這裡列的會被 helper 移除。"]
        lines += set.ranges.sorted().map { "range \($0)" }
        lines += set.hosts.sorted().map { "host \($0)" }
        lines += set.fallbacks.sorted().map { "fallback \($0)" }
        return lines.joined(separator: "\n") + "\n"
    }

    static func decodeLedger(_ text: String) -> WARPSet {
        var set = WARPSet()
        for raw in text.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            switch parts[0] {
            case "range": set.ranges.insert(parts[1])
            case "host": set.hosts.insert(parts[1])
            case "fallback": set.fallbacks.insert(parts[1])
            default: continue
            }
        }
        return set
    }

    private static func readLedger() -> WARPSet {
        decodeLedger((try? String(contentsOfFile: ledgerPath, encoding: .utf8)) ?? "")
    }

    private static func writeLedger(_ set: WARPSet) {
        try? FileManager.default.createDirectory(atPath: Relay.stateDir, withIntermediateDirectories: true)
        try? encodeLedger(set).write(toFile: ledgerPath, atomically: true, encoding: .utf8)
    }

    // MARK: - 調和

    /// 只 log 一次的事:Team 帳號、Include 模式、讀不到前提條件。每分鐘重複同一句只會淹掉別的訊息。
    /// 「讀不到」那幾把 key(`unreadable:*`)在讀成功時會被 reconcile 移除,讓訊息在復原之後還能再響一次。
    private nonisolated(unsafe) static var warnedOnce: Set<String> = []
    private static func warnOnce(_ key: String, _ message: String) {
        guard !warnedOnce.contains(key) else { return }
        warnedOnce.insert(key)
        Log.write(message)
    }

    /// 自我檢查執行緒跟網路變化 callback 都會叫 reconcile(),沒有這把鎖兩輪疊在一起
    /// 會對 warp-cli 下重複的 add/remove,還可能各自觸發一次 connect。
    private static let gate = NSLock()

    static func reconcile(reason: String) {
        gate.lock()
        defer { gate.unlock() }

        guard FileManager.default.isExecutableFile(atPath: cli) else { return }

        // 先決條件。任何一個讀不到就不動 —— 不是「不確定,先加加看」。
        let registration = run(cli, ["--accept-tos", "registration", "show"], timeout: 15)
        guard let account = parseAccountType(registration.out) else {
            warnOnce("unreadable:registration", "\(reason):讀不到 WARP 註冊狀態,排除清單不動")
            return
        }
        warnedOnce.remove("unreadable:registration")
        guard account == "Free" else {
            warnOnce("team", "WARP 帳號是 \(account),本機 warp-cli 改不動排除清單;請照 README 在 Zero Trust 後台設")
            return
        }
        let settings = run(cli, ["--accept-tos", "settings"], timeout: 15)
        guard let exclude = parseIsExcludeMode(settings.out) else {
            warnOnce("unreadable:mode", "\(reason):讀不到 WARP split tunnel 模式,排除清單不動")
            return
        }
        warnedOnce.remove("unreadable:mode")
        guard exclude else {
            warnOnce("include", "WARP 是 Include 模式,add-range 的語意相反,helper 不碰它")
            return
        }

        // 現況。三個清單任何一個讀失敗就整輪放棄,免得對一半的資料算差集。
        let ipList = run(cli, ["--accept-tos", "tunnel", "ip", "list"], timeout: 15)
        let hostList = run(cli, ["--accept-tos", "tunnel", "host", "list"], timeout: 15)
        let fbList = run(cli, ["--accept-tos", "dns", "fallback", "list"], timeout: 15)
        guard ipList.status == 0, hostList.status == 0, fbList.status == 0 else {
            warnOnce("unreadable:lists", "\(reason):warp-cli 清單讀取失敗,排除清單不動")
            return
        }
        warnedOnce.remove("unreadable:lists")
        // warp-cli 印的網段可能沒帶前綴長度或用不同寫法;統一成 normalized 再比。
        let current = WARPSet(
            ranges: Set(parseListSection(ipList.out).map { Prefix($0)?.normalized ?? $0 }),
            hosts: parseListSection(hostList.out),
            fallbacks: parseListSection(fbList.out))

        // 看不完整的那一輪不刪東西。desired 少一項不代表「不再需要」——
        // 可能只是這輪 DNS 不健康、relay.conf 讀不到、或 scutil 失敗。
        // 加是安全的(下一輪會重算),刪不是:刪掉端點排除等於把它包回 WARP,
        // 而那正是本來要防的事。設定真的被刪掉時 list 仍會成功,移除照常發生。
        let discovered = VPNEndpoints.discover()
        let relayHost = Relay.relayHostIP
        let incomplete = discovered == nil
            || (discovered ?? []).contains { $0.addresses.isEmpty }
            || relayHost.isEmpty
        let (want, dropped) = desired(endpoints: discovered ?? [], relayHost: relayHost, relayRoutes: Relay.routes())
        for d in dropped { warnOnce("drop:\(d)", "\(d) 跟跳板路由或 WARP 解析器重疊,不加進 WARP 排除") }

        let ledgerRead = readLedger()
        var step = plan(desired: want, current: current, ledger: ledgerRead)
        if incomplete {
            // 只在真的會刪東西時才提,不然這句話會跟著「這輪本來就沒事做」每分鐘一起吵。
            if !step.remove.isEmpty { Log.write("\(reason):端點資訊不完整,這輪只加不刪") }
            step = applyIncomplete(step, incomplete: incomplete, ledger: ledgerRead, current: current)
        }

        if step.add.isEmpty && step.remove.isEmpty {
            // 沒變更也要把「採用」寫進帳,否則原本就存在的項目永遠管不到。
            // 但 ledger 沒變就別重寫檔案 —— 這是每分鐘都會跑的路徑。
            if step.ledger != ledgerRead { writeLedger(step.ledger) }
            return
        }

        // 改設定前記下連線狀態。改完 WARP 有時斷、有時不斷(同一天兩種都遇過),
        // 所以原本連著的一律 connect —— 對已連線的 WARP 它是無害的。
        let connected = parseConnected(run(cli, ["--accept-tos", "status"], timeout: 15).out)
        if connected == nil { Log.write("\(reason):讀不到 WARP 連線狀態,改完設定不會自動重連") }
        let wasConnected = connected ?? false

        var failed = false
        func apply(_ args: [String], _ label: String) {
            let r = run(cli, ["--accept-tos"] + args, timeout: 20)
            if r.status == 0 { Log.write("WARP 排除清單:\(label)") }
            else { failed = true; Log.write("WARP 排除清單:\(label) 失敗 — \(r.out.prefix(120))") }
        }
        for r in step.add.ranges.sorted() { apply(["tunnel", "ip", "add-range", r], "加 \(r)") }
        for h in step.add.hosts.sorted() { apply(["tunnel", "host", "add", h], "加主機 \(h)") }
        for f in step.add.fallbacks.sorted() { apply(["dns", "fallback", "add", f], "加 fallback \(f)") }
        for r in step.remove.ranges.sorted() { apply(["tunnel", "ip", "remove-range", r], "移除 \(r)") }
        for h in step.remove.hosts.sorted() { apply(["tunnel", "host", "remove", h], "移除主機 \(h)") }
        for f in step.remove.fallbacks.sorted() { apply(["dns", "fallback", "remove", f], "移除 fallback \(f)") }

        // 有任何一條失敗就不更新帳:下一輪會再試,而且不會把「以為加了」記成「加了」。
        if !failed, step.ledger != ledgerRead { writeLedger(step.ledger) }

        if wasConnected {
            let r = run(cli, ["--accept-tos", "connect"], timeout: 20)
            Log.write(r.status == 0 ? "WARP 設定改過,已重新連線" : "WARP 重新連線失敗 — \(r.out.prefix(120))")
        }
    }
}
