// 「路由與網域」視窗:走跳板的路由、監看目標。

import SwiftUI

/// 一筆路由或監看目標。`kind` 決定刪不刪得掉。
struct RelayEntry: Identifiable, Hashable {
    let value: String
    let kind: String        // seed / derp / custom / auto
    /// 監看目標目前的決定:direct / warp / relay / unknown。路由沒有這一欄。
    var route: String?
    var id: String { value }

    var badge: Tag {
        switch kind {
        case "seed": Tag(text: "內建", symbol: "lock.fill", tint: .secondary)
        case "derp": Tag(text: "DERP", symbol: "point.3.filled.connected.trianglepath.dotted", tint: .blue)
        case "auto": Tag(text: "自動", symbol: "wand.and.stars", tint: .orange)
        default: Tag(text: "自訂", symbol: "person.fill", tint: .green)
        }
    }

    var routeBadge: Tag? {
        switch route {
        case nil: nil
        case "direct": Tag(text: "直連", symbol: "arrow.right", tint: .green)
        case "relay": Tag(text: "走跳板", symbol: "arrow.triangle.branch", tint: .accentColor)
        case "warp": Tag(text: "走 WARP", symbol: "cloud.fill", tint: .orange)
        default: Tag(text: "還沒量到", symbol: "questionmark", tint: .secondary)
        }
    }

    /// 只有內建種子刪不掉 —— 它一定會被加回來。讓人按一個註定失效的刪除鈕比不給按更糟。
    /// DERP 刪得掉:判定被擋時才會重新補,換到不擋的網路之後就該清得乾淨。
    /// 「自動」刪得掉:helper 會記住,這個網路 24 小時內不再自動加回來。
    var removable: Bool { kind != "seed" }

    /// 使用者自己的東西排前面。原本照字母排,一百多條 DERP 把自己加的那兩條埋在中間。
    var order: Int { ["custom": 0, "auto": 1, "seed": 2, "derp": 3][kind] ?? 4 }
}

@MainActor
@Observable
final class RelayLists {
    private(set) var routes: [RelayEntry] = []
    private(set) var watch: [RelayEntry] = []
    private(set) var loaded = false
    var problem: String?
    var notice: String?
    /// 正在做的事,空字串 = 閒著。
    private(set) var doing = ""
    var busy: Bool { !doing.isEmpty }

    @ObservationIgnored private var polling = false

    func reload() {
        guard !polling, !busy else { return }
        polling = true
        Task {
            let answer = await Helper.request("relay-list", timeout: Helper.queryTimeout)
            polling = false
            guard !busy else { return }
            switch answer {
            case .success(let r): apply(r.json)
            case .failure(let e): if !loaded { problem = e.localizedDescription }
            }
        }
    }

    func addRoute(_ cidr: String, ok: @escaping () -> Void) {
        run("route-add \(cidr)", "正在套用 \(cidr)") { _ in ok() }
    }
    func removeRoute(_ cidr: String) { run("route-del \(cidr)", "正在移除 \(cidr)") }
    func removeWatch(_ host: String) { run("watch-del \(host)", "正在移除 \(host)") }
    func clearLearned() {
        run("bypass-clear", "正在清除") { _ in self.notice = "已清除自動學到的路由" }
    }

    /// 加入時會當場量一次直連與跳板,所以要等好幾秒 —— 量完一定要講結果,
    /// 不然使用者只看到轉圈結束,不知道到底有沒有被擋。
    func addWatch(_ host: String, ok: @escaping () -> Void) {
        run("relay-add \(host)", "正在測試 \(host)") { json in
            switch json["route"] as? String {
            case "direct": self.notice = "\(host) 直連就通,不需要繞路;之後會持續幫你盯著"
            case "relay": self.notice = "\(host) 直連不通,已改走跳板"
            case "warp": self.notice = "\(host) 經由 WARP 連得到"
            default: self.notice = "\(host) 每條路都不通,先加進監看,之後會再試"
            }
            ok()
        }
    }

