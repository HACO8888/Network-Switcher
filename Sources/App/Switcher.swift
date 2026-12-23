// 面板背後的狀態與動作。

import AppKit
import SwiftUI

@MainActor
@Observable
final class Switcher {
    private(set) var state = HelperState()
    /// 助手本身連不上。跟「某個動作失敗」分開:前者會自己好,後者要留給使用者看。
    private(set) var connectionProblem: String?
    var actionProblem: String?

    /// 按下去還沒確認的選擇。畫面先照它畫,助手回來(或拒絕)之後清掉。
    private(set) var pendingDNS: String?
    private(set) var pendingRelay: String?
    private(set) var pendingWARP: Bool?
    var busy: Bool { pendingDNS != nil || pendingRelay != nil || pendingWARP != nil }

    /// 分開一個往返:WireGuard 清單要逐條問 ifconfig 與 wg,併進 status 會拖慢整個面板。
    /// 面板與管理視窗共用這一個 —— 原本各有一份,在視窗裡開了隧道,面板上還是關的。
    let wireguard = WireGuardStore()
    let campus = CampusVPNStore()

    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var polling = false
    @ObservationIgnored private var failures = 0
    @ObservationIgnored private var idleRounds = 0
    /// 每送出或完成一個動作就加一。在那之前出發的輪詢帶回來的是舊世界的狀態,要丟掉 ——
    /// 不丟的話,開關按下去、切過去、又閃回來一次。
    @ObservationIgnored private var epoch = 0

