// 自動跳板 — 判斷「這個網路擋不擋 Tailscale」,擋就開智慧模式,不擋就關掉。
//
// 為什麼不是綁定特定網路:實測校網與家用線路(gateway 192.168.1.1)都會
// reset `*.tailscale.com` 的 TLS,而兩者的 SSID / 閘道完全不同。綁清單的話
// 每換一個環境就要手動加一筆,而且學校哪天解除封鎖也不會自己關掉。
//
// 但純偵測有個代價:判斷要花好幾秒,一連上網路就得等。所以兩者並用 ——
// 偵測的結果會記進網路清單,下次連到同一個網路立刻套用,不必再等。
//
// 清單項目有時間戳,超過一天會重測。沒有這條的話清單就是不可推翻的:
// 被記成「會擋」的網路永遠不會再被檢查,學校解除封鎖也回不去直連。

import Foundation

enum RelayAuto {
    /// 釘選的判斷多久重測一次。
    private static let pinLifetime: TimeInterval = 24 * 60 * 60

    /// 被 SNI 過濾的目標。控制平面通不通是第一個問題,但**不是唯一的**問題 —— 見 derpProbeURLs。
    private static let probeURL = "https://controlplane.tailscale.com/key?v=138"
    /// 資料平面的探測。控制平面通了不代表 Tailscale 能用:
    ///
    /// 2026-09-04 實測,WARP 連線時控制平面的探測回 200(它在 WARP 的排除清單上,
    /// 所以實體介面出得去),自動判斷因此記成「沒有擋」、把跳板關掉 —— 而 DERP 節點
    /// 沒有一個在排除清單上,tailscaled 走實體介面送出去的 DERP/STUN 全被 WARP 的
    /// 防漏擋掉:`netcheck` UDP: false、Nearest DERP: unknown,選單跳
    /// 「Relay Server Unavailable / no-derp-connection」。WARP 一斷,同一台立刻
    /// UDP: true、pong 132ms。
    ///
    /// 所以要再問第二個問題:「DERP 從實體介面出得去嗎?」兩個節點取不同區域,
    /// 任一個回 200 就算通;兩個都不通才算擋。只放一個的話,那個節點自己掛掉
    /// (2026-09-04 檀香山整區從跳板主機與 WARP 都連不到)就會被誤判成網路擋人。
    /// 誤判的代價不對稱:多開跳板只是多繞一段路,少開是整個資料平面死掉。
    private static let derpProbeURLs = [
        "https://derp20c.tailscale.com/derp/probe",
        "https://derp10b.tailscale.com/derp/probe",
    ]
    /// 對照組。這條也失敗就是根本沒網路,不是被擋 —— 兩者要分得開。
    private static let controlURL = "https://www.cloudflare.com/cdn-cgi/trace"

    private nonisolated(unsafe) static var lastIdentity: String?


    // MARK: - 網路識別
    //
    // 用閘道的 MAC 而不是 SSID:這台目前走有線,根本沒有 SSID,
    // 而 IP 網段會撞(到處都是 192.168.1.x)。MAC 是這三者裡最不會認錯的。

    struct Identity: Equatable {
        let gateway: String
        let mac: String
        /// 實體介面。探測一定要綁在它上面,見 blocked()。
        let interface: String
        /// WARP 連著嗎。它是識別的一部分,不是附帶資訊 —— 見 key。
        var warp: Bool = false

        /// 實體網路本身(不含 WARP)。給「這個網路擋什麼」這類跟 WARP 無關的記錄用。
        var physicalKey: String { mac.isEmpty ? gateway : "\(gateway)|\(mac)" }

        /// 同一個實體網路,WARP 開與關的答案**正好相反**,所以必須是兩筆。
        ///
        /// 2026-12-15 實測:家裡的網路在 WARP 關時記成 open,接著 WARP 連上 ——
        /// tailscaled 走實體介面被 WARP 的防漏擋光,`netcheck` UDP: false、
        /// Nearest DERP: unknown。但閘道與 MAC 都沒變,evaluate 判定「網路沒換、
        /// 判斷還新、現況符合」直接 return,跳板整整四十分鐘沒開,log 一個字都沒有。
        ///
        /// WARP 關時不加後綴:既有的清單項目照樣有效,不必遷移。
        var key: String { warp ? "\(physicalKey)|warp" : physicalKey }
    }