    private func run(_ command: String, _ label: String, then: (([String: Any]) -> Void)? = nil) {
        guard !busy else { return }
        doing = label
        problem = nil
        notice = nil
        Task {
            let answer = await Helper.request(command)
            doing = ""
            switch answer {
            case .success(let r):
                apply(r.json)
                then?(r.json)
            case .failure(let e):
                problem = e.localizedDescription
            }
        }
    }

    private func apply(_ json: [String: Any]) {
        loaded = true
        func entries(_ key: String, _ name: String) -> [RelayEntry] {
            (json[key] as? [[String: String]] ?? []).compactMap {
                guard let v = $0[name] else { return nil }
                return RelayEntry(value: v, kind: $0["kind"] ?? "custom", route: $0["route"])
            }.sorted { ($0.order, $0.value) < ($1.order, $1.value) }
        }
        routes = entries("routeItems", "cidr")
        watch = entries("watchItems", "host")
    }

    /// 直接貼網址也要能用:去掉 scheme、路徑與帳號部分,只留主機(與埠)。
    static func host(from raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let r = s.range(of: "://") { s = String(s[r.upperBound...]) }
        s = String(s.prefix { $0 != "/" && $0 != "?" && $0 != "#" })
        if let at = s.lastIndex(of: "@") { s = String(s[s.index(after: at)...]) }
        return s
    }
}

private struct EntryRow: View {
    let entry: RelayEntry
    let symbol: String
    let disabled: Bool
    let remove: (String) -> Void

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 18).accessibilityHidden(true)
            Text(entry.value)
                .font(.system(.callout, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
            Spacer(minLength: 8)
            if let route = entry.routeBadge { route }
            entry.badge
            Button(role: .destructive) { remove(entry.value) } label: { Image(systemName: "minus.circle") }
                .buttonStyle(.borderless)
                .disabled(disabled)
                .help("移除")
                .accessibilityLabel("移除 \(entry.value)")
                // 佔位但看不見,讓有沒有刪除鈕的列對齊 —— 不然清單右緣會參差不齊。
                .opacity(entry.removable ? 1 : 0)
                .allowsHitTesting(entry.removable)
                .accessibilityHidden(!entry.removable)
        }
        .padding(.vertical, 1)
    }
}

struct RelayManagerView: View {
    @State private var lists = RelayLists()
    @State private var newRoute = ""
    @State private var newHost = ""
    @State private var filter = ""
    @State private var showDERP = false
    @State private var confirmClear = false

