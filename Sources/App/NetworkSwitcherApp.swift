// Network Switcher — 選單列切換器
//
// 本身不需要 root。所有特權操作交給常駐的 helper daemon(unix socket)。
//
// 選單的排版原則:最上面一行回答「現在到底是什麼狀態」,底下才是可以按的東西。
// 舊版把四個模式擺在最上面、狀態塞在中間,結果最常做的事(看一眼確認沒事)
// 反而要先讀完一串選項。

import AppKit
import SwiftUI

// MARK: - 模式

struct SwitchMode: Identifiable, Hashable {
    /// 同時是 Resources 裡圖示的檔名(mode-<id>.png)。
    let id: String
    let label: String
    let detail: String
}

let switchModes: [SwitchMode] = [
    SwitchMode(id: "outside", label: "牆外的世界",
               detail: "經自家伺服器中繼到公開解析器"),
    SwitchMode(id: "default", label: "原始狀態",
               detail: "交還 DHCP"),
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

/// 選單列圖示。標成 template 之後,系統會依選單列明暗自動反轉顏色。
func modeIcon(_ modeID: String) -> NSImage {
    let known = switchModes.contains { $0.id == modeID }
    let image = known
        ? NSImage(named: "mode-\(modeID)")
        : NSImage(systemSymbolName: "questionmark", accessibilityDescription: nil)
    return decorate(image)
}

/// 助手本身出問題時的圖示。
///
/// 以前不管是「助手掛了」還是「DNS 是你自己在系統設定裡填的」,選單列都是同一個問號,
/// 分不出來 —— 而這兩件事該做的處置完全不同。壞掉用驚嘆號,問號留給真正的未知模式。
func troubleIcon() -> NSImage {
    decorate(NSImage(systemSymbolName: "exclamationmark.triangle",
                     accessibilityDescription: nil))
}

private func decorate(_ image: NSImage?) -> NSImage {
    let icon = image ?? NSImage()
    icon.isTemplate = true
    icon.size = NSSize(width: 18, height: 18)
    return icon
}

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
    var tailscale: String = "unknown"
    var tailscaleWarnings: Int = 0

    var modeLabel: String {
        switchModes.first { $0.id == mode }?.label ?? "自訂"
    }

    /// 「自動(智慧)」— 使用者要的跟實際結果是兩件事,兩個都要看得到。
    /// 只顯示其中一個的話,自動判斷把跳板關掉時看起來會像是使用者自己關的。
    var relayLabel: String {
        let effective = relayChoices.first { $0.id == relayMode }?.label ?? "關閉"
        guard relayPolicy == "auto" else { return "跳板\(effective)" }
        return "跳板自動(\(effective))"
    }

    /// nil 代表這台根本沒裝 Tailscale,那就不要在選單上佔一格。
    var tailscaleLabel: String? {
        switch tailscale {
        case "absent": nil
        case "Running": tailscaleWarnings == 0 ? "Tailscale ✓" : "Tailscale ⚠ \(tailscaleWarnings)"
        case "Stopped": "Tailscale 停用"
        default: "Tailscale \(tailscale)"
        }
    }
}

enum Helper {
    static let path = "/var/run/tw.haco.networkswitcher.sock"

    /// 切換模式時助手要實際查詢解析器通不通,慢的時候要十幾秒。
    /// 自動跳板的偵測也在這條路徑上,所以不能抓太短。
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
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout,
                   socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout,
                   socklen_t(MemoryLayout<timeval>.size))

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
final class Switcher: ObservableObject {
    @Published var state = HelperState()
    @Published var problem: String?
    @Published var busy = false

    private var poller: Timer?

