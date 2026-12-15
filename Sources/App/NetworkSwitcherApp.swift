// Network Switcher — 選單列切換器
//
// 本身不需要 root。所有特權操作交給常駐的 helper daemon(unix socket)。
//
// 介面的兩個原則:
//
// 1. **選單列圖示表達跳板狀態,不是 DNS 模式。** DNS 模式是使用者手動選的、很少變;
//    跳板是自動判斷的、而且會壞(SSH 一斷 sshuttle 就結束)。一眼要看到的是後者。
//    盾牌的填充程度剛好對應 off / smart / all 三級。
//
// 2. **面板要回答「為什麼」,不只是「是什麼」。** 只顯示「跳板:智慧」的話,
//    使用者看不出那是自己選的還是自動判斷的,更看不出判斷依據。

import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 模式

struct SwitchMode: Identifiable, Hashable {
    let id: String
    let label: String
    let detail: String
}

let switchModes: [SwitchMode] = [
    SwitchMode(id: "outside", label: "牆外的世界", detail: "經自家伺服器中繼到公開解析器"),
    SwitchMode(id: "default", label: "原始狀態", detail: "交還 DHCP"),
]

/// 跳板要怎麼決定。auto 交給 helper 判斷,其餘是手動釘死。
struct RelayChoice: Identifiable, Hashable {
    let id: String
    let label: String
    let detail: String
}

let relayChoices: [RelayChoice] = [
    RelayChoice(id: "auto", label: "自動", detail: "偵測這個網路擋不擋 Tailscale"),
    RelayChoice(id: "off", label: "關閉", detail: "全部直連"),
    RelayChoice(id: "smart", label: "智慧", detail: "Tailscale + 你指定的目的地"),
    RelayChoice(id: "all", label: "全部", detail: "所有 TCP 走跳板"),
]

// MARK: - 與 helper 溝通

enum HelperError: LocalizedError {
    case notInstalled
    case refused(String)

    var errorDescription: String? {
        switch self {
        case .notInstalled: "特權助手沒有在執行,請重跑安裝腳本"
        case .refused(let why): why
        }
    }
}

struct HelperState {
    var mode: String = "unknown"
    var service: String = ""
    var servers: [String] = []
    var relayPolicy: String = "auto"
    var relayMode: String = "off"
    var relayRunning: Bool = false
    var relayRoutes: [String] = []
    var relayNetwork: String = ""
    var relayVerdict: String = "unknown"
    var tailscale: String = "unknown"
    var tailscaleWarnings: Int = 0

    var modeLabel: String { switchModes.first { $0.id == mode }?.label ?? "自訂" }
    var relayLabel: String { relayChoices.first { $0.id == relayMode }?.label ?? "關閉" }
    var policyLabel: String { relayChoices.first { $0.id == relayPolicy }?.label ?? "自動" }

    var tailscaleInstalled: Bool { tailscale != "absent" }
    var tailscaleHealthy: Bool { tailscale == "Running" && tailscaleWarnings == 0 }
    var tailscaleLabel: String {
        switch tailscale {
        case "absent": "未安裝"
        case "Running": tailscaleWarnings == 0 ? "正常" : "\(tailscaleWarnings) 個警告"
        case "Stopped": "已停用"
        case "NoState": "連線中"
        default: tailscale
        }
    }
}

enum Helper {
    static let path = "/var/run/tw.haco.networkswitcher.sock"

    /// 切換模式時助手要實際查詢解析器通不通,慢的時候要十幾秒。
    /// 但也不能無限等 —— 助手若卡住,這裡沒有上限就會一路卡著不放。
    static let timeoutSeconds = 45

