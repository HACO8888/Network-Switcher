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
// 兩條硬規則,理由都寫在 docs/internals.md「跟 Cloudflare WARP 共存」:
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
    func subtracting(_ other: WARPSet) -> WARPSet {
        WARPSet(ranges: ranges.subtracting(other.ranges), hosts: hosts.subtracting(other.hosts),
                fallbacks: fallbacks.subtracting(other.fallbacks))
    }
}

enum WARP {
    static let cli = "/usr/local/bin/warp-cli"
    static let ledgerPath = "\(Relay.stateDir)/warp-excludes.txt"

    /// Tailscale 的 IPv6:sshuttle 只送 IPv4 路由,這幾段沒人跟它搶,排除是安全的。
    static let tailscaleRanges = ["fd7a:115c:a1e0::/48", "2606:b740:49::/48", "2606:b740:1::/48"]
    /// 主機排除**故意**不過「跟跳板路由重疊就丟掉」那道防護,雖然
    /// `controlplane.tailscale.com` 正好解在 `192.200.0.0/24` 裡面。
    ///
    /// 兩者不是同一種東西:`tunnel host add` 是**照名字**排除的,WARP 不會為它
    /// 切一組 `/32` 路由出來,所以不會蓋掉 sshuttle 的 pf 重導 —— 那道防護要防的是
    /// `add-range` 的路由切割(見檔頭第 1 條)。而且這四條正是 README 從第一天起
    /// 就要求手動加的東西。真把它們送進 range 防護,四條會被一次丟光,
    /// 等於把這節功能整個關掉。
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

    // MARK: - 連線狀態(給網路識別用)

    private static let stateLock = NSLock()
    private nonisolated(unsafe) static var lastKnownConnected = false
    private nonisolated(unsafe) static var stateReadAt: Date?
    private static let stateTTL: TimeInterval = 15

    /// WARP 現在連著嗎 —— 給 `RelayAuto.Identity` 當鍵的一部分。
    ///
    /// **讀不到就沿用上一次讀到的值**,從沒讀到過當成關。這裡不能回 nil 讓呼叫端
    /// 自己處理:識別一變,evaluate 就會停跳板、重新偵測,warp-cli 偶爾逾時一次
    /// 就等於砍斷一次所有經跳板的連線。不知道的時候,正確的動作是當作沒變。
    ///
    /// 有快取:`status()` 每十秒經過 `currentVerdict()` → `identity()` 一次,
    /// 而 socket 迴圈是單執行緒的,不能每次都等一個外部指令。
    /// 網路剛變的時候呼叫:WARP 連上/斷開本身就是一次網路變更,
    /// 這時候快取裡的值一定是舊的。2026-12-15 實測:WARP 連上 2 秒後的判斷
    /// 讀到快取的「關」,自動繞道以為什麼都沒變,要等十分鐘後的定期量測才補上。
    static func invalidateState() {
        stateLock.lock()
        stateReadAt = nil
        stateLock.unlock()
        stateDisplay.invalidate()
    }

    static func connectedForIdentity() -> Bool {
        stateLock.lock()
        if let at = stateReadAt, Date().timeIntervalSince(at) < stateTTL {
            defer { stateLock.unlock() }
            return lastKnownConnected
        }
        stateLock.unlock()

        // 子行程在鎖外面跑 —— 鎖住等 warp-cli 的話,其他執行緒會跟著排隊。
        var fresh: Bool?
        if FileManager.default.isExecutableFile(atPath: cli) {
            fresh = parseConnected(runAsUser(cli, ["--accept-tos", "status"], timeout: 8).out)
        } else {
            fresh = false   // 沒裝 WARP 是確定的答案,不是讀不到
        }

        stateLock.lock()
        defer { stateLock.unlock() }
        if let fresh { lastKnownConnected = fresh }
        stateReadAt = Date()
        return lastKnownConnected
    }

    /// 給選單顯示:absent / on / off。
    static func displayState() -> String { stateDisplay.get() }
    private static let stateDisplay = Cached(ttl: 10) { () -> String in
        guard FileManager.default.isExecutableFile(atPath: cli) else { return "absent" }
        return connectedForIdentity() ? "on" : "off"
    }

    /// 使用者最後一次是在選單上把 WARP 關掉的。調和排除清單可能要一兩分鐘,改完會把 WARP
    /// 連回來 —— 這段時間使用者關掉它的話,那句 connect 就是在跟使用者作對。
    private static let userTurnedOff = Locked(false)

