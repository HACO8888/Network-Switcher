// WireGuard(helper 管理的隧道):面板裡的開關列與管理視窗。

import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct WGTunnel: Identifiable, Hashable {
    let slug: String
    let name: String
    let enabled: Bool
    let interface: String?
    let handshakeAge: Int?
    let allowedIPs: [String]
    let endpoints: [String]
    let domains: [String]
    let routes: [String]
    let error: String?
    var id: String { slug }

    var isUp: Bool { interface != nil }

    /// 「介面在」不等於「通」。WireGuard 沒有連線的概念,只有最後一次握手 ——
    /// 超過三分鐘沒握手,對端多半已經收不到我們了(WireGuard 自己的重新握手週期是兩分鐘)。
    var healthy: Bool { isUp && (handshakeAge.map { $0 < 180 } ?? false) }

    var statusText: String {
        if let error { return error }
        guard isUp else { return enabled ? "正在重新連線" : "未連線" }
        // 沒有流量就不會握手,所以這不代表對方有問題 —— 兩種情況從這裡分不出來,照實說。
        guard let age = handshakeAge else { return "已開啟,有流量時才會連線" }
        switch age {
        case ..<180: return "已連線"
        case ..<3600: return "閒置中 · \(age / 60) 分鐘前有回應"
        default: return "閒置中 · \(age / 3600) 小時前有回應"
        }
    }

    var symbol: String {
        if error != nil { return "exclamationmark.triangle.fill" }
        if healthy { return "lock.shield.fill" }
        // 最近沒流量:WireGuard 閒置時本來就不說話,不是故障。
        if isUp { return "lock.shield" }
        return enabled ? "lock.trianglebadge.exclamationmark" : "lock.open"
    }

    var tint: Color {
        if error != nil { return .red }
        if healthy { return .green }
        if isUp { return .secondary }
        return enabled ? .orange : .secondary
    }

    init?(_ t: [String: Any]) {
        guard let slug = t["slug"] as? String else { return nil }
        self.slug = slug
        name = t["name"] as? String ?? slug
        enabled = t["enabled"] as? Bool ?? false
        interface = t["interface"] as? String
        handshakeAge = t["handshakeAge"] as? Int
        allowedIPs = t["allowedIPs"] as? [String] ?? []
        endpoints = t["endpoints"] as? [String] ?? []
        domains = t["domains"] as? [String] ?? []
        routes = t["routes"] as? [String] ?? []
        error = t["error"] as? String
    }
}

@MainActor
@Observable
final class WireGuardStore {
    private(set) var tunnels: [WGTunnel] = []
    private(set) var toolsReady = true
    private(set) var loaded = false
    var problem: String?
    var notice: String?
    /// 按了開關、還沒確認的隧道 → 想要的狀態。只鎖那一條,其他條照樣能按。
    private(set) var pending: [String: Bool] = [:]
    private(set) var importing = false

    @ObservationIgnored private var polling = false
    @ObservationIgnored private var epoch = 0

    func isOn(_ t: WGTunnel) -> Bool { pending[t.slug] ?? t.enabled }

    func reload() {
        guard !polling else { return }
        polling = true
        let sent = epoch
        Task {
            let answer = await Helper.request("wg-list", timeout: Helper.queryTimeout)
            polling = false
            // 輪詢失敗不蓋掉清單 —— 助手暫時沒回應時,畫面維持上一次的狀態比整個清空好認得多。
            if case .success(let r) = answer, sent == epoch { apply(r.json) }
        }
    }

    func set(_ slug: String, on: Bool) {
        pending[slug] = on
        act(on ? "wg-up \(slug)" : "wg-down \(slug)") { self.pending[slug] = nil }
    }
    func delete(_ slug: String) {
        pending[slug] = false
        act("wg-delete \(slug)") { self.pending[slug] = nil }
    }