    static func send(_ command: String) throws -> HelperState {
        let json = try sendRaw(command)
        return HelperState(
            mode: json["mode"] as? String ?? "unknown",
            service: json["service"] as? String ?? "",
            servers: json["servers"] as? [String] ?? [],
            relayPolicy: json["relayPolicy"] as? String ?? "auto",
            relayMode: json["relayMode"] as? String ?? "off",
            relayRunning: json["relayRunning"] as? Bool ?? false,
            relayRoutes: json["relayRoutes"] as? [String] ?? [],
            relayNetwork: json["relayNetwork"] as? String ?? "",
            relayVerdict: json["relayVerdict"] as? String ?? "unknown",
            tailscale: json["tailscale"] as? String ?? "unknown",
            tailscaleWarnings: json["tailscaleWarnings"] as? Int ?? 0
        )
    }

    /// 路由管理的回應不是 HelperState 的形狀,所以原始 JSON 這層要獨立出來。
    static func sendRaw(_ command: String) throws -> [String: Any] {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw HelperError.notInstalled }
        defer { close(fd) }

        var timeout = timeval(tv_sec: timeoutSeconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        _ = withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            path.withCString { src in
                strncpy(UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: CChar.self), src, 103)
            }
        }
        let size = socklen_t(MemoryLayout<sockaddr_un>.size)
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, size) }
        }
        guard ok == 0 else { throw HelperError.notInstalled }

        _ = (command + "\n").withCString { write(fd, $0, strlen($0)) }

        var data = Data()
        var buf = [UInt8](repeating: 0, count: 1024)
        while true {
            let n = read(fd, &buf, buf.count)
            if n <= 0 { break }
            data.append(contentsOf: buf[0..<n])
            if data.last == 0x0A { break }
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw HelperError.refused("助手回應無法解讀")
        }
        if json["ok"] as? Bool != true {
            throw HelperError.refused(json["error"] as? String ?? "未知錯誤")
        }
        return json
    }
}

// MARK: - 狀態

@MainActor
@Observable
final class Switcher {
    var state = HelperState()
    var problem: String?
    var busy = false

    @ObservationIgnored private var poller: Timer?

    init() {
        // 啟動就問一次 — 否則選單列圖示會停在預設值,直到使用者第一次打開面板。
        refresh()
        // 定期同步:使用者也可能從系統設定直接改 DNS,圖示要跟得上。
        poller = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    /// 所有與助手的往返都走背景執行緒。
    ///
    /// 助手切換模式前會實際發查詢確認解析器活著,慢的時候要十幾秒。
    /// 這件事若留在主執行緒上做,整個面板會凍住 —— 使用者只會看到 App 當掉。
    private func perform(_ command: String, busywait: Bool) {
        if busywait { busy = true }
        Task.detached(priority: .userInitiated) { [weak self] in
            let outcome = Result { try Helper.send(command) }
            await MainActor.run { [weak self] in
                guard let self else { return }
                switch outcome {
                case .success(let state):
                    self.state = state
                    self.problem = nil
                case .failure(let error):
                    self.problem = error.localizedDescription
                }
                if busywait { self.busy = false }
            }
        }
    }

    func refresh() {
        perform("status", busywait: false)
        wireguard.reload()
    }
    func select(_ mode: SwitchMode) { perform("set \(mode.id)", busywait: true) }
    func selectRelay(_ choice: RelayChoice) { perform("relay \(choice.id)", busywait: true) }

    /// 分開一個往返:`status` 每十秒一次,而 WireGuard 清單要逐條問 ifconfig 與 wg ——
    /// 併進 status 的話,隧道一多,整個面板的狀態就跟著慢。
    let wireguard = WireGuardStore()

    // MARK: 給介面用的衍生值

    /// 選單列圖示。盾牌的填充程度對應跳板的三個狀態,一眼看得出保護到什麼程度。
    ///
    /// 助手連不上用三角驚嘆號(App 自己壞了),Tailscale 有警告用盾牌加驚嘆號
    /// (該被保護的東西壞了)—— 這兩件事該做的處置完全不同,不能共用一個圖示。
    /// 舊版兩者都是問號,分不出來。
    var iconName: String {
        if problem != nil { return "exclamationmark.triangle" }
        if state.tailscaleInstalled, state.tailscale != "Stopped", !state.tailscaleHealthy {
            return "exclamationmark.shield"
        }
        switch state.relayMode {
        case "smart": return "shield.lefthalf.filled"
        case "all": return "shield.fill"
        default: return "shield"
        }
    }

    var headline: String {
        if problem != nil { return "助手連不上" }
        switch state.relayMode {
        case "smart": return "跳板已啟用"
        case "all": return "全部流量走跳板"
        default: return "全部直連"
        }
    }

    /// 第二行回答「為什麼是這個狀態」。
    var reason: String {
        if let problem { return problem }
        guard state.relayPolicy == "auto" else {
            return "手動釘死在「\(state.policyLabel)」,換網路不會自己調整"
        }
        switch state.relayVerdict {
        case "blocked": return "自動判斷:這個網路會擋 Tailscale"
        case "open": return "自動判斷:這個網路沒有擋,不需要跳板"
        case "stale": return "自動判斷:上次的結果過期了,下次會重測"
        default: return "自動判斷:還沒測過這個網路"
        }
    }
}

// MARK: - 狀態面板

/// 三個並排的狀態格。標籤小、值大 —— 掃視時眼睛先落在值上面。
private struct StatTile: View {
    let title: String
    let value: String
    let symbol: String
    var tint: Color = .secondary

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Image(systemName: symbol)
                    .font(.caption2)
                    .foregroundStyle(tint)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Text(value)
                .font(.callout.weight(.medium))
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 7)
        .padding(.horizontal, 9)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 7))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title):\(value)")
    }
}