    init() {
        // 啟動就問一次 — 否則選單列圖示會停在預設值,直到使用者第一次打開面板。
        refresh()
        // 隧道清單也先拿好。原本等面板打開才問,那幾列會晚半秒才冒出來,整個面板跟著跳一下。
        wireguard.reload()
        schedule(watching: false)
        warmUp(after: 1)
        // 面板一打開就更新,而且開著的時候問得勤一點:使用者正在看。
        // 用視窗通知而不是 onAppear —— MenuBarExtra 的內容不保證每次打開都重新出現。
        let center = NotificationCenter.default
        center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refresh(); self?.schedule(watching: true) }
        }
        center.addObserver(forName: NSWindow.didResignKeyNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.schedule(watching: NSApp.keyWindow != nil) }
        }
    }

    private func schedule(watching: Bool) {
        timer?.invalidate()
        let interval: TimeInterval = watching ? 2 : 10
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        t.tolerance = interval / 5
        // .common:選單或捲動正在追蹤滑鼠時也要跑。
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// 在使用者點下去之前,先把面板畫過一次(畫在記憶體裡,不會出現在螢幕上)。
    ///
    /// 第一次畫要載入字型與圖示,實測 1.2 秒;第二次只要 0.09 秒。那 1.2 秒原本全部發生在
    /// 點下圖示之後,看起來就是「按了沒反應」。之後每五分鐘再畫一次:App 大半時間閒著,
    /// 記憶體吃緊時系統會把這些東西換到磁碟,下次打開又會變慢。
    private func warmUp(after seconds: Double) {
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard let self else { return }
            // 面板正開著就不必,它自己就是熱的。
            if NSApp?.keyWindow == nil {
                let host = NSHostingView(rootView: StatusPanel(switcher: self))
                host.frame = NSRect(origin: .zero, size: host.fittingSize)
                // 要真的放進視窗(但不顯示):第一次放進視窗的成本佔了將近一半。
                let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: true)
                window.isReleasedWhenClosed = false
                window.contentView = host
                host.layoutSubtreeIfNeeded()
                if let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                    host.cacheDisplay(in: host.bounds, to: bitmap)
                }
            }
            warmUp(after: 300)
        }
    }

    func refresh() {
        // 上一次還沒回來就別再送。助手慢的時候,疊上去只會讓它更慢。
        guard !polling else { return }
        polling = true
        let sent = epoch
        Task {
            let answer = await Helper.request("status", timeout: Helper.queryTimeout)
            polling = false
            guard sent == epoch else { return }
            switch answer {
            case .success(let r):
                state = HelperState(r.json)
                campus.update(r.json["vpn"] as? [String: Any], online: state.online)
                connectionProblem = nil
                failures = 0
            case .failure(let e):
                // 助手重啟(更新、自癒)大約要一兩秒,單次失敗就跳紅色驚嘆號只是嚇人。
                failures += 1
                if failures >= 2 || !e.isConnectionProblem { connectionProblem = e.localizedDescription }
            }
        }
        // 沒有人在看的時候每分鐘問一次就好:一輪要逐條問 ifconfig 與 wg。
        idleRounds += 1
        if NSApp?.keyWindow != nil || idleRounds % 6 == 0 { wireguard.reload() }
    }

    private func act(_ command: String, done: @escaping () -> Void) {
        epoch += 1
        actionProblem = nil
        Task {
            let answer = await Helper.request(command)
            epoch += 1
            // 不管成功失敗都以助手的現況為準,問完才放開 pending —— 先放開的話會閃一下舊值。
            if case .success(let r) = await Helper.request("status", timeout: Helper.queryTimeout) {
                state = HelperState(r.json)
                connectionProblem = nil
            }
            done()
            if case .failure(let e) = answer { actionProblem = e.localizedDescription }
        }
    }

    func selectDNS(_ c: Choice) {
        pendingDNS = c.id
        act("set \(c.id)") { self.pendingDNS = nil }
    }
    func selectRelay(_ c: Choice) {
        pendingRelay = c.id
        act("relay \(c.id)") { self.pendingRelay = nil }
    }
    func setWARP(_ on: Bool) {
        pendingWARP = on
        act("warp \(on ? "on" : "off")") { self.pendingWARP = nil }
    }
    func redetect() { act("relay-redetect") {} }

    // MARK: 給介面用的衍生值

    var warpOn: Bool { pendingWARP ?? (state.warp == "on") }
    private var relayDown: Bool { state.relayWanted && !state.relayRunning && state.activity.isEmpty }
    private var tailscaleTrouble: Bool {
        state.tailscaleInstalled && state.tailscale != "Stopped" && !state.tailscaleHealthy
    }

    /// 選單列圖示。路牌上的箭頭對應跳板的三個狀態:直行、岔路、轉彎。
    /// 不對勁的原因寫在面板的標題;圖示只分「有東西壞了」與「沒有網路」,再細在這個大小看不出來。
    var icon: RouteIcon {
        if connectionProblem != nil { return .alert }
        if !state.online { return .offline }
        if !state.dnsHealthy || relayDown || tailscaleTrouble { return .alert }
        return RouteIcon(rawValue: state.relayMode) ?? .off
    }

    var iconTint: Color {
        if connectionProblem != nil { return .red }
        if !state.online { return .secondary }
        return icon == .alert ? .orange : .accentColor
    }

    var headline: String {
        if connectionProblem != nil { return "助手連不上" }
        if !state.online { return "沒有網路" }
        if !state.dnsHealthy { return "加密 DNS 沒有回應" }
        if relayDown { return "跳板中斷,正在重試" }
        switch state.relayMode {
        case "smart": return "跳板已啟用"
        case "all": return "全部流量走跳板"
        default: return "全部直連"
        }
    }

    /// 第二行回答「為什麼是這個狀態」。
    var reason: String {
        if let connectionProblem { return connectionProblem }
        if !state.activity.isEmpty { return state.activity + "…" }
        if !state.online { return "接上網路之後會自動恢復原本的設定" }
        if !state.dnsHealthy { return "轉發器或上游伺服器沒有回應。網頁打不開的話,先把 DNS 切到「原始狀態」" }
        if relayDown, !state.relayProblem.isEmpty { return state.relayProblem }
        guard state.relayPolicy == "auto" else {
            let label = relayChoices.first { $0.id == state.relayPolicy }?.label ?? state.relayPolicy
            return "手動設為「\(label)」,換網路不會自己調整"
        }
        switch state.relayVerdict {
        case "blocked": return "這個網路會擋 Tailscale,已自動繞過"
        case "open":
            // 網路不擋 Tailscale,但跳板仍可能因為個別目的地而開著。
            // 原本這裡寫「不需要跳板」,跟上面那行「跳板已啟用」互相打架。
            return state.relayRunning && state.relayAuto > 0
                ? "只有 \(state.relayAuto) 個被擋的目的地走跳板,其餘直連"
                : "這個網路沒有擋,不需要跳板"
        case "stale": return "上次的判斷過期了,稍後會自動重測"
        default: return "還沒測過這個網路"
        }
    }
}