    /// 使用者在選單上開關 WARP。
    static func setConnected(_ on: Bool) -> [String: Any] {
        guard FileManager.default.isExecutableFile(atPath: cli) else {
            return ["ok": false, "error": "沒有安裝 Cloudflare WARP"]
        }
        userTurnedOff.value = !on
        return Activity.during(on ? "正在連上 WARP" : "正在中斷 WARP") {
            let r = runAsUser(cli, ["--accept-tos", on ? "connect" : "disconnect"], timeout: 20)
            guard r.status == 0 else {
                return ["ok": false, "error": "WARP:\(r.out.trimmingCharacters(in: .whitespacesAndNewlines).prefix(160))"]
            }
            // 指令回來只代表「收到了」。等它真的換狀態再回,開關才不會自己彈回去。
            for _ in 0..<20 {
                invalidateState()
                if connectedForIdentity() == on { break }
                usleep(500_000)
            }
            Log.write(on ? "WARP 由使用者連上" : "WARP 由使用者中斷")
            return ["ok": true, "warp": connectedForIdentity() ? "on" : "off"]
        }
    }

    // MARK: - 期望集合

    /// 回傳期望集合,以及因為兩條硬規則被丟掉的項目(呼叫端要 log)。
    ///
    /// `relayAddresses` 收的是**已經解析好的 IP**,不是主機名。跳板可以用主機名設定
    /// (`config.sh` 的 `RELAY_HOST` 不保證是 IP),而 Prefix() 對主機名回 nil ——
    /// 原本直接把 relayHost 丟進來的寫法會靜默跳過它,跳板的 SSH 於是被包進 WARP,
    /// 更糟的是下一輪 desired 少了那條、ledger 裡卻記著,就變成一次**刪除**。
    ///
    /// `derpAddresses`(DERP 節點)**不過**「跟跳板路由重疊就丟掉」那道防護,只過解析器防護。
    /// 那道防護保護的是「WARP 關著、跳板在導」的情況 —— 但 WARP 關著時排除清單根本不起作用;
    /// 而 WARP 開著時跳板對 DERP 本來就無能為力:tailscaled 綁實體介面連 DERP,
    /// 沒排除的目的地會被 WARP 在 socket 層直接拒絕(2026-12-15 實測 1 ms 就 refused),
    /// 封包根本到不了 pf。排除之後實測是直連(connect 22–35 ms,不是本機 sshuttle 的 0 ms)。
    /// 所以 DERP 的兩條路是分開的:WARP 關 → 跳板;WARP 開 → 排除後直連。
    ///
    /// `extraHosts`:自動繞道在 WARP 開著時判定「直連」的網域,照名字排除(理由見 Bypass.directHosts)。
    static func desired(endpoints: [VPNEndpoint], relayAddresses: [String],
                        relayRoutes: [String], derpAddresses: [String] = [],
                        extraHosts: [String] = [])
        -> (set: WARPSet, dropped: [String]) {
        var set = WARPSet(ranges: Set(tailscaleRanges.compactMap { Prefix($0)?.normalized }),
                          hosts: Set(tailscaleHosts).union(extraHosts), fallbacks: Set(fallbackDomains))
        var dropped: [String] = []
        let resolvers = resolverGuard.compactMap(Prefix.init)
        let blocked = relayRoutes.compactMap(Prefix.init) + resolvers

        let candidates = endpoints.flatMap(\.addresses) + relayAddresses
        for text in candidates {
            guard let p = Prefix(text) else { continue }
            if blocked.contains(where: { $0.overlaps(p) }) {
                dropped.append(p.normalized)
            } else {
                set.ranges.insert(p.normalized)
            }
        }
        for text in derpAddresses {
            guard let p = Prefix(text) else { continue }
            if resolvers.contains(where: { $0.overlaps(p) }) {
                dropped.append(p.normalized)
            } else {
                set.ranges.insert(p.normalized)
            }
        }
        return (set, dropped)
    }