struct StatusPanel: View {
    @Bindable var switcher: Switcher
    @Environment(\.openWindow) private var openWindow

    private var s: HelperState { switcher.state }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider().padding(.vertical, 10)
            tiles
            networkRow
            Divider().padding(.vertical, 10)
            controls
            if !switcher.wireguard.tunnels.isEmpty {
                Divider().padding(.vertical, 10)
                WireGuardRows(store: switcher.wireguard)
            }
            Divider().padding(.vertical, 10)
            footer
        }
        .padding(14)
        .frame(width: 330)
    }

    // MARK: 標頭

    private var header: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: switcher.iconName)
                .font(.title2)
                .foregroundStyle(switcher.problem == nil ? Color.accentColor : Color.red)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(switcher.headline)
                    .font(.headline)
                Text(switcher.reason)
                    .font(.caption)
                    .foregroundStyle(switcher.problem == nil ? Color.secondary : Color.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)

            if switcher.busy {
                ProgressView().controlSize(.small)
            }
        }
    }

    // MARK: 三個狀態格

    private var tiles: some View {
        HStack(spacing: 7) {
            StatTile(title: "DNS", value: s.modeLabel, symbol: "globe")
            StatTile(
                title: "跳板",
                value: s.relayRunning ? "\(s.relayLabel) · \(s.relayRoutes.count)" : s.relayLabel,
                symbol: "arrow.triangle.branch",
                tint: s.relayRunning ? .accentColor : .secondary
            )
            if s.tailscaleInstalled {
                StatTile(
                    title: "Tailscale",
                    value: s.tailscaleLabel,
                    symbol: s.tailscaleHealthy
                        ? "checkmark.circle.fill" : "exclamationmark.circle.fill",
                    tint: s.tailscaleHealthy ? .green : .orange
                )
            }
        }
    }

    private var networkRow: some View {
        HStack(spacing: 6) {
            Image(systemName: "cable.connector")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(networkText)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.top, 9)
        .accessibilityLabel("目前網路:\(networkText)")
    }

    private var networkText: String {
        var parts: [String] = []
        if !s.service.isEmpty { parts.append(s.service) }
        if !s.relayNetwork.isEmpty { parts.append(s.relayNetwork) }
        return parts.isEmpty ? "沒有使用中的網路" : parts.joined(separator: " · ")
    }

    // MARK: 控制

    /// **不要用 `LabeledContent`。**
    ///
    /// 在 `MenuBarExtra` 的 `.window` 面板裡包一個 Picker,會讓整個選單列項目
    /// 根本不被建立 —— 不是圖示空白、不是被選單列管理工具藏起來,是連位置都沒有。
    /// 而且行程活得好好的、沒有 crash log、前景執行也不吐任何訊息。
    ///
    /// 二分出來的:面板換成 `Text("x")` 正常 → 拿掉這一節正常 →
    /// 只拿掉 `LabeledContent`、Picker 全部保留,也正常。
    /// 不加 `.labelsHidden()`,也不用 `LabeledContent` 包 —— macOS 本來就會把
    /// `Picker` 的標題排在控制項左邊,那正是要的排版,多包一層沒有好處。
    ///
    /// (查「選單列沒有圖示」時一度以為是這兩者造成的,但後來連先前確認可行的
    /// 測試版本也一起失效,代表當時量到的是環境問題而不是這段程式碼。
    /// 結論撤回,這裡只保留「本來就該這樣寫」的理由。)
    private var controls: some View {
        VStack(alignment: .leading, spacing: 9) {
            Picker("DNS", selection: dnsBinding) {
                ForEach(switchModes) { Text($0.label).tag($0.id) }
            }
            .pickerStyle(.segmented)

            Picker("跳板", selection: relayBinding) {
                ForEach(relayChoices) { Text($0.label).tag($0.id) }
            }
            .pickerStyle(.segmented)
        }
        .disabled(switcher.busy)
    }

    /// 綁定回讀的是「目前狀態」,寫入才送指令 —— 助手拒絕時畫面會自己彈回去,
    /// 因為下一次輪詢帶回來的仍是舊值。不需要另外做失敗回滾。
    private var dnsBinding: Binding<String> {
        Binding(
            get: { s.mode },
            set: { id in
                guard let m = switchModes.first(where: { $0.id == id }) else { return }
                switcher.select(m)
            }
        )
    }

    private var relayBinding: Binding<String> {
        Binding(
            get: { s.relayPolicy },
            set: { id in
                guard let c = relayChoices.first(where: { $0.id == id }) else { return }
                switcher.selectRelay(c)
            }
        )
    }

    // MARK: 底部

    private var footer: some View {
        HStack(spacing: 8) {
            Button {
                NSApp.activate(ignoringOtherApps: true)
                openWindow(id: "relay-manager")
            } label: {
                Label("路由與網域", systemImage: "list.bullet.rectangle")
            }

            Button {
                NSApp.activate(ignoringOtherApps: true)
                openWindow(id: "wg-manager")
            } label: {
                Label("WireGuard", systemImage: "point.3.connected.trianglepath.dotted")
            }

            Spacer(minLength: 0)

            Button {
                switcher.refresh()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .help("重新檢查")
            .accessibilityLabel("重新檢查")

            Button("結束") { NSApplication.shared.terminate(nil) }
                .keyboardShortcut("q")
        }
        .buttonStyle(.borderless)
        .font(.caption)
    }
}