    static func identity() -> Identity? {
        let route = run("/sbin/route", ["-n", "get", "default"], timeout: 5).out
        guard let line = route.split(separator: "\n")
            .first(where: { $0.contains("gateway:") }),
            let gateway = line.split(separator: ":").last?
                .trimmingCharacters(in: .whitespaces),
            !gateway.isEmpty
        else { return nil }

        // arp 拿不到就只用閘道位址 —— 這種識別只夠用來「重新偵測」,
        // 不足以拿來套用釘選(見 pinHit)。剛換完網路時 arp 表常常還是空的,
        // 而那正是 evaluate 最常被觸發的時刻。
        let arp = run("/usr/sbin/arp", ["-n", gateway], timeout: 5).out
        let mac = arp.range(of: #"([0-9a-f]{1,2}:){5}[0-9a-f]{1,2}"#,
                            options: [.regularExpression, .caseInsensitive])
            .map { String(arp[$0]) } ?? ""

        // 實測 WARP 連線中時這裡仍然回傳實體介面(en7),不是 utun ——
        // 所以拿它當「tailscaled 會走的那條路」是可靠的。
        let interface = route.split(separator: "\n")
            .first(where: { $0.contains("interface:") })?
            .split(separator: ":").last?
            .trimmingCharacters(in: .whitespaces) ?? ""

        return Identity(gateway: gateway, mac: mac, interface: interface,
                        warp: WARP.connectedForIdentity())
    }

    // MARK: - pf 重導失效的自動修復
    //
    // 症狀:跳板在跑、路由表上也有那個網段,但流量還是走實體介面被擋。
    // 實測發生在 WARP 連斷之後 —— 它的排除機制會切路由,跟 sshuttle 的
    // pf 重導搶同一段。
    //
    // 修法是**重建** base ruleset 再重開 sshuttle,不是清空:
    //
    //     只 pfctl -F all(清空)                 → 控制平面 000
    //     補上 -f /etc/pf.conf + 重開跳板         → 控制平面 200
    //
    // 所以這裡只做 `-f`。`-F all` 單獨跑會連系統開機時載入的規則一起清掉,
    // 到下次重開機之前防火牆都是空的 —— 自動化絕不能做那件事。

    private nonisolated(unsafe) static var lastRepair: Date?
    /// 兩次修復之間至少隔這麼久。修不好的話重複重建 pf 只會讓事情更糟,
    /// 而且會把真正的原因(例如 SSH 根本連不上)蓋掉。
    private static let repairCooldown: TimeInterval = 10 * 60

    /// 跳板在跑但重導沒生效時,重建 pf 並重開 sshuttle。
    ///
    /// 觸發條件刻意收得很緊:**跳板在跑**,而且**綁實體介面**的探測仍然失敗。
    /// 不綁介面的話,WARP 連著時探測會走 utun 而測不到重導 ——
    /// 那會讓這支自動修復在完全正常的情況下不斷重建防火牆。
    static func repairRedirectIfBroken() {
        guard Relay.policy() != .off, Relay.runningPID != nil else { return }
        if let last = lastRepair, Date().timeIntervalSince(last) < repairCooldown { return }
        guard let id = identity(), !id.interface.isEmpty else { return }

        var args = ["-sS", "--max-time", "8", "-o", "/dev/null", "--interface", id.interface]
        args.append(probeURL)
        guard run("/usr/bin/curl", args).status != 0 else { return }   // 導得好好的

        lastRepair = Date()
        Log.write("跳板在跑但重導失效(綁 \(id.interface) 探測不通),重建 pf 並重開")
        let reload = run("/sbin/pfctl", ["-f", "/etc/pf.conf"], timeout: 20)
        if reload.status != 0 {
            Log.write("!! pfctl -f 失敗:\(reload.out.prefix(160))")
        }
        Relay.start(.smart)

        // 修完再量一次並記錄結果 —— 自動重建防火牆卻不留痕跡,
        // 之後沒有人查得出「當時到底發生什麼」。
        let after = run("/usr/bin/curl", args)
        Log.write(after.status == 0 ? "重導已恢復" : "!! 重建後仍不通,可能不是 pf 的問題")
    }

    /// 這個網路的判定結果,給介面說明「跳板為什麼是開的」。
    ///
    /// 沒有這個的話,面板只能顯示「跳板:智慧」——使用者看不出那是自己選的
    /// 還是自動判斷的結果,更看不出判斷的依據。
    static func currentVerdict() -> String {
        guard let id = identity(), let pin = pins()[id.key] else { return "unknown" }
        guard Date().timeIntervalSince(pin.checked) < pinLifetime else { return "stale" }
        return pin.blocked ? "blocked" : "open"
    }