    init() {
        // 啟動就問一次 — 否則選單列圖示會一直是問號,直到使用者第一次打開選單。
        refresh()
        // 定期同步:使用者也可能從系統設定直接改 DNS,圖示要跟得上。
        poller = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    /// 所有與助手的往返都走背景執行緒。
    ///
    /// 助手切換模式前會實際發查詢確認解析器活著,慢的時候要十幾秒。
    /// 這件事若留在主執行緒上做,整個選單會凍住 —— 使用者只會看到 App 當掉。
    private func perform(_ command: String, busywait: Bool) {
        if busywait { busy = true }
        Task.detached(priority: .userInitiated) { [weak self] in
            let outcome: Result<HelperState, Error>
            do {
                outcome = .success(try Helper.send(command))
            } catch {
                outcome = .failure(error)
            }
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

    func refresh() { perform("status", busywait: false) }

    func select(_ mode: SwitchMode) { perform("set \(mode.id)", busywait: true) }

    func selectRelay(_ choice: RelayChoice) { perform("relay \(choice.id)", busywait: true) }

    /// 選單列圖示 — 用目前模式決定,一眼看得出在哪個世界。
    /// 助手連不上時改用警告圖示,才不會跟「未知模式」混在一起。
    var icon: NSImage { problem == nil ? modeIcon(state.mode) : troubleIcon() }

    /// 最上面那一行。壞掉的時候直接講壞在哪,不要還在報告 DNS 模式。
    var headline: String {
        if let problem { return problem }
        var parts = [state.modeLabel, state.relayLabel]
        if let ts = state.tailscaleLabel { parts.append(ts) }
        return parts.joined(separator: " · ")
    }

    /// 第二行:這些狀態是掛在哪個網路上的。
    var subline: String {
        var parts: [String] = []
        if !state.service.isEmpty { parts.append(state.service) }
        if !state.relayNetwork.isEmpty { parts.append(state.relayNetwork) }
        return parts.joined(separator: " · ")
    }
}

// MARK: - 路由與監看清單

/// 一筆路由或監看目標。`kind` 決定刪不刪得掉。
struct RelayEntry: Identifiable, Hashable {
    let value: String
    let kind: String        // seed / derp / custom
    var id: String { value }

    var badge: String {
        switch kind {
        case "seed": "內建"
        case "derp": "DERP"
        default: "自訂"
        }
    }
    /// 只有內建種子刪不掉 —— 它一定會被加回來。DERP 刪得掉:
    /// 判定被擋時才會重新補,換到不擋的網路之後就該清得乾淨。
    var removable: Bool { kind != "seed" }
}

@MainActor
final class RelayLists: ObservableObject {
    @Published var routes: [RelayEntry] = []
    @Published var watch: [RelayEntry] = []
    @Published var problem: String?
    @Published var busy = false

    func reload() { run("relay-list") }

    func addRoute(_ cidr: String) { run("route-add \(cidr)") }
    func removeRoute(_ cidr: String) { run("route-del \(cidr)") }
    func removeWatch(_ host: String) { run("watch-del \(host)") }
    /// 監看目標是「先測直連、確認被擋才加進路由」,所以加入這件事本身會花好幾秒。
    func addWatch(_ host: String) { run("relay-add \(host)") }

    private func run(_ command: String) {
        busy = true
        problem = nil
        Task.detached(priority: .userInitiated) {
            let outcome: Result<[String: Any], Error>
            do { outcome = .success(try Helper.sendRaw(command)) }
            catch { outcome = .failure(error) }

            await MainActor.run { [weak self] in
                guard let self else { return }
                self.busy = false
                switch outcome {
                case .failure(let error):
                    self.problem = error.localizedDescription
                case .success(let json):
                    // relay-add 回的是 status 的形狀,沒有清單 —— 那就再要一次。
                    guard json["routeItems"] != nil else {
                        self.reload()
                        return
                    }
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

struct RelayManagerView: View {
    @StateObject private var lists = RelayLists()
    @State private var newRoute = ""
    @State private var newHost = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let problem = lists.problem {
                Text(problem)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }

            section(
                title: "路由",
                note: "這些目的地走跳板,其餘直連。內建與 DERP 由程式維護,刪了會被加回來。",
                entries: lists.routes,
                remove: lists.removeRoute,
                field: $newRoute,
                placeholder: "1.2.3.4 或 10.0.0.0/8",
                action: "加入",
                submit: { lists.addRoute(newRoute); newRoute = "" }
            )

            section(
                title: "監看網域",
                note: "會先測直連,確認被擋才把該網域的位址加進路由。",
                entries: lists.watch,
                remove: lists.removeWatch,
                field: $newHost,
                placeholder: "example.com",
                action: "測試並加入",
                submit: { lists.addWatch(newHost); newHost = "" }
            )
        }
        .padding(20)
        .frame(width: 460, height: 560)
        .onAppear { lists.reload() }
    }

    @ViewBuilder
    private func section(
        title: String, note: String, entries: [RelayEntry],
        remove: @escaping (String) -> Void,
        field: Binding<String>, placeholder: String, action: String,
        submit: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(.headline)
                Spacer()
                Text(verbatim: "\(entries.count)").foregroundStyle(.secondary)
            }
            Text(note).font(.caption).foregroundStyle(.secondary)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(entries) { entry in
                        HStack {
                            Text(verbatim: entry.value)
                                .font(.system(.body, design: .monospaced))
                            Spacer()
                            Text(entry.badge)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if entry.removable {
                                Button {
                                    remove(entry.value)
                                } label: {
                                    Image(systemName: "minus.circle")
                                }
                                .buttonStyle(.borderless)
                                .disabled(lists.busy)
                            }
                        }
                        .padding(.vertical, 3)
                        Divider()
                    }
                }
            }
            .frame(maxHeight: 180)

            HStack {
                TextField(placeholder, text: field)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(submit)
                Button(action, action: submit)
                    .disabled(lists.busy || field.wrappedValue.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
    }
}

// MARK: - 介面

struct MenuContent: View {
    @ObservedObject var switcher: Switcher
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text(verbatim: switcher.headline)
        if !switcher.subline.isEmpty {
            Text(verbatim: switcher.subline)
        }

        Divider()

        ForEach(switchModes) { mode in
            Button {
                switcher.select(mode)
            } label: {
                Image(nsImage: modeIcon(mode.id))
                Text(verbatim: "\(switcher.state.mode == mode.id ? "✓ " : "   ")\(mode.label)")
            }
            .disabled(switcher.busy)
        }

        Divider()

        Menu("跳板 — \(relayChoices.first { $0.id == switcher.state.relayPolicy }?.label ?? "自動")") {
            ForEach(relayChoices) { choice in
                Button {
                    switcher.selectRelay(choice)
                } label: {
                    Text(verbatim: "\(switcher.state.relayPolicy == choice.id ? "✓ " : "   ")\(choice.label) — \(choice.detail)")
                }
                .disabled(switcher.busy)
            }
        }

        Button("路由與網域…") {
            NSApp.activate(ignoringOtherApps: true)
            openWindow(id: "relay-manager")
        }
        Button("重新檢查") { switcher.refresh() }

        Divider()

        Button("結束") { NSApplication.shared.terminate(nil) }
            .keyboardShortcut("q")
    }
}

@main
struct NetworkSwitcherApp: App {
    @StateObject private var switcher = Switcher()

    var body: some Scene {
        MenuBarExtra {
            MenuContent(switcher: switcher)
                .onAppear { switcher.refresh() }
        } label: {
            Image(nsImage: switcher.icon)
        }
        .menuBarExtraStyle(.menu)

        // 選單裡塞不下清單編輯。這個視窗預設不開,LSUIElement 的 App
        // 要先 activate 才會跑到前景 —— 否則按了看起來像沒反應。
        Window("跳板路由與網域", id: "relay-manager") {
            RelayManagerView()
        }
        .windowResizability(.contentSize)
    }
}