// MARK: - 路由與監看清單

/// 一筆路由或監看目標。`kind` 決定刪不刪得掉。
struct RelayEntry: Identifiable, Hashable {
    let value: String
    let kind: String        // seed / derp / custom / auto
    var id: String { value }

    var badge: String {
        switch kind {
        case "seed": "內建"
        case "derp": "DERP"
        case "auto": "自動"
        default: "自訂"
        }
    }

    var badgeTint: Color {
        switch kind {
        case "seed": .secondary
        case "derp": .blue
        case "auto": .orange
        default: .green
        }
    }

    /// 只有內建種子刪不掉 —— 它一定會被加回來。DERP 刪得掉:
    /// 判定被擋時才會重新補,換到不擋的網路之後就該清得乾淨。
    /// 「自動」刪得掉:helper 會記住,這個網路 24 小時內不再自動加回來。
    var removable: Bool { kind != "seed" }
}

@MainActor
@Observable
final class RelayLists {
    var routes: [RelayEntry] = []
    var watch: [RelayEntry] = []
    var problem: String?
    var busy = false

    func reload() { run("relay-list") }
    func addRoute(_ cidr: String) { run("route-add \(cidr)") }
    func removeRoute(_ cidr: String) { run("route-del \(cidr)") }
    func removeWatch(_ host: String) { run("watch-del \(host)") }
    /// 監看目標是「先測直連、確認被擋才加進路由」,所以加入這件事本身會花好幾秒。
    func addWatch(_ host: String) { run("relay-add \(host)") }