    /// 給選單顯示用的短標籤。有快取 —— 這條在每十秒一次的 status 路徑上,
    /// 而 status 是單執行緒序列處理的,能少跑一個子行程就少跑一個。
    private nonisolated(unsafe) static var labelCache: (value: String, at: Date)?

    static func currentNetworkLabel() -> String {
        if let cached = labelCache, Date().timeIntervalSince(cached.at) < 30 {
            return cached.value
        }
        let fresh = identity()?.gateway ?? ""
        labelCache = (fresh, Date())
        return fresh
    }

    // MARK: - 網路清單
    //
    // 一行一筆:<識別>\t<最後判定時間>\t<blocked|open>

    private struct Pin {
        let key: String
        let checked: Date
        let blocked: Bool
    }

    private static func pins() -> [String: Pin] {
        guard let text = try? String(contentsOfFile: Relay.networksPath, encoding: .utf8)
        else { return [:] }
        var out: [String: Pin] = [:]
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: "\t").map(String.init)
            guard parts.count == 3, let epoch = TimeInterval(parts[1]) else { continue }
            out[parts[0]] = Pin(key: parts[0],
                                checked: Date(timeIntervalSince1970: epoch),
                                blocked: parts[2] == "blocked")
        }
        return out
    }

    private static func remember(_ key: String, blocked: Bool) {
        var all = pins()
        all[key] = Pin(key: key, checked: Date(), blocked: blocked)
        let text = all.values
            .map { "\($0.key)\t\(Int($0.checked.timeIntervalSince1970))\t\($0.blocked ? "blocked" : "open")" }
            .sorted()
            .joined(separator: "\n")
        try? FileManager.default.createDirectory(
            atPath: Relay.stateDir, withIntermediateDirectories: true)
        try? text.appending("\n").write(
            toFile: Relay.networksPath, atomically: true, encoding: .utf8)
    }

    // MARK: - 偵測

    /// nil = 沒有網路,無法判斷。判斷不出來跟「沒被擋」是兩件事,不能混。
    ///
    /// **一定要綁實體介面。** tailscaled 會刻意繞過其他 VPN 隧道直接走實體介面,
    /// 而 curl 預設走預設路由 —— WARP 連著的時候那是 utun。用預設路由去量,
    /// 在「WARP 通、實體被擋」的環境會得到「沒被擋」的結論,於是把跳板關掉,
    /// 而 tailscaled 走的那條路其實還是死的。實測就是這樣:WARP 一上線,
    /// 自動判斷關掉跳板,Tailscale 隨即從 Running 掉成 Stopped。
    private static func blocked(via interface: String) -> Bool? {
        // 對照組問的是「這台有沒有網路」,所以走預設路由 —— 經 WARP 或直連都算數。
        // 這條也綁實體介面的話會誤判:WARP 連線時它會擋掉實體介面上
        // 不在排除清單裡的流量,對照組於是必定失敗,自動判斷永遠停在「沒有網路」。
        let control = run("/usr/bin/curl",
                          ["-sS", "--max-time", "8", "-o", "/dev/null", controlURL])
        guard control.status == 0 else {
            Log.write("自動跳板:對照組連不上,判定為沒有網路,不動作")
            return nil
        }

        // 探測問的是「tailscaled 那條路被擋了嗎」,所以綁實體介面。
        var probeArgs = ["-sS", "--max-time", "8", "-o", "/dev/null"]
        if !interface.isEmpty { probeArgs += ["--interface", interface] }
        let controlplaneOK = run("/usr/bin/curl", probeArgs + [probeURL]).status == 0

        // 控制平面已經不通就不必再量 DERP —— 結論不會變,只會多等十幾秒。
        // 通了才問第二個問題;任一個 DERP 節點回應就停,不必兩個都跑。
        var derpOK = false
        if controlplaneOK {
            for url in derpProbeURLs where run("/usr/bin/curl", probeArgs + [url]).status == 0 {
                derpOK = true
                break
            }
            if !derpOK { Log.write("自動跳板:控制平面通,但 DERP 從實體介面出不去(WARP 之類的防漏會這樣)") }
        }
        return verdict(controlplaneOK: controlplaneOK, derpOK: derpOK)
    }

    /// 兩個問題任一個答「不通」就是被擋。抽出來是為了讓測試釘住這條真值表 ——
    /// 「控制平面通 + DERP 不通 = 被擋」正是 2026-09-04 之前漏掉的那一格。
    static func verdict(controlplaneOK: Bool, derpOK: Bool) -> Bool {
        !(controlplaneOK && derpOK)
    }

    // MARK: - 主要判斷

    /// - Parameter forceProbe: 略過釘選、一定重測。
    ///
    /// 沒有 forceProbe 時,跳板開著且網路沒換就直接返回 —— 因為偵測必須在
    /// 跳板關閉的狀態下做(開著的話控制平面本來就走跳板,一定測得通,
    /// 那量到的是跳板活著,不是網路沒擋)。每分鐘停一次跳板去測,
    /// 等於每分鐘把所有經跳板的連線砍斷一次。
    static func evaluate(reason: String, forceProbe: Bool = false) {
        guard Relay.policy() == .auto else { return }
        guard let id = identity() else { return }

        // 跟 start()/stop() 共用同一把可重入鎖,整條判斷路徑對其他執行緒是原子的。
        Relay.processGate.lock()
        defer { Relay.processGate.unlock() }

        let changed = id.key != lastIdentity
        let pin = pins()[id.key]

        // 釘選只在識別夠強的時候才算數。沒有 MAC 的話 key 只剩閘道位址,
        // 而 192.168.1.1 在你家跟在咖啡廳是同一個字串 —— 拿別的網路的判斷
        // 直接套用會在完全沒被擋的地方把跳板打開,而且不會重測。
        // 識別弱就退回「一定重新偵測」,慢幾秒,但不會判錯。
        let fresh = !id.mac.isEmpty
            && (pin.map { Date().timeIntervalSince($0.checked) < pinLifetime } ?? false)

        // 網路沒換、判斷還新,而且現況已經符合判斷 → 什麼都不用做。
        if !forceProbe, !changed, fresh, let pin {
            let want: RelayMode = (pin.blocked || Bypass.needsRelay()) ? .smart : .off
            if (Relay.runningPID != nil) == (want != .off) { return }
        }

        // 記在這裡而不是最後:中途 return 的路徑也要更新,
        // 否則同一個網路每輪都被當成「剛換」而重測。
        lastIdentity = id.key

        // 釘選還新就直接套用,不重測 —— 這正是清單存在的意義:
        // 已知會擋的網路一連上就開,不用先等好幾秒的偵測。
        if !forceProbe, fresh, let pin {
            apply(blocked: pin.blocked, id: id, reason: "\(reason)(依清單)")
            return
        }

        // 偵測要在跳板關閉時做。
        let wasRunning = Relay.runningPID != nil
        if wasRunning { Relay.stop() }

        guard let isBlocked = blocked(via: id.interface) else {
            // 判斷不出來就恢復原狀,不要因為量不到而把跳板關掉。
            if wasRunning { Relay.start(.smart) }
            return
        }

        remember(id.key, blocked: isBlocked)
        apply(blocked: isBlocked, id: id, reason: "\(reason)(偵測)")
    }

    private static func apply(blocked: Bool, id: Identity, reason: String) {
        guard blocked else {
            // 網路不擋 Tailscale,不代表沒有別的目標要繞 —— 自動繞道有路由的話跳板得留著。
            // 少了這條,每分鐘的自檢會把逐目標判斷開起來的跳板關掉,下一輪 Bypass 再開回來,
            // 每分鐘砍斷一次所有經跳板的連線。
            if Bypass.needsRelay() {
                if Relay.runningPID == nil, let problem = Relay.start(.smart) {
                    Log.write("!! 自動跳板:\(reason) 自動繞道需要跳板,但開不起來 — \(problem)")
                }
                return
            }
            if Relay.runningPID != nil {
                Relay.stop()
                Log.write("自動跳板:\(reason) 判定 \(id.key) 沒有擋,已關閉跳板")
            }
            return
        }

        if Relay.runningPID == nil {
            if let problem = Relay.start(.smart) {
                Log.write("!! 自動跳板:\(reason) 判定被擋,但開不起來 — \(problem)")
                return
            }
            Log.write("自動跳板:\(reason) 判定 \(id.key) 會擋 Tailscale,已開啟智慧模式")
        }

        // 控制平面通了才拿得到 derp-map,所以補 DERP 一定在跳板起來之後。
        //
        // 補完要重開 sshuttle:它只在啟動時讀一次路由清單、把 pf 規則寫好,
        // 之後改檔案不會有任何效果。少了這一步的症狀最難認 —— 路由表上
        // 明明有 DERP,Tailscale 卻照樣 no-derp-connection。
        guard Relay.refreshDERPRoutes() > 0 else { return }
        Relay.start(.smart)
        Log.write("自動跳板:DERP 路由更新,已重開跳板套用")
    }
}
