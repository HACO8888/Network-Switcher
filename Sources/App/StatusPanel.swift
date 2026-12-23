// 選單列面板。
//
// 面板要回答「為什麼」,不只是「是什麼」。只顯示「跳板:智慧」的話,
// 使用者看不出那是自己選的還是自動判斷的,更看不出判斷依據。

import SwiftUI

/// 並排的狀態格。標籤小、值大 —— 掃視時眼睛先落在值上面。
private struct StatTile: View {
    let title: String
    let value: String
    let symbol: String
    var tint: Color = .secondary

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Image(systemName: symbol).foregroundStyle(tint).accessibilityHidden(true)
                Text(title).foregroundStyle(.secondary)
            }
            .font(.small)
            Text(value).font(.callout.weight(.medium)).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 7)
        .padding(.horizontal, 9)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 7))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title):\(value)")
    }
}

struct StatusPanel: View {
    @Bindable var switcher: Switcher
    @Environment(\.openWindow) private var openWindow

    private var s: HelperState { switcher.state }
    private var down: Bool { switcher.connectionProblem != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            header
            if let problem = switcher.actionProblem {
                Banner(text: problem) { switcher.actionProblem = nil }
            }
            // 助手連不上時底下全是舊資料,收起來 —— 留著會讓人以為還按得動。
            if !down {
                tiles
                Divider()
                controls
                if !switcher.campus.hidden {
                    Divider()
                    CampusVPNRow(store: switcher.campus) { open("campus-vpn") }
                }
                if !switcher.wireguard.tunnels.isEmpty {
                    Divider()
                    WireGuardRows(store: switcher.wireguard)
                }
            }
            Divider()
            footer
        }
        .padding(14)
        .frame(width: 360)
        // 面板預設是半透明的,後面視窗的顏色會透上來(終端機的紅綠底色尤其明顯),
        // 灰色小字就跟背景混在一起。墊一層幾乎不透明的底。
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.94).ignoresSafeArea())
    }

    // MARK: 標頭

    private var header: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(nsImage: switcher.icon.image(24))
                .foregroundStyle(switcher.iconTint)
                .frame(width: 26)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(switcher.headline).font(.headline)
                Text(switcher.reason)
                    .font(.small)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if !down { network }
            }
            Spacer(minLength: 0)
            if switcher.busy || !s.activity.isEmpty {
                ProgressView().controlSize(.small)
            } else if !down {
                Button { switcher.redetect() } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless)
                    .help("重新偵測這個網路擋了什麼")
                    .accessibilityLabel("重新偵測")
            }
        }
    }

    @ViewBuilder private var network: some View {
        let parts = [s.service, s.relayNetwork].filter { !$0.isEmpty }
        if !parts.isEmpty {
            HStack(spacing: 4) {
                Image(systemName: networkSymbol).accessibilityHidden(true)
                Text(parts.joined(separator: " · ")).lineLimit(1).truncationMode(.middle)
            }
            .font(.small)
            .foregroundStyle(.secondary)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("目前網路:\(parts.joined(separator: ","))")
        }
    }

    private var networkSymbol: String {
        if s.service.localizedCaseInsensitiveContains("wi-fi") { return "wifi" }
        if s.service.localizedCaseInsensitiveContains("iphone") { return "personalhotspot" }
        return "cable.connector"
    }

    // MARK: 狀態格

    private var tiles: some View {
        HStack(spacing: 7) {
            StatTile(title: "DNS",
                     value: dnsChoices.first { $0.id == s.mode }?.label ?? (s.online ? "自訂" : "—"),
                     symbol: s.dnsHealthy ? "network" : "exclamationmark.triangle.fill",
                     tint: s.dnsHealthy ? .secondary : .orange)
            StatTile(title: "跳板",
                     value: s.relayRunning ? (s.relayMode == "all" ? "全部" : "\(s.relayRoutes) 條路由") : "未啟用",
                     symbol: "arrow.triangle.branch",
                     tint: s.relayRunning ? .accentColor : .secondary)
            if s.tailscaleInstalled {
                StatTile(title: "Tailscale", value: s.tailscaleLabel,
                         symbol: s.tailscaleHealthy ? "checkmark.circle.fill"
                             : (s.tailscale == "Stopped" ? "pause.circle.fill" : "exclamationmark.circle.fill"),
                         tint: s.tailscaleHealthy ? .green : (s.tailscale == "Stopped" ? .secondary : .orange))
            }
        }
    }

    // MARK: 控制

    private func detail(_ choices: [Choice], _ id: String) -> String {
        choices.first { $0.id == id }?.detail ?? "你在系統設定裡填的 DNS"
    }

    /// **不要用 `LabeledContent`。** 在 `MenuBarExtra` 的 `.window` 面板裡用它包控制項,
    /// 曾經讓整個選單列項目不被建立:沒有圖示、沒有 crash log、行程活得好好的。
    /// 後來的結論是「可能是環境問題」,沒有確定,所以能避就避。
    private var controls: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionTitle(title: "DNS", symbol: "network",
                         note: s.online ? detail(dnsChoices, switcher.pendingDNS ?? s.mode) : "")
            ChoiceBar(title: "DNS", choices: dnsChoices, selected: s.mode, pending: switcher.pendingDNS,
                      disabled: switcher.busy || !s.online, pick: switcher.selectDNS)

            SectionTitle(title: "跳板", symbol: "arrow.triangle.branch",
                         note: detail(relayChoices, switcher.pendingRelay ?? s.relayPolicy))
                .padding(.top, 5)
            ChoiceBar(title: "跳板", choices: relayChoices, selected: s.relayPolicy, pending: switcher.pendingRelay,
                      disabled: switcher.busy, pick: switcher.selectRelay)

            if s.warpInstalled { warp.padding(.top, 5) }
        }
    }

    private var warp: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle(isOn: Binding(get: { switcher.warpOn }, set: { switcher.setWARP($0) })) {
                HStack(spacing: 6) {
                    Image(systemName: switcher.warpOn ? "cloud.fill" : "cloud")
                        .foregroundStyle(switcher.warpOn ? Color.orange : .secondary)
                        .frame(width: 18)
                        .accessibilityHidden(true)
                    Text("Cloudflare WARP").font(.callout)
                    Spacer(minLength: 0)
                    if switcher.pendingWARP != nil { ProgressView().controlSize(.mini) }
                }
            }
            .toggleStyle(.switch)
            .controlSize(.mini)
            .disabled(switcher.busy || !s.online)
            // WARP 連著時 sshuttle 的重導完全失效(2026-12-15 實測)。不講的話,
            // 使用者看到「跳板已啟用」卻一點用都沒有,會往完全錯的方向查。
            if switcher.warpOn, s.relayRunning {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Image(systemName: "info.circle").accessibilityHidden(true)
                    Text("WARP 開著時流量走 WARP,跳板不會作用")
                }
                .font(.small)
                .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: 底部

    private func open(_ id: String) {
        openWindow(id: id)
        // LSUIElement 的 App 要主動搶到前景,否則視窗開在別人後面,看起來像沒反應。
        NSApp.activate(ignoringOtherApps: true)
    }

    private var footer: some View {
        HStack(spacing: 12) {
            Button { open("relay-manager") } label: { Label("路由", systemImage: "list.bullet.rectangle") }
                .help("管理走跳板的路由與監看目標")
            Button { open("wg-manager") } label: { Label("WireGuard", systemImage: "lock.shield") }
                .help("匯入與管理 WireGuard 隧道")
            Button { open("log") } label: { Label("紀錄", systemImage: "clock.arrow.circlepath") }
                .help("最近發生了什麼,以及複製診斷資訊")
            Spacer(minLength: 0)
            Button { NSApplication.shared.terminate(nil) } label: { Label("結束", systemImage: "power") }
                .keyboardShortcut("q")
                .help("結束選單列 App(背景的助手會繼續維持設定)")
        }
        .buttonStyle(.borderless)
        .labelStyle(.titleAndIcon)
        .font(.small)
    }
}