    private func run(_ command: String) {
        busy = true
        problem = nil
        Task.detached(priority: .userInitiated) { [weak self] in
            let outcome = Result { try Helper.sendRaw(command) }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.busy = false
                switch outcome {
                case .failure(let error):
                    self.problem = error.localizedDescription
                case .success(let json):
                    // relay-add 回的是 status 的形狀,沒有清單 —— 那就再要一次。
                    guard json["routeItems"] != nil else { self.reload(); return }
                    self.apply(json)
                }
            }
        }
    }

    private func apply(_ json: [String: Any]) {
        routes = (json["routeItems"] as? [[String: String]] ?? []).compactMap {
            guard let v = $0["cidr"] else { return nil }
            return RelayEntry(value: v, kind: $0["kind"] ?? "custom")
        }
        watch = (json["watchItems"] as? [[String: String]] ?? []).compactMap {
            guard let v = $0["host"] else { return nil }
            return RelayEntry(value: v, kind: $0["kind"] ?? "custom")
        }
    }
}

private struct EntryRow: View {
    let entry: RelayEntry
    let disabled: Bool
    let remove: (String) -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text(entry.value)
                .font(.system(.callout, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 8)
            Text(entry.badge)
                .font(.caption2)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(entry.badgeTint.opacity(0.15), in: Capsule())
                .foregroundStyle(entry.badgeTint)
            if entry.removable {
                Button(role: .destructive) {
                    remove(entry.value)
                } label: {
                    Image(systemName: "minus.circle")
                }
                .buttonStyle(.borderless)
                .disabled(disabled)
                .help("移除")
                .accessibilityLabel("移除 \(entry.value)")
            } else {
                // 佔位,讓有沒有刪除鈕的列對齊 —— 不然清單右緣會參差不齊。
                Image(systemName: "minus.circle")
                    .opacity(0)
                    .accessibilityHidden(true)
            }
        }
        .padding(.vertical, 1)
    }
}

struct RelayManagerView: View {
    @State private var lists = RelayLists()
    @State private var newRoute = ""
    @State private var newHost = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let problem = lists.problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

            section(
                title: "路由",
                note: "這些目的地走跳板,其餘直連。內建與 DERP 由程式維護;「自動」是逐目標判斷或被動偵測學到的,24 小時重測。",
                empty: "路由表是空的",
                emptyHint: "跳板開起來之後會自動補上 Tailscale 的基礎設施。",
                entries: lists.routes,
                remove: lists.removeRoute,
                field: $newRoute,
                placeholder: "1.2.3.4 或 10.0.0.0/8",
                action: "加入",
                submit: { lists.addRoute(newRoute); newRoute = "" }
            )

