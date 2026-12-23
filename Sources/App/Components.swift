// 各視窗共用的小元件。

import SwiftUI

/// 面板與視窗的小字。**不要用 `.caption` / `.caption2`,也不要用 `minimumScaleFactor`。**
///
/// macOS 的 caption 是 10pt。Retina 上沒事,但在 1x 的外接螢幕上,一個中文字只剩 10×10 個
/// 像素,筆畫多的字(牆、鑿、灣)畫不下,看起來就是一團鋸齒;再被自動縮到 80% 就只剩 8 個像素。
/// 放不下的時候寧可截斷或換行。
extension Font {
    static let small = Font.system(size: 12)
}

/// 一個可選的項目:DNS 模式或跳板設定。
struct Choice: Identifiable, Hashable {
    let id: String
    let label: String
    let symbol: String
    let detail: String
    /// 有的話取代 symbol。跳板的三級用跟選單列一樣的路牌,才對得起來。
    var icon: RouteIcon?

    @MainActor var image: Image { icon.map { Image(nsImage: $0.image(16)) } ?? Image(systemName: symbol) }
}

let dnsChoices: [Choice] = [
    Choice(id: "outside", label: "牆外的世界", symbol: "globe.asia.australia.fill", detail: "加密查詢,網路看不到你查了什麼"),
    Choice(id: "default", label: "原始狀態", symbol: "arrow.uturn.backward.circle", detail: "用這個網路自己給的 DNS"),
]

/// 跳板要怎麼決定。auto 交給 helper 判斷,其餘是手動釘死。
let relayChoices: [Choice] = [
    Choice(id: "auto", label: "自動", symbol: "wand.and.stars", detail: "偵測這個網路擋了什麼,需要時才開"),
    Choice(id: "off", label: "關閉", symbol: "shield.slash", detail: "全部直連", icon: .off),
    Choice(id: "smart", label: "智慧", symbol: "shield.lefthalf.filled", detail: "只有 Tailscale 與你指定的目的地走跳板", icon: .smart),
    Choice(id: "all", label: "全部", symbol: "shield.fill", detail: "所有 TCP 連線都走跳板", icon: .all),
]

/// 圖示加文字的單選列。
///
/// 不用分段的 `Picker`:它只放得下文字,而且綁的是「目前狀態」—— 按下去之後選取會先彈回
/// 原位,等助手做完(十幾秒)才跳過去,看起來像沒按到。這裡按下去立刻移過去,
/// 還沒確認的期間用轉圈表示。
struct ChoiceBar: View {
    let title: String
    let choices: [Choice]
    let selected: String
    let pending: String?
    let disabled: Bool
    let pick: (Choice) -> Void

    var body: some View {
        HStack(spacing: 4) {
            ForEach(choices) { c in
                let on = (pending ?? selected) == c.id
                Button { if !on { pick(c) } } label: {
                    VStack(spacing: 3) {
                        ZStack {
                            c.image.opacity(pending == c.id ? 0 : 1)
                            if pending == c.id { ProgressView().controlSize(.mini) }
                        }
                        .font(.body)
                        .frame(height: 17)
                        Text(c.label).font(.system(size: 13)).lineLimit(1)
                            // 選取用底色與圖示表示就好:藍字疊在藍底上對比太低。
                            // 要寫 Color.primary;`.primary` 是「外層顏色的第一級」,還是藍的。
                            .foregroundStyle(Color.primary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                    .foregroundStyle(on ? Color.accentColor : .primary)
                    .background(on ? Color.accentColor.opacity(0.16) : .clear,
                                in: RoundedRectangle(cornerRadius: 6))
                    // 沒有底色的地方也要按得到。
                    .contentShape(RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .help(c.detail)
                .accessibilityLabel("\(title):\(c.label)")
                .accessibilityHint(c.detail)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(3)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 9))
        .disabled(disabled)
        .animation(.easeOut(duration: 0.12), value: pending ?? selected)
    }
}

/// 區塊標題:圖示、名稱、右側一句說明。
struct SectionTitle: View {
    let title: String
    let symbol: String
    var note = ""

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: symbol).foregroundStyle(.secondary).accessibilityHidden(true)
            Text(title).fontWeight(.medium)
            Spacer(minLength: 6)
            Text(note).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
        }
        .font(.small)
    }
}

/// 訊息列。錯誤留到使用者關掉為止 —— 原本下一次輪詢就把它清掉,十秒內沒看完就不見了。
struct Banner: View {
    enum Kind { case error, warning, info }
    let text: String
    var kind = Kind.error
    var dismiss: (() -> Void)?

    private var symbol: String {
        switch kind {
        case .error: "xmark.octagon.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .info: "checkmark.circle.fill"
        }
    }
    private var tint: Color {
        switch kind {
        case .error: .red
        case .warning: .orange
        case .info: .green
        }
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Image(systemName: symbol).foregroundStyle(tint).accessibilityHidden(true)
            Text(text)
                .font(.small)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let dismiss {
                Button(action: dismiss) { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .font(.small)
                    .help("關閉")
                    .accessibilityLabel("關閉訊息")
            }
        }
        .padding(8)
        .background(tint.opacity(0.1), in: RoundedRectangle(cornerRadius: 7))
    }
}

/// 圖示加文字的小標籤。
struct Tag: View {
    let text: String
    let symbol: String
    let tint: Color

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: symbol).accessibilityHidden(true)
            Text(text)
        }
        .font(.small)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(tint.opacity(0.14), in: Capsule())
        .foregroundStyle(tint)
        .fixedSize()
    }
}

extension View {
    /// 視窗開著的時候定期做某件事,關掉就停。
    func whileVisible(every seconds: Double, _ work: @escaping @MainActor () -> Void) -> some View {
        task {
            while !Task.isCancelled {
                work()
                try? await Task.sleep(for: .seconds(seconds))
            }
        }
    }
}