    private func act(_ command: String, done: @escaping () -> Void) {
        epoch += 1
        problem = nil
        notice = nil
        Task {
            let answer = await Helper.request(command)
            epoch += 1
            if case .success(let r) = answer { apply(r.json) }
            done()
            if case .failure(let e) = answer { problem = e.localizedDescription; reload() }
        }
    }

    /// 接受從 WireGuard App 匯出的 `.conf`,或它「Export Tunnels to Zip」的 zip。
    func importFiles(_ urls: [URL]) {
        guard !importing, !urls.isEmpty else { return }
        importing = true
        problem = nil
        notice = nil
        Task {
            // 解壓縮與讀檔都離開主執行緒 —— zip 放在 iCloud 上還沒下載時會卡很久。
            let found = await Task.detached { urls.map { ($0.lastPathComponent, Self.configs(in: $0)) } }.value
            var failures = found.filter { $0.1.isEmpty }.map { "\($0.0):裡面沒有 WireGuard 設定" }
            var imported = 0
            for (name, text) in found.flatMap(\.1) {
                guard let json = try? JSONSerialization.data(withJSONObject: ["name": name, "conf": text])
                else { continue }
                switch await Helper.request("wg-import \(json.base64EncodedString())") {
                case .success(let r): imported += 1; epoch += 1; apply(r.json)
                case .failure(let e): failures.append("\(name):\(e.localizedDescription)")
                }
            }
            importing = false
            if !failures.isEmpty { problem = failures.joined(separator: "\n") }
            if imported > 0 { notice = "已匯入 \(imported) 條隧道,打開開關就會連線" }
        }
    }

    /// 檔名(去掉副檔名)當成預設的隧道名稱 —— WireGuard App 匯出時就是用隧道名稱命名檔案的。
    nonisolated private static func configs(in url: URL) -> [(String, String)] {
        func read(_ f: URL) -> (String, String)? {
            (try? String(contentsOf: f, encoding: .utf8)).map { (f.deletingPathExtension().lastPathComponent, $0) }
        }
        guard url.pathExtension.lowercased() == "zip" else { return read(url).map { [$0] } ?? [] }

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("wg-import-\(UUID().uuidString)")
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
            .compactMap(read)
    }

    private func apply(_ json: [String: Any]) {
        toolsReady = json["toolsReady"] as? Bool ?? true
        guard let items = json["tunnels"] as? [[String: Any]] else { return }
        loaded = true
        tunnels = items.compactMap(WGTunnel.init)
    }
}

/// 面板裡的開關列。詳細資訊與匯入/刪除在 WireGuard 視窗。
struct WireGuardRows: View {
    @Bindable var store: WireGuardStore

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            SectionTitle(title: "WireGuard", symbol: "lock.shield")
            ForEach(store.tunnels) { t in
                Toggle(isOn: Binding(get: { store.isOn(t) }, set: { store.set(t.slug, on: $0) })) {
                    HStack(spacing: 6) {
                        Image(systemName: t.symbol).foregroundStyle(t.tint).frame(width: 18)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 0) {
                            Text(t.name).font(.callout).lineLimit(1)
                            Text(t.statusText).font(.small).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle)
                        }
                        Spacer(minLength: 0)
                        if store.pending[t.slug] != nil { ProgressView().controlSize(.mini) }
                    }
                }
                .toggleStyle(.switch)
                .controlSize(.mini)
                .disabled(store.pending[t.slug] != nil || t.error != nil)
            }
            if let problem = store.problem { Banner(text: problem) { store.problem = nil } }
        }
    }
}