            section(
                title: "監看目標",
                note: "每個目標分別量直連、WARP、跳板,挑第一條通的;WARP 開著時優先走 WARP。網路換了會重新判斷。",
                empty: "沒有監看目標",
                emptyHint: "加一個常連不上的網域,讓探測器判斷它是不是被擋了。",
                entries: lists.watch,
                remove: lists.removeWatch,
                field: $newHost,
                placeholder: "example.com、example.com:8443 或 192.0.2.7:22",
                action: "測試並加入",
                submit: { lists.addWatch(newHost); newHost = "" }
            )
        }
        .padding(18)
        .frame(width: 480, height: 600)
        .task { lists.reload() }
    }

    @ViewBuilder
    private func section(
        title: String, note: String, empty: String, emptyHint: String,
        entries: [RelayEntry],
        remove: @escaping (String) -> Void,
        field: Binding<String>, placeholder: String, action: String,
        submit: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.headline)
                Text("\(entries.count)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(.quaternary.opacity(0.6), in: Capsule())
                Spacer()
                if lists.busy { ProgressView().controlSize(.small) }
            }
            Text(note).font(.caption).foregroundStyle(.secondary)

            Group {
                if entries.isEmpty {
                    ContentUnavailableView {
                        Label(empty, systemImage: "tray")
                    } description: {
                        Text(emptyHint)
                    }
                } else {
                    List(entries) { entry in
                        EntryRow(entry: entry, disabled: lists.busy, remove: remove)
                    }
                    .listStyle(.inset)
                }
            }
            .frame(height: 190)

            HStack(spacing: 8) {
                TextField(placeholder, text: field)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(submit)
                Button(action, action: submit)
                    .disabled(lists.busy
                        || field.wrappedValue.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
    }
}

// MARK: - WireGuard(helper 管理的隧道)

struct WGTunnel: Identifiable, Hashable {
    let slug: String
    let name: String
    let enabled: Bool
    let interface: String?
    let handshakeAge: Int?
    let allowedIPs: [String]
    let endpoints: [String]
    let routes: [String]
    let error: String?
    var id: String { slug }

    var isUp: Bool { interface != nil }

    /// 「介面在」不等於「通」。WireGuard 沒有連線的概念,只有最後一次握手 ——
    /// 超過三分鐘沒握手,對端多半已經收不到我們了(WireGuard 自己的重新握手週期是兩分鐘)。
    var healthy: Bool { isUp && (handshakeAge.map { $0 < 180 } ?? false) }

    var statusText: String {
        if let error { return error }
        guard let interface else { return enabled ? "正在重新連線" : "未連線" }
        guard let age = handshakeAge else { return "\(interface) · 還沒握手" }
        let ago = age < 60 ? "\(age) 秒前" : "\(age / 60) 分鐘前"
        return "\(interface) · 握手 \(ago)"
    }
}

@MainActor
@Observable
final class WireGuardStore {
    var tunnels: [WGTunnel] = []
    var toolsReady = true
    var problem: String?
    var busy = false

    func reload() { send("wg-list", busy: false) }
    func set(_ slug: String, on: Bool) { send(on ? "wg-up \(slug)" : "wg-down \(slug)", busy: true) }
    func delete(_ slug: String) { send("wg-delete \(slug)", busy: true) }

