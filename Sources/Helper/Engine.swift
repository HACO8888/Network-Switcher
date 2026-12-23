// 排程與快取 —— 讓「慢的事」不要擋住「使用者正在等的事」。
//
// 這支 helper 原本所有事都擠在兩條執行緒上:socket 迴圈一條、每分鐘自檢一條。
// 結果是兩種卡頓:
//   · 使用者按「自動」時 socket 被偵測佔住二十秒,選單每十秒的輪詢全部排隊,
//     App 等到逾時就掛斷 —— 而 helper 接著往斷掉的 socket 寫回應,被 SIGPIPE 砍死
//     (2026-12-23:`last terminating signal = Broken pipe: 13`,八天重啟 54 次,
//     每次重啟都把跳板收掉重開,所有經跳板的連線跟著斷)。
//   · 自檢裡的主動量測要好幾分鐘,這段時間跳板掉了也沒有人補。
// 所以分開:每一類工作自己一條序列佇列,彼此不等。

import Foundation

/// 一條序列佇列,而且同一時間最多**一件**在排隊。
///
/// 這裡的工作都是「讀現況 → 對帳」,排兩件跟排一件的結果一樣。網路抖動時
/// 通知是一連串來的,不合併的話每一個都會完整跑一輪,隊伍越排越長。
final class Worker: @unchecked Sendable {
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var waiting = false

    init(_ label: String) {
        queue = DispatchQueue(label: "tw.haco.networkswitcher.\(label)", qos: .utility)
    }

    /// 回傳 false 代表已經有一件在排,這次併進去了。
    @discardableResult
    func submit(_ work: @escaping () -> Void) -> Bool {
        lock.lock()
        if waiting { lock.unlock(); return false }
        waiting = true
        lock.unlock()
        queue.async { [self] in
            // 開始跑就放行下一件:它開始之後才發生的變化,這一輪不一定看得到。
            lock.lock()
            waiting = false
            lock.unlock()
            work()
        }
        return true
    }
}

/// 帶鎖的單一值。status 是並行服務的,一邊寫一邊讀 String 這種型別會讀到已經釋放的記憶體。
final class Locked<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T
    init(_ value: T) { stored = value }
    var value: T {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}

/// 有期限的快取;過期時先回舊值,背景更新(只有第一次會等)。
///
/// 給 `status` 用 —— 選單的畫面慢幾秒沒有人會發現,但每次打開都要等
/// `tailscale status`、`route`、`arp`、`warp-cli` 跑完,就是使用者感覺到的「卡」。
/// **只能拿來顯示。** 要據此動手的判斷一律讀現況。
final class Cached<T>: @unchecked Sendable {
    private let ttl: TimeInterval
    private let load: () -> T
    private let lock = NSLock()
    private var value: T?
    private var at = Date.distantPast
    private var refreshing = false
    /// invalidate() 之後,正在路上的那次讀取拿到的是舊世界的答案,不能收。
    private var generation = 0

    init(ttl: TimeInterval, _ load: @escaping () -> T) {
        self.ttl = ttl
        self.load = load
    }

    func get() -> T {
        lock.lock()
        if let value {
            let stale = Date().timeIntervalSince(at) >= ttl
            let start = stale && !refreshing
            if start { refreshing = true }
            let gen = generation
            lock.unlock()
            if start {
                DispatchQueue.global(qos: .utility).async { [self] in store(load(), gen) }
            }
            return value
        }
        let gen = generation
        lock.unlock()
        let fresh = load()
        store(fresh, gen)
        return fresh
    }

    func invalidate() {
        lock.lock()
        value = nil
        refreshing = false
        generation += 1
        lock.unlock()
    }

    private func store(_ fresh: T, _ gen: Int) {
        lock.lock()
        defer { lock.unlock() }
        guard gen == generation else { return }
        value = fresh
        at = Date()
        refreshing = false
    }
}

/// helper 正在做的慢事,給選單顯示。
///
/// 切到「自動」之後要停、量、再開,前後可能二十秒。畫面上什麼都沒說的話,
/// 使用者看到的就是「按了沒反應」,於是再按一次。
enum Activity {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var stack: [(id: Int, text: String)] = []
    private nonisolated(unsafe) static var next = 0

    static func during<T>(_ text: String, _ work: () -> T) -> T {
        lock.lock()
        next += 1
        let id = next
        stack.append((id, text))
        lock.unlock()
        defer {
            lock.lock()
            stack.removeAll { $0.id == id }
            lock.unlock()
        }
        return work()
    }

    static var current: String {
        lock.lock()
        defer { lock.unlock() }
        return stack.last?.text ?? ""
    }
}

enum Engine {
    static let dns = Worker("dns")
    static let relay = Worker("relay")
    static let wireguard = Worker("wireguard")
    static let warp = Worker("warp")
    static let bypass = Worker("bypass")

    // MARK: - 網路變化

    private static let changeLock = NSLock()
    private nonisolated(unsafe) static var pending: DispatchWorkItem?
    private nonisolated(unsafe) static var firstChange: Date?