struct WireGuardManagerView: View {
    @Bindable var store: WireGuardStore
    @State private var pendingDelete: WGTunnel?
    @State private var dropping = false
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Label("WireGuard 隧道", systemImage: "lock.shield").font(.headline)
                Spacer()
                if store.importing { ProgressView().controlSize(.small) }
                // 在面板上隱藏之後,從這裡還找得回來。
                Button { openWindow(id: "campus-vpn") } label: { Label("北科 VPN…", systemImage: "graduationcap") }
                Button(action: pickFiles) { Label("匯入設定檔…", systemImage: "square.and.arrow.down") }
                    .disabled(store.importing)
            }
            Text("可以同時開好幾條,不影響全機的 DNS。要解析內部名稱,在設定檔加一行 `# Domains = corp.example`。"
                 + "同一條不要同時在官方 WireGuard App 裡連。")
                .font(.small).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if !store.toolsReady {
                Banner(text: "缺少 WireGuard 工具。在終端機執行 brew install wireguard-tools wireguard-go,再重跑一次安裝程式",
                       kind: .warning)
            }
            if let problem = store.problem { Banner(text: problem) { store.problem = nil } }
            if let notice = store.notice { Banner(text: notice, kind: .info) { store.notice = nil } }

            if store.tunnels.isEmpty {
                ContentUnavailableView {
                    Label(store.loaded ? "還沒有隧道" : "讀取中", systemImage: "lock.shield")
                } description: {
                    Text("把 .conf 或 WireGuard App 匯出的 zip 拖進來,或按「匯入設定檔」。")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(store.tunnels) { row($0) }
                    .listStyle(.inset)
                    .clipShape(RoundedRectangle(cornerRadius: 7))
            }
        }
        .padding(18)
        .frame(minWidth: 520, idealWidth: 560, minHeight: 420, idealHeight: 540)
        .overlay {
            if dropping {
                RoundedRectangle(cornerRadius: 10).strokeBorder(Color.accentColor, lineWidth: 3).padding(6)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            store.importFiles(urls)
            return true
        } isTargeted: { dropping = $0 }
        .whileVisible(every: 3) { store.reload() }
        .confirmationDialog("刪除「\(pendingDelete?.name ?? "")」?",
                            isPresented: Binding(get: { pendingDelete != nil },
                                                 set: { if !$0 { pendingDelete = nil } }),
                            presenting: pendingDelete) { t in
            Button("刪除", role: .destructive) { store.delete(t.slug) }
        } message: { _ in
            Text("會先斷線,再刪掉這裡保存的設定檔(含私鑰)。官方 App 裡的那份不受影響。")
        }
    }

    private func row(_ t: WGTunnel) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 7) {
                Image(systemName: t.symbol).foregroundStyle(t.tint).frame(width: 20).accessibilityHidden(true)
                Text(t.name).font(.body.weight(.medium))
                Text(t.statusText).font(.small).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                if store.pending[t.slug] != nil { ProgressView().controlSize(.mini) }
                Toggle("連線 \(t.name)", isOn: Binding(get: { store.isOn(t) }, set: { store.set(t.slug, on: $0) }))
                    .toggleStyle(.switch).controlSize(.small).labelsHidden()
                    .disabled(store.pending[t.slug] != nil || t.error != nil)
                Button(role: .destructive) { pendingDelete = t } label: { Image(systemName: "trash") }
                    .buttonStyle(.borderless)
                    .disabled(store.pending[t.slug] != nil)
                    .help("刪除")
                    .accessibilityLabel("刪除 \(t.name)")
            }
            detail("伺服器", "server.rack", t.endpoints)
            detail("可連到", "network", t.allowedIPs)
            if !t.domains.isEmpty { detail("內部網域", "globe", t.domains) }
            if !t.routes.isEmpty { detail("生效路由", "arrow.triangle.branch", t.routes) }
        }
        .padding(.vertical, 4)
    }

    private func detail(_ title: String, _ symbol: String, _ values: [String]) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Label(title, systemImage: symbol)
                .font(.small).foregroundStyle(.secondary).frame(width: 84, alignment: .leading)
            Text(values.isEmpty ? "—" : values.joined(separator: "  "))
                .font(.small.monospaced())
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.leading, 27)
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
