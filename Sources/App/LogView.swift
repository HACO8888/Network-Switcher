// 「紀錄」視窗:剛才到底發生了什麼。
//
// 助手自己會切換、重試、修復,而這些事原本只寫在 /var/log 裡 —— 使用者看到的是「網路怪怪的」,
// 不知道是換了網路、跳板斷了重連、還是真的壞了。

import AppKit
import SwiftUI

struct LogLine: Identifiable, Hashable {
    let id: Int
    let time: String
    let text: String

    var isProblem: Bool { text.hasPrefix("!!") || text.contains("失敗") || text.contains("沒有回應") }
    var message: String { text.hasPrefix("!!") ? text.dropFirst(2).trimmingCharacters(in: .whitespaces) : text }

    var symbol: String {
        if isProblem { return "exclamationmark.triangle.fill" }
        if text.contains("helper 啟動") { return "power" }
        if text.contains("校園 VPN") { return "graduationcap" }
        if text.contains("WireGuard") { return "lock.shield" }
        if text.contains("WARP") { return "cloud" }
        if text.contains("被動偵測") || text.contains("自動繞道") { return "wand.and.stars" }
        if text.contains("跳板") || text.contains("路由") || text.contains("重導") { return "arrow.triangle.branch" }
        if text.contains("DNS") || text.contains("解析") || text.contains("hosts") { return "network" }
        if text.contains("網路") { return "wifi" }
        return "circle.fill"
    }

    /// `MM-dd HH:mm:ss  訊息`;沒有時間開頭的是上一行的延續(指令的多行輸出),併回去。
    static func parse(_ raw: String) -> [LogLine] {
        var out: [LogLine] = []
        for line in raw.split(whereSeparator: \.isNewline) {
            let text = String(line)
            if text.range(of: #"^\d\d-\d\d \d\d:\d\d:\d\d  "#, options: .regularExpression) != nil {
                out.append(LogLine(id: out.count, time: String(text.prefix(14)), text: String(text.dropFirst(16))))
            } else if let last = out.popLast() {
                out.append(LogLine(id: last.id, time: last.time,
                                   text: last.text + " " + text.trimmingCharacters(in: .whitespaces)))
            }
        }
        return out
    }
}

@MainActor
@Observable
final class LogStore {
    nonisolated static let path = "/var/log/networkswitcher-helper.log"
    private(set) var lines: [LogLine] = []
    private(set) var readable = true
    @ObservationIgnored private var stamp: Date?

    func reload() {
        let known = stamp
        Task {
            let result = await Task.detached { Self.tail(unlessModifiedAt: known) }.value
            switch result {
            case .unchanged: break
            case .unreadable: readable = false
            case .fresh(let fresh, let at): readable = true; lines = fresh; stamp = at
            }
        }
    }

    private enum Outcome: Sendable { case unchanged, unreadable, fresh([LogLine], Date?) }

    /// 只讀尾巴。整份最大 512 KB,每兩秒重讀重排一次沒有必要。
    nonisolated private static func tail(unlessModifiedAt known: Date?) -> Outcome {
        let at = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
        if let at, at == known { return .unchanged }
        guard let file = FileHandle(forReadingAtPath: path) else { return .unreadable }
        defer { try? file.close() }
        let size = (try? file.seekToEnd()) ?? 0
        try? file.seek(toOffset: size > 65536 ? size - 65536 : 0)
        let data = (try? file.readToEnd()) ?? Data()
        return .fresh(LogLine.parse(String(decoding: data, as: UTF8.self)), at)
    }
}

struct LogView: View {
    @State private var store = LogStore()
    @State private var filter = ""
    @State private var problemsOnly = false
    @State private var copied = false

    private var shown: [LogLine] {
        store.lines.reversed().filter {
            (!problemsOnly || $0.isProblem) && (filter.isEmpty || $0.text.localizedCaseInsensitiveContains(filter))
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Label("最近的紀錄", systemImage: "clock.arrow.circlepath").font(.headline)
                Spacer()
                Toggle(isOn: $problemsOnly) { Label("只看問題", systemImage: "exclamationmark.triangle") }
                    .toggleStyle(.button)
                Button(action: copyDiagnostics) {
                    Label(copied ? "已複製" : "複製診斷資訊", systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .help("把目前狀態與最近的紀錄放進剪貼簿(包含你的 IP 與網路名稱,貼給別人前先看一眼)")
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: LogStore.path)])
                } label: { Label("在 Finder 顯示", systemImage: "folder") }
            }
            List(shown) { line in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: line.symbol)
                        .foregroundStyle(line.isProblem ? Color.orange : .secondary)
                        .frame(width: 18)
                        .accessibilityLabel(line.isProblem ? "問題" : "")
                    Text(line.time).font(.small.monospaced()).foregroundStyle(.secondary)
                    Text(line.message).font(.callout).textSelection(.enabled)
                        .lineLimit(4).fixedSize(horizontal: false, vertical: true)
                }
            }
            .listStyle(.inset)
            .clipShape(RoundedRectangle(cornerRadius: 7))
            .overlay {
                if !store.readable {
                    ContentUnavailableView("讀不到紀錄檔", systemImage: "doc.questionmark",
                                           description: Text(LogStore.path))
                } else if shown.isEmpty {
                    ContentUnavailableView(problemsOnly ? "最近沒有問題" : "沒有符合的紀錄",
                                           systemImage: problemsOnly ? "checkmark.seal" : "magnifyingglass")
                }
            }
        }
        .padding(18)
        .frame(minWidth: 620, idealWidth: 720, minHeight: 400, idealHeight: 560)
        .searchable(text: $filter, prompt: "搜尋")
        .whileVisible(every: 2) { store.reload() }
    }

    private func copyDiagnostics() {
        let recent = store.lines.suffix(150).map { "\($0.time)  \($0.text)" }.joined(separator: "\n")
        Task {
            var head = "助手沒有回應"
            switch await Helper.request("status", timeout: Helper.queryTimeout) {
            case .success(var r):
                // 路由一百多條,貼出來只會淹掉重點;條數就夠。
                var json = r.json
                json["relayRoutes"] = (json["relayRoutes"] as? [String])?.count
                r = Helper.Reply(json: json)
                if let d = try? JSONSerialization.data(withJSONObject: r.json, options: [.prettyPrinted, .sortedKeys]) {
                    head = String(decoding: d, as: UTF8.self)
                }
            case .failure(let e): head = e.localizedDescription
            }
            let os = ProcessInfo.processInfo.operatingSystemVersionString
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString("macOS \(os)\n\n\(head)\n\n\(recent)\n", forType: .string)
            copied = true
            try? await Task.sleep(for: .seconds(2))
            copied = false
        }
    }
}