    /// 換一次網路,configd 會連發好幾個通知(IPv4、IPv6、VPN 各自上下線)。
    /// 等它安靜 1.5 秒再動,讓 DHCP 跑完;但一直不安靜的話最多等 6 秒 ——
    /// 只看「安靜」的話,一個不斷抖動的介面會讓這裡永遠不動作。
    static func networkChanged() {
        changeLock.lock()
        let now = Date()
        let first = firstChange ?? now
        firstChange = first
        pending?.cancel()
        let item = DispatchWorkItem { settle() }
        pending = item
        changeLock.unlock()
        let wait = min(1.5, max(0, 6 - now.timeIntervalSince(first)))
        DispatchQueue.global().asyncAfter(deadline: .now() + wait, execute: item)
    }

    private static func settle() {
        changeLock.lock()
        pending = nil
        firstChange = nil
        changeLock.unlock()

        // WARP 連上/斷開本身就是網路變更 —— 快取裡的狀態此刻必定過時。
        WARP.invalidateState()
        RelayAuto.invalidateDisplay()
        CampusVPN.networkChanged()
        run(reason: "網路變更", routine: false)
    }

    // MARK: - 一輪

    private nonisolated(unsafe) static var rounds = 0

    /// 每分鐘一輪(`routine`)與網路變化共用同一組工作。
    static func run(reason: String, routine: Bool) {
        dns.submit {
            if routine { SelfHeal.record(NetworkService.resolve()) }
            reapplySavedMode(reason: reason)
            DNSHealth.check()
        }
        relay.submit {
            // 換了網路之後舊的 SSH 連線必死,但 sshuttle 要等 ServerAlive 逾時才知道 ——
            // 那段時間它還在接手流量、送進一條已經斷掉的隧道。先收掉再判斷。
            Relay.dropIfStranded()
            // 跳板開著且網路沒換的話這裡什麼都不做。
            RelayAuto.evaluate(reason: reason)
            Relay.supervise()
            // 跳板在跑卻沒導走流量 —— 那是 pf 被別人蓋掉了,不是它死了,
            // 所以 supervise() 看不出來(行程還在)。
            if routine { RelayAuto.repairRedirectIfBroken() }
            Relay.retryIfDown()
        }
        // helper 管理的 WireGuard:掉了重開;路由重疊時重新挑活著的那條。
        // 換網路時也要跑:全隧道的端點例外綁著**舊閘道**,不重算的話握手封包出不去,
        // 要等下一次自檢 —— 全機斷網最多一分鐘。
        wireguard.submit { WireGuard.supervise() }

        // WARP 排除清單只在 WARP 連著時起作用。沒連的時候每五分鐘對一次就夠
        // (連上本身是網路變化,會立刻再對一次)—— 一輪要跑十幾個子行程。
        if routine { rounds += 1 }
        if !routine || rounds % 5 == 1 || WARP.connectedForIdentity() {
            warp.submit { WARP.reconcile(reason: reason) }
        }
        // 換了網路(或 WARP 開關)tick 自己看得出來,會立刻重量,不等十分鐘。
        bypass.submit { Bypass.tick() }
    }

    static func startRoutine() {
        Thread.detachNewThread {
            while true {
                Thread.sleep(forTimeInterval: 60)
                run(reason: "定期自檢", routine: true)
            }
        }
    }
}

// MARK: - 轉發器健康

/// 「牆外的世界」指向本機的轉發器。它一死,全機的 DNS 就跟著死,而看起來像整個網路斷了。
///
/// 不自動退回 DHCP 的 DNS:使用者選這個模式就是不要明文解析,偷偷換回去是另一種錯
/// (見 DNSMode.swift 檔頭)。做得到的是重啟轉發器,以及讓選單說得出是哪裡壞了。
enum DNSHealth {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var failures = 0
    private nonisolated(unsafe) static var lastKick: Date?

    /// 連兩次沒回應才算壞 —— 單次逾時在換網路時很正常。
    static var healthy: Bool {
        lock.lock()
        defer { lock.unlock() }
        return failures < 2
    }

    static func check() {
        guard let mode = DNSMode.saved(), let resolver = mode.servers.first,
              NetworkService.defaultRouteInterface() != nil
        else { reset(); return }

        ensureLoopbackAlias()
        let probe = run("/usr/bin/dig", ["+short", "+time=4", "+tries=1", "@\(resolver)", "example.com"], timeout: 8)
        if probe.status == 0, !probe.out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if !healthy { Log.write("解析器 \(resolver) 恢復回應") }
            reset()
            return
        }

        lock.lock()
        failures += 1
        let n = failures
        let mayKick = n >= 2 && (lastKick.map { Date().timeIntervalSince($0) > 300 } ?? true)
        if mayKick { lastKick = Date() }
        lock.unlock()
        guard mayKick else { return }
        Log.write("!! 解析器 \(resolver) 連續 \(n) 次沒有回應,重啟轉發器")
        run("/bin/launchctl", ["kickstart", "-k", "system/tw.haco.networkswitcher.doh-world"], timeout: 15)
    }

    private static func reset() {
        lock.lock()
        failures = 0
        lock.unlock()
    }
}