    private func matching(_ entries: [RelayEntry]) -> [RelayEntry] {
        filter.isEmpty ? entries : entries.filter { $0.value.localizedCaseInsensitiveContains(filter) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let problem = lists.problem { Banner(text: problem) { lists.problem = nil } }
            if let notice = lists.notice { Banner(text: notice, kind: .info) { lists.notice = nil } }

            title("監看目標", "eye", lists.watch.count,
                  "常連不上的網站放這裡。會分別測直連、WARP、跳板,自動走通的那條;換網路會重新判斷。")
            list(empty: "沒有監看目標", symbol: "eye.slash") {
                ForEach(matching(lists.watch)) {
                    EntryRow(entry: $0, symbol: "globe", disabled: lists.busy, remove: lists.removeWatch)
                }
            }
            .frame(minHeight: 130)
            entry($newHost, "example.com、example.com:8443,或直接貼網址", "測試並加入", "plus.magnifyingglass") {
                let host = RelayLists.host(from: newHost)
                lists.addWatch(host) { newHost = "" }
            }

            Divider().padding(.vertical, 2)

            HStack(alignment: .firstTextBaseline) {
                title("路由", "arrow.triangle.branch", lists.routes.count,
                      "這些目的地走跳板,其餘直連。「自動」是偵測到被擋才加的,一天後會重新判斷。")
                if lists.routes.contains(where: { $0.kind == "auto" }) {
                    Button { confirmClear = true } label: { Label("清除自動學到的", systemImage: "eraser") }
                        .disabled(lists.busy)
                        .controlSize(.small)
                }
            }
            list(empty: "路由表是空的", symbol: "tray") {
                let shown = matching(lists.routes)
                ForEach(shown.filter { $0.kind != "derp" }) {
                    EntryRow(entry: $0, symbol: "arrow.turn.up.right", disabled: lists.busy, remove: lists.removeRoute)
                }
                let derp = shown.filter { $0.kind == "derp" }
                if !derp.isEmpty {
                    // 一百多條機器維護的節點,平常沒有人要逐條看。
                    DisclosureGroup(isExpanded: filter.isEmpty ? $showDERP : .constant(true)) {
                        ForEach(derp) {
                            EntryRow(entry: $0, symbol: "server.rack", disabled: lists.busy, remove: lists.removeRoute)
                        }
                    } label: {
                        Label("Tailscale 中繼節點(\(derp.count) 個,自動維護)",
                              systemImage: "point.3.filled.connected.trianglepath.dotted")
                    }
                }
            }
            .frame(minHeight: 170)
            entry($newRoute, "1.2.3.4 或 203.0.113.0/24", "加入", "plus") {
                lists.addRoute(newRoute.trimmingCharacters(in: .whitespaces)) { newRoute = "" }
            }
        }
        .padding(18)
        .frame(minWidth: 540, idealWidth: 580, minHeight: 620, idealHeight: 700)
        .searchable(text: $filter, prompt: "篩選")
        .whileVisible(every: 5) { lists.reload() }
        .confirmationDialog("清除所有自動學到的路由?", isPresented: $confirmClear) {
            Button("清除", role: .destructive) { lists.clearLearned() }
        } message: {
            Text("真的被擋的目的地之後會再自動學到。監看目標與你手動加的路由不受影響。")
        }
    }

    private func title(_ text: String, _ symbol: String, _ count: Int, _ note: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 7) {
                Label(text, systemImage: symbol).font(.headline)
                Text("\(count)")
                    .font(.small).foregroundStyle(.secondary)
                    .padding(.horizontal, 6).padding(.vertical, 1)
                    .background(.quaternary.opacity(0.6), in: Capsule())
            }
            Text(note).font(.small).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func list(empty: String, symbol: String, @ViewBuilder _ rows: () -> some View) -> some View {
        let isEmpty = symbol == "tray" ? matching(lists.routes).isEmpty : matching(lists.watch).isEmpty
        return List { rows() }
            .listStyle(.inset)
            .clipShape(RoundedRectangle(cornerRadius: 7))
            .overlay {
                if !lists.loaded, lists.problem == nil {
                    ProgressView()
                } else if isEmpty {
                    Label(filter.isEmpty ? empty : "沒有符合「\(filter)」的項目",
                          systemImage: filter.isEmpty ? symbol : "magnifyingglass")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
    }

    private func entry(_ text: Binding<String>, _ prompt: String, _ action: String, _ symbol: String,
                       submit: @escaping () -> Void) -> some View {
        // 按 Enter 跟按按鈕要受同樣的限制,不然空白或忙碌時 Enter 照樣送出去。
        // 欄位只在成功之後才清空 —— 打錯一個字就要整串重打很煩。
        let blocked = lists.busy || text.wrappedValue.trimmingCharacters(in: .whitespaces).isEmpty
        return HStack(spacing: 8) {
            TextField(prompt, text: text)
                .textFieldStyle(.roundedBorder)
                .onSubmit { if !blocked { submit() } }
                .accessibilityLabel(prompt)
            if lists.busy {
                ProgressView().controlSize(.small)
                Text(lists.doing).font(.small).foregroundStyle(.secondary).lineLimit(1)
            }
            Button { submit() } label: { Label(action, systemImage: symbol) }.disabled(blocked)
        }
    }
}