    /// 接受從 WireGuard App 匯出的 `.conf`,或它「Export Tunnels to Zip」的 zip。
    func importFiles(_ urls: [URL]) {
        var payloads: [String] = []
        var unreadable: [String] = []
        for url in urls {
            let found = Self.configs(in: url)
            if found.isEmpty { unreadable.append(url.lastPathComponent) }
            for (name, text) in found {
                guard let json = try? JSONSerialization.data(withJSONObject: ["name": name, "conf": text])
                else { continue }
                payloads.append(json.base64EncodedString())
            }
        }
        if !unreadable.isEmpty {
            problem = "讀不到 WireGuard 設定:\(unreadable.joined(separator: "、"))"
        }
        guard !payloads.isEmpty else { return }
        busy = true
        Task.detached(priority: .userInitiated) { [weak self] in
            var last: Result<[String: Any], Error>?
            var failures: [String] = []
            for p in payloads {
                let r = Result { try Helper.sendRaw("wg-import \(p)") }
                if case .failure(let e) = r { failures.append(e.localizedDescription) }
                last = r
            }
            let failed = failures
            let final = last
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.busy = false
                if !failed.isEmpty { self.problem = failed.joined(separator: "\n") }
                if case .success(let json)? = final { self.apply(json) } else { self.reload() }
            }
        }
    }

    /// 檔名(去掉副檔名)當成預設的隧道名稱 —— WireGuard App 匯出時就是用隧道名稱命名檔案的。
    nonisolated private static func configs(in url: URL) -> [(String, String)] {
        if url.pathExtension.lowercased() == "zip" {
            let tmp = FileManager.default.temporaryDirectory
                .appendingPathComponent("wg-import-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: tmp) }
            let unzip = Process()
            unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            unzip.arguments = ["-x", "-k", url.path, tmp.path]
            do { try unzip.run(); unzip.waitUntilExit() } catch { return [] }
            guard unzip.terminationStatus == 0,
                  let walker = FileManager.default.enumerator(at: tmp, includingPropertiesForKeys: nil)
            else { return [] }
            return walker.compactMap { $0 as? URL }
                .filter { $0.pathExtension.lowercased() == "conf" && !$0.lastPathComponent.hasPrefix("._") }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
                .compactMap { f in
                    (try? String(contentsOf: f, encoding: .utf8)).map {
                        (f.deletingPathExtension().lastPathComponent, $0)
                    }
                }
        }
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return [(url.deletingPathExtension().lastPathComponent, text)]
    }

    private func send(_ command: String, busy showBusy: Bool) {
        if showBusy { busy = true; problem = nil }
        Task.detached(priority: .userInitiated) { [weak self] in
            let outcome = Result { try Helper.sendRaw(command) }
            await MainActor.run { [weak self] in
                guard let self else { return }
                if showBusy { self.busy = false }
                switch outcome {
                case .success(let json): self.apply(json)
                case .failure(let error):
                    // 輪詢失敗不蓋掉清單 —— 助手暫時沒回應時,畫面維持上一次的狀態
                    // 比整個清空好認得多。使用者按的動作失敗才顯示。
                    if showBusy { self.problem = error.localizedDescription }
                    if showBusy { self.reload() }
                }
            }
        }
    }

    private func apply(_ json: [String: Any]) {
        toolsReady = json["toolsReady"] as? Bool ?? true
        guard let items = json["tunnels"] as? [[String: Any]] else { return }
        tunnels = items.compactMap { t in
            guard let slug = t["slug"] as? String else { return nil }
            return WGTunnel(
                slug: slug,
                name: t["name"] as? String ?? slug,
                enabled: t["enabled"] as? Bool ?? false,
                interface: t["interface"] as? String,
                handshakeAge: t["handshakeAge"] as? Int,
                allowedIPs: t["allowedIPs"] as? [String] ?? [],
                endpoints: t["endpoints"] as? [String] ?? [],
                routes: t["routes"] as? [String] ?? [],
                error: t["error"] as? String)
        }
    }
}

