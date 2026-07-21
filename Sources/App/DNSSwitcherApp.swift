// DNS Switcher — 選單列切換器
//
// 本身不需要 root。所有特權操作交給常駐的 helper daemon(unix socket)。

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
    SwitchMode(id: "campus", label: "校內解析器",
               detail: "192.0.2.1 · 解得到校內資源"),
    SwitchMode(id: "tunnel", label: "挖地道",
               detail: "自架加密 DNS · dns.example.com"),
    SwitchMode(id: "outside", label: "牆外的世界",
               detail: "經自家伺服器中繼到公開解析器"),
    SwitchMode(id: "default", label: "原始狀態",
               detail: "交還 DHCP"),
]

/// 選單列圖示。標成 template 之後,系統會依選單列明暗自動反轉顏色。
func modeIcon(_ modeID: String) -> NSImage {
    let known = switchModes.contains { $0.id == modeID }
    let image = known
        ? NSImage(named: "mode-\(modeID)")
        : NSImage(systemSymbolName: "questionmark", accessibilityDescription: nil)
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
    var relayMode: String = "off"
    var relayRunning: Bool = false
    var relayRoutes: [String] = []
}

/// 跳板模式。off 直連,smart 只導被擋的目的地,all 全部走跳板。
struct RelayChoice: Identifiable, Hashable {
    let id: String
    let label: String
    let detail: String
}

let relayChoices: [RelayChoice] = [
    RelayChoice(id: "off", label: "關閉", detail: "全部直連"),
    RelayChoice(id: "smart", label: "智慧", detail: "只有被擋的目的地走跳板"),
    RelayChoice(id: "all", label: "全部", detail: "所有 TCP 走跳板"),
]

enum Helper {
    static let path = "/var/run/tw.haco.dnsswitcher.sock"

    static func send(_ command: String) throws -> HelperState {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw HelperError.notInstalled }
        defer { close(fd) }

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
        return HelperState(
            mode: json["mode"] as? String ?? "unknown",
            service: json["service"] as? String ?? "",
            servers: json["servers"] as? [String] ?? [],
            relayMode: json["relayMode"] as? String ?? "off",
            relayRunning: json["relayRunning"] as? Bool ?? false,
            relayRoutes: json["relayRoutes"] as? [String] ?? []
        )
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

    func refresh() {
        do {
            state = try Helper.send("status")
            problem = nil
        } catch {
            problem = error.localizedDescription
        }
    }

    func select(_ mode: SwitchMode) {
        busy = true
        defer { busy = false }
        do {
            state = try Helper.send("set \(mode.id)")
            problem = nil
        } catch {
            problem = error.localizedDescription
            refresh()
        }
    }

    func selectRelay(_ choice: RelayChoice) {
        busy = true
        defer { busy = false }
        do {
            state = try Helper.send("relay \(choice.id)")
            problem = nil
        } catch {
            problem = error.localizedDescription
            refresh()
        }
    }

    /// 把一個碰壁的網域交給探測器:直連失敗、經跳板成功就自動加進路由表。
    func addBlockedHost(_ host: String) {
        busy = true
        defer { busy = false }
        do {
            state = try Helper.send("relay-add \(host)")
            problem = state.relayRoutes.isEmpty ? nil : nil
            refresh()
        } catch {
            problem = error.localizedDescription
        }
    }

    /// 選單列圖示 — 用目前模式決定,一眼看得出在哪個世界。
    var icon: NSImage { modeIcon(state.mode) }
}

// MARK: - 介面

struct MenuContent: View {
    @ObservedObject var switcher: Switcher

    var body: some View {
        if let problem = switcher.problem {
            Text(problem)
            Divider()
        }

        ForEach(switchModes) { mode in
            Button {
                switcher.select(mode)
            } label: {
                Image(nsImage: modeIcon(mode.id))
                Text(verbatim: "\(switcher.state.mode == mode.id ? "✓ " : "   ")\(mode.label) — \(mode.detail)")
            }
            .disabled(switcher.busy)
        }

        Divider()

        if switcher.state.servers.isEmpty {
            Text(verbatim: "目前:DHCP 指定 · \(switcher.state.service)")
        } else {
            Text(verbatim: "目前:\(switcher.state.servers.joined(separator: ", ")) · \(switcher.state.service)")
        }

        Divider()

        Menu("跳板 — \(relayChoices.first { $0.id == switcher.state.relayMode }?.label ?? "關閉")") {
            ForEach(relayChoices) { choice in
                Button {
                    switcher.selectRelay(choice)
                } label: {
                    Text(verbatim: "\(switcher.state.relayMode == choice.id ? "✓ " : "   ")\(choice.label) — \(choice.detail)")
                }
                .disabled(switcher.busy)
            }
            Divider()
            Button("加入被擋的網域…") { promptForBlockedHost(switcher) }
                .disabled(switcher.busy)
            if !switcher.state.relayRoutes.isEmpty {
                Divider()
                Text(verbatim: "路由 \(switcher.state.relayRoutes.count) 條")
            }
        }

        Button("重新檢查") { switcher.refresh() }
        Divider()
        Button("結束") { NSApplication.shared.terminate(nil) }
            .keyboardShortcut("q")
    }
}

/// 選單本身放不下文字輸入,用一個小視窗接。
@MainActor
func promptForBlockedHost(_ switcher: Switcher) {
    NSApp.activate(ignoringOtherApps: true)
    let alert = NSAlert()
    alert.messageText = "加入被擋的網域"
    alert.informativeText = "會先測試直連。確認連不上、但經跳板可以之後,自動加進跳板路由。"
    alert.addButton(withTitle: "測試並加入")
    alert.addButton(withTitle: "取消")

    let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
    field.placeholderString = "example.com"
    alert.accessoryView = field
    alert.window.initialFirstResponder = field

    guard alert.runModal() == .alertFirstButtonReturn else { return }
    let host = field.stringValue.trimmingCharacters(in: .whitespaces)
    guard !host.isEmpty else { return }
    switcher.addBlockedHost(host)
}

@main
struct DNSSwitcherApp: App {
    @StateObject private var switcher = Switcher()

    var body: some Scene {
        MenuBarExtra {
            MenuContent(switcher: switcher)
                .onAppear { switcher.refresh() }
        } label: {
            Image(nsImage: switcher.icon)
        }
        .menuBarExtraStyle(.menu)
    }
}
