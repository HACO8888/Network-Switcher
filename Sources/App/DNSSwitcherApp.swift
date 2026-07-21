// DNS Switcher — 選單列切換器
//
// 本身不需要 root。所有特權操作交給常駐的 helper daemon(unix socket)。

import SwiftUI

// MARK: - 模式

struct SwitchMode: Identifiable, Hashable {
    let id: String
    let symbol: String
    let label: String
    let detail: String
}

let switchModes: [SwitchMode] = [
    SwitchMode(id: "campus", symbol: "graduationcap", label: "校內解析器",
               detail: "192.0.2.1 · 解得到校內資源"),
    SwitchMode(id: "tunnel", symbol: "arrow.triangle.branch", label: "挖地道",
               detail: "自架加密 DNS · dns.example.com"),
    SwitchMode(id: "outside", symbol: "globe", label: "牆外的世界",
               detail: "公開加密 DNS · Cloudflare + Google"),
    SwitchMode(id: "default", symbol: "arrow.uturn.backward", label: "原始狀態",
               detail: "交還 DHCP"),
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
}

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
            servers: json["servers"] as? [String] ?? []
        )
    }
}

// MARK: - 狀態

@MainActor
final class Switcher: ObservableObject {
    @Published var state = HelperState()
    @Published var problem: String?
    @Published var busy = false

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

    /// 選單列圖示 — 用目前模式決定,一眼看得出在哪個世界。
    var symbol: String {
        switchModes.first { $0.id == state.mode }?.symbol ?? "questionmark"
    }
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

        Button("重新檢查") { switcher.refresh() }
        Divider()
        Button("結束") { NSApplication.shared.terminate(nil) }
            .keyboardShortcut("q")
    }
}

@main
struct DNSSwitcherApp: App {
    @StateObject private var switcher = Switcher()

    var body: some Scene {
        MenuBarExtra {
            MenuContent(switcher: switcher)
                .onAppear { switcher.refresh() }
        } label: {
            Image(systemName: switcher.symbol)
        }
        .menuBarExtraStyle(.menu)
    }
}