/// 面板裡的開關列。詳細資訊與匯入/刪除在 WireGuard 視窗。
struct WireGuardRows: View {
    let store: WireGuardStore

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("WireGuard").font(.caption).foregroundStyle(.secondary)
                Spacer()
                if store.busy { ProgressView().controlSize(.mini) }
            }
            ForEach(store.tunnels) { t in
                Toggle(isOn: Binding(get: { t.enabled }, set: { store.set(t.slug, on: $0) })) {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(t.healthy ? Color.green : (t.isUp ? Color.orange : Color.secondary.opacity(0.4)))
                            .frame(width: 7, height: 7)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 0) {
                            Text(t.name).font(.callout)
                            Text(t.statusText).font(.caption2).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle)
                        }
                    }
                }
                .toggleStyle(.switch)
                .controlSize(.mini)
                .disabled(store.busy || t.error != nil)
            }
            if let problem = store.problem {
                Text(problem).font(.caption2).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct WireGuardManagerView: View {
    @State private var store = WireGuardStore()
    @State private var pendingDelete: WGTunnel?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("WireGuard 隧道").font(.headline)
                Spacer()
                if store.busy { ProgressView().controlSize(.small) }
                Button("匯入設定檔…", action: pickFiles).disabled(store.busy)
            }
            Text("由 Network Switcher 直接執行,可以同時開好幾條。設定檔的 DNS 不會變成全機預設;"
                 + "要解析內部名稱,在設定檔加 `# Domains = corp.example`。"
                 + "同一條不要在官方 WireGuard App 裡同時連。")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if !store.toolsReady {
                Label("找不到 wireguard-go 或 wg —— 先執行 brew install wireguard-tools wireguard-go",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(.orange)
            }
            if let problem = store.problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(.red)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if store.tunnels.isEmpty {
                ContentUnavailableView {
                    Label("還沒有隧道", systemImage: "point.3.connected.trianglepath.dotted")
                } description: {
                    Text("在 WireGuard App 用「Export Tunnels to Zip」匯出,再從這裡匯入 zip 或 .conf。")
                }
                .frame(maxHeight: .infinity)
            } else {
                List(store.tunnels) { t in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(t.name).font(.body.weight(.medium))
                            Text(t.statusText).font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Toggle("", isOn: Binding(get: { t.enabled },
                                                     set: { store.set(t.slug, on: $0) }))
                                .toggleStyle(.switch).controlSize(.small).labelsHidden()
                                .disabled(store.busy || t.error != nil)
                                .accessibilityLabel("連線 \(t.name)")
                            Button(role: .destructive) { pendingDelete = t } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                            .disabled(store.busy)
                            .help("刪除")
                            .accessibilityLabel("刪除 \(t.name)")
                        }
                        detail("端點", t.endpoints)
                        detail("AllowedIPs", t.allowedIPs)
                        if !t.routes.isEmpty { detail("路由", t.routes) }
                    }
                    .padding(.vertical, 3)
                }
                .listStyle(.inset)
            }
        }
        .padding(18)
        .frame(width: 520, height: 520)
        .task { store.reload() }
        .confirmationDialog("刪除「\(pendingDelete?.name ?? "")」?",
                            isPresented: Binding(get: { pendingDelete != nil },
                                                 set: { if !$0 { pendingDelete = nil } })) {
            Button("刪除", role: .destructive) {
                if let t = pendingDelete { store.delete(t.slug) }
                pendingDelete = nil
            }
        } message: {
            Text("會先斷線,再刪掉 helper 保存的設定檔(含私鑰)。官方 App 裡的那份不受影響。")
        }
    }

    private func detail(_ title: String, _ values: [String]) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(title).font(.caption2).foregroundStyle(.secondary).frame(width: 70, alignment: .leading)
            Text(values.isEmpty ? "—" : values.joined(separator: "  "))
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func pickFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        var types: [UTType] = [.zip]
        if let conf = UTType(filenameExtension: "conf") { types.append(conf) }
        panel.allowedContentTypes = types
        panel.message = "選 WireGuard App 匯出的 zip,或單一 .conf"
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK else { return }
        store.importFiles(panel.urls)
    }
}

// MARK: - App

@main
struct NetworkSwitcherApp: App {
    @State private var switcher = Switcher()

    var body: some Scene {
        MenuBarExtra {
            StatusPanel(switcher: switcher)
        } label: {
            // 用 SF Symbol 而不是自製 PNG:系統會依選單列明暗自動處理,
            // 而且符號本身就帶語意(盾牌的填充程度 = 保護到什麼程度)。
            Image(systemName: switcher.iconName)
                .accessibilityLabel("Network Switcher — \(switcher.headline)")
        }
        // .menu 只放得下純文字,排不出層級。狀態面板需要 .window。
        .menuBarExtraStyle(.window)

        // 面板裡塞不下清單編輯。這個視窗預設不開,LSUIElement 的 App
        // 要先 activate 才會跑到前景 —— 否則按了看起來像沒反應。
        Window("跳板路由與網域", id: "relay-manager") {
            RelayManagerView()
        }
        .windowResizability(.contentSize)

        Window("WireGuard", id: "wg-manager") {
            WireGuardManagerView()
        }
        .windowResizability(.contentSize)
    }
}