    /// 這一輪的前提資訊夠不夠完整。不夠就只加不刪(理由見 applyIncomplete)。
    ///
    /// 抽成純函式是因為它是整段調和裡**最危險**的一個判斷:回錯 false,
    /// 一次暫時的讀取失敗就會把還在用的排除項目刪掉,而那正好是 WARP 搶走路由、
    /// 最需要排除還留著的時候。純函式才測得到每一條分支。
    ///
    /// - `discovered == nil`:scutil 這輪問不到,跟「問到了、沒有 VPN 設定」(`[]`)不同。
    ///   後者是完整的,零條 VPN 設定加上解得到的跳板就是完整的一輪。
    /// - 任何一條端點解不出位址:那一條這輪缺席,不能拿來當「不再需要」的證據。
    /// - `relayHost` 空:relay.conf 讀不到(600 root-only,或還沒設)。
    /// - `relayHost` 有、`relayAddresses` 空:主機名這輪解不出來 —— 同樣是缺席,不是消失。
    static func isIncomplete(discovered: [VPNEndpoint]?, relayHost: String,
                             relayAddresses: [String]) -> Bool {
        guard let discovered else { return true }
        if discovered.contains(where: { $0.addresses.isEmpty }) { return true }
        if relayHost.isEmpty { return true }
        if relayAddresses.isEmpty { return true }
        return false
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

    /// 把「理想的帳」修正成「實際落地的帳」。
    ///
    /// 原本是「有任何一條 warp-cli 失敗就整份不寫」。那條規則對**暫時**的失敗是對的,
    /// 對**永久**的失敗是災難:只要有一項 warp-cli 永遠拒絕(打錯字的網段、
    /// 某個版本不收的寫法),帳就從此再也寫不進去 —— 其他所有項目的「採用」與「退場」
    /// 全部凍結,而且完全看不出來,因為 helper 每分鐘照跑、什麼都沒說。
    ///
    /// 改成逐項記帳:
    /// - `ideal`(= plan 算出來、必要時經 applyIncomplete 調和過的 ledger)是基準,
    ///   它已經包含「本來就在、這次採用」的項目 —— 那是不能丟的,丟了就永遠管不到。
    /// - 加失敗的不記:沒真的加成功就別宣稱擁有它,下一輪 desired 還在、現況還是沒有,
    ///   自然會再試一次。
    /// - 刪失敗的要留著:它還在現況裡,帳上不留就變成一條「自己加的、卻再也認不出來」
    ///   的孤兒,永遠清不掉。留著下一輪就會再刪一次。
    static func ledgerAfterApply(ideal: WARPSet, failedAdds: WARPSet,
                                 failedRemoves: WARPSet, ledgerRead: WARPSet) -> WARPSet {
        ideal.subtracting(failedAdds).union(failedRemoves.intersection(ledgerRead))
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

    /// 「讀不到前提條件」那三把 key 的重播間隔:每壓 60 次再響一次。
    ///
    /// 自檢是 60 秒一輪,所以大約一小時一次。這三條跟 Team 帳號 / Include 模式不同 ——
    /// 那兩種是「本來就不該由 helper 管」,講一次就夠;讀不到卻是**壞掉**:
    /// reconcile 從那一刻起什麼都不做,排除清單停止維護,而外表跟「一切正常」一模一樣。
    /// 只講一次的話,這種安靜的長期停擺在 log 裡只留一行,幾小時後就被輪替掉了。
    private static let unreadableReplay = 60

    /// 自我檢查執行緒跟網路變化 callback 都會叫 reconcile(),沒有這把鎖兩輪疊在一起
    /// 會對 warp-cli 下重複的 add/remove,還可能各自觸發一次 connect。
    private static let gate = NSLock()

    static func reconcile(reason: String) {
        // 拿不到就直接走人,不排隊。已經有一輪在跑,代表該做的事正在被做,
        // 這一輪正確的動作是什麼都不做 —— 下一次自檢只有 60 秒之遙。
        //
        // 排隊(lock())是不行的:網路變化的 callback 跑在 dispatch 的執行緒上,
        // 而一輪 reconcile 要打十幾次 warp-cli,每次逾時 15–20 秒。網路一抖動
        // 連串 callback 就會一個個卡在這裡,把 thread pool 佔滿。
        guard gate.try() else { return }
        defer { gate.unlock() }

        guard FileManager.default.isExecutableFile(atPath: cli) else { return }

        // 先決條件。任何一個讀不到就不動 —— 不是「不確定,先加加看」。
        let registration = runAsUser(cli, ["--accept-tos", "registration", "show"], timeout: 15)
        guard let account = parseAccountType(registration.out) else {
            WarnOnce.fire("unreadable:registration", "\(reason):讀不到 WARP 註冊狀態,排除清單不動",
                          every: unreadableReplay)
            return
        }
        WarnOnce.clear("unreadable:registration")
        guard account == "Free" else {
            WarnOnce.fire("team", "WARP 帳號是 \(account),本機 warp-cli 改不動排除清單;請照 docs/internals.md 在 Zero Trust 後台設")
            return
        }
        let settings = runAsUser(cli, ["--accept-tos", "settings"], timeout: 15)
        guard let exclude = parseIsExcludeMode(settings.out) else {
            WarnOnce.fire("unreadable:mode", "\(reason):讀不到 WARP split tunnel 模式,排除清單不動",
                          every: unreadableReplay)
            return
        }
        WarnOnce.clear("unreadable:mode")
        guard exclude else {
            WarnOnce.fire("include", "WARP 是 Include 模式,add-range 的語意相反,helper 不碰它")
            return
        }

        // 現況。三個清單任何一個讀失敗就整輪放棄,免得對一半的資料算差集。
        let ipList = runAsUser(cli, ["--accept-tos", "tunnel", "ip", "list"], timeout: 15)
        let hostList = runAsUser(cli, ["--accept-tos", "tunnel", "host", "list"], timeout: 15)
        let fbList = runAsUser(cli, ["--accept-tos", "dns", "fallback", "list"], timeout: 15)
        guard ipList.status == 0, hostList.status == 0, fbList.status == 0 else {
            WarnOnce.fire("unreadable:lists", "\(reason):warp-cli 清單讀取失敗,排除清單不動",
                          every: unreadableReplay)
            return
        }
        WarnOnce.clear("unreadable:lists")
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
        // 跳板主機不保證是 IP —— config.sh 的 RELAY_HOST 可以寫主機名。
        // 走同一支 resolve():IP 直接原樣過,主機名才問 dscacheutil(有逾時)。
        let relayHost = Relay.relayHostIP
        let relayAddresses = relayHost.isEmpty ? [] : VPNEndpoints.resolve(relayHost)
        if !relayHost.isEmpty, relayAddresses.isEmpty {
            WarnOnce.fire("relay:unresolved:\(relayHost)",
                          "跳板主機 \(relayHost) 解析不到,這輪不動排除清單裡的它")
        } else {
            WarnOnce.clear("relay:unresolved:\(relayHost)")
        }
        // 自動繞道在 WARP 開著時判定「直連」的目標,跟 DERP 是同一類:要繞過 WARP 才通。
        let derp = Relay.derpAddresses() + Bypass.directAddresses()
        // 裝了 Tailscale 卻連快取都沒有 DERP 清單:這輪缺席,不是「不再需要」。
        let derpMissing = Relay.tailscalePath != nil && derp.isEmpty
        let incomplete = isIncomplete(discovered: discovered, relayHost: relayHost,
                                      relayAddresses: relayAddresses) || derpMissing
        let (want, dropped) = desired(endpoints: discovered ?? [], relayAddresses: relayAddresses,
                                      relayRoutes: Relay.routes(), derpAddresses: derp,
                                      extraHosts: Bypass.directHosts())
        for d in dropped { WarnOnce.fire("drop:\(d)", "\(d) 跟跳板路由或 WARP 解析器重疊,不加進 WARP 排除") }

        let ledgerRead = readLedger()
        var step = plan(desired: want, current: current, ledger: ledgerRead)
        if incomplete {
            // 只在真的會刪東西時才提,不然這句話會跟著「這輪本來就沒事做」每分鐘一起吵。
            // 就算真的會刪,Surfshark 這種**永遠**不完整的設定也會讓它每分鐘響一次 ——
            // 所以再包一層 warn-once,完整的那一輪清掉鍵,狀況再發生時還響得出來。
            if !step.remove.isEmpty {
                WarnOnce.fire("incomplete", "\(reason):端點資訊不完整,這輪只加不刪")
            }
            step = applyIncomplete(step, incomplete: incomplete, ledger: ledgerRead, current: current)
        } else {
            WarnOnce.clear("incomplete")
        }

        if step.add.isEmpty && step.remove.isEmpty {
            // 沒變更也要把「採用」寫進帳,否則原本就存在的項目永遠管不到。
            // 但 ledger 沒變就別重寫檔案 —— 這是每分鐘都會跑的路徑。
            if step.ledger != ledgerRead { writeLedger(step.ledger) }
            // 這輪沒有任何項目要動,代表上一輪失敗過的項目要嘛成功了、要嘛已經不需要,
            // 抑制計數該歸零,不然它哪天又回來又失敗,就再也不會有第一聲。
            WarnOnce.retain(prefix: "apply:", keys: [])
            return
        }

        // 改設定前記下連線狀態。改完 WARP 有時斷、有時不斷(同一天兩種都遇過),
        // 所以原本連著的一律 connect —— 對已連線的 WARP 它是無害的。
        let connected = parseConnected(runAsUser(cli, ["--accept-tos", "status"], timeout: 15).out)
        if connected == nil { Log.write("\(reason):讀不到 WARP 連線狀態,改完設定不會自動重連") }
        let wasConnected = connected ?? false
        // 現在連著,代表之前那次「關掉」已經過去了(可能從官方 App 又打開)。
        if wasConnected { userTurnedOff.value = false }

        // 逐項記成功或失敗。整輪一個 bool 是不夠的 —— 見 ledgerAfterApply 的註解:
        // 一條永遠失敗的項目會把整份帳凍結。
        var failedAdds = WARPSet()
        var failedRemoves = WARPSet()
        var anySucceeded = false
        var attempted: Set<String> = []

        /// 回傳成功與否。`item` 是這一項在 warn-once 裡的身分,失敗訊息靠它避免每分鐘重播。
        func apply(_ args: [String], _ label: String, _ item: String) -> Bool {
            let key = "apply:\(item)"
            attempted.insert(key)
            let r = runAsUser(cli, ["--accept-tos"] + args, timeout: 20)
            if r.status == 0 {
                Log.write("WARP 排除清單:\(label)")
                WarnOnce.clear(key)
                anySucceeded = true
                return true
            }
            WarnOnce.fire(key, "WARP 排除清單:\(label) 失敗 — \(r.out.prefix(120))")
            return false
        }

        for r in step.add.ranges.sorted() {
            if !apply(["tunnel", "ip", "add-range", r], "加 \(r)", "add:range:\(r)") {
                failedAdds.ranges.insert(r)
            }
        }
        for h in step.add.hosts.sorted() {
            if !apply(["tunnel", "host", "add", h], "加主機 \(h)", "add:host:\(h)") {
                failedAdds.hosts.insert(h)
            }
        }
        for f in step.add.fallbacks.sorted() {
            if !apply(["dns", "fallback", "add", f], "加 fallback \(f)", "add:fallback:\(f)") {
                failedAdds.fallbacks.insert(f)
            }
        }
        for r in step.remove.ranges.sorted() {
            if !apply(["tunnel", "ip", "remove-range", r], "移除 \(r)", "remove:range:\(r)") {
                failedRemoves.ranges.insert(r)
            }
        }
        for h in step.remove.hosts.sorted() {
            if !apply(["tunnel", "host", "remove", h], "移除主機 \(h)", "remove:host:\(h)") {
                failedRemoves.hosts.insert(h)
            }
        }
        for f in step.remove.fallbacks.sorted() {
            if !apply(["dns", "fallback", "remove", f], "移除 fallback \(f)", "remove:fallback:\(f)") {
                failedRemoves.fallbacks.insert(f)
            }
        }
        // 這輪沒再嘗試的項目,抑制計數歸零 —— 它已經成功或已經不需要了。
        WarnOnce.retain(prefix: "apply:", keys: attempted)

        // 記「實際落地的」,不是「本來想要的」。失敗的那一項留在帳外(加)或帳內(刪),
        // 下一輪自然會再試一次,而其他項目的採用與退場不被它拖住。
        let landed = ledgerAfterApply(ideal: step.ledger, failedAdds: failedAdds,
                                      failedRemoves: failedRemoves, ledgerRead: ledgerRead)
        if landed != ledgerRead { writeLedger(landed) }

        // 全部都失敗就不要重連。connect 對已連線的 WARP 無害,但「無害」的前提是
        // 偶爾才做 —— 一條永遠被拒絕的項目會讓這裡變成每分鐘重連一次,
        // 而 WARP 每次重連都會短暫斷流。沒有任何設定真的改到,就沒有東西需要復原。
        if wasConnected, anySucceeded, !userTurnedOff.value {
            let r = runAsUser(cli, ["--accept-tos", "connect"], timeout: 20)
            Log.write(r.status == 0 ? "WARP 設定改過,已重新連線" : "WARP 重新連線失敗 — \(r.out.prefix(120))")
        }
    }
}
