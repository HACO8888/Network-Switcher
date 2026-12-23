// 選單列與面板的路牌圖示,跟 App 圖示(Sources/IconGen)同一個造型。
//
// 三種狀態都是**實心**的牌子,只換上面的箭頭:直行 = 直連、岔路 = 一部分繞道、轉彎 = 全部繞道。
// 前兩版(空心盾牌、空的隧道)的問題一樣:沒開跳板是最常見的狀態,而那個狀態偏偏只剩一個空框 ——
// 在 1x 螢幕上又細又空,夾在一排實心的系統圖示裡,看不出是什麼。

import AppKit
import SwiftUI

enum RouteIcon: String, CaseIterable {
    /// 直行:全部直連。
    case off
    /// 岔路:被擋的走跳板,其餘直連。
    case smart
    /// 轉彎:全部走跳板。
    case all
    /// 有東西壞了。
    case alert
    /// 沒有網路。
    case offline

    /// 設計用的格子邊長。18pt 在 1x 螢幕就是 18 個像素,所以箭桿都是 2 格寬、落在整數點上。
    private static let grid: CGFloat = 18

    private func draw(in c: CGContext) {
        c.setFillColor(.black)
        c.saveGState()
        c.translateBy(x: 9, y: 9)
        c.rotate(by: .pi / 4)
        let a: CGFloat = 12.6
        c.addPath(CGPath(roundedRect: CGRect(x: -a / 2, y: -a / 2, width: a, height: a),
                         cornerWidth: 2.6, cornerHeight: 2.6, transform: nil))
        c.fillPath()
        c.restoreGState()

        // 箭頭是挖空的,底下的選單列直接透出來,深淺色都對得上。
        c.setBlendMode(.clear)
        func shape(_ points: [(CGFloat, CGFloat)]) {
            c.addLines(between: points.map { CGPoint(x: $0.0, y: $0.1) })
            c.closePath()
            c.fillPath()
        }
        switch self {
        case .off:
            c.fill(CGRect(x: 8, y: 4, width: 2, height: 6))
            shape([(5.5, 9.5), (12.5, 9.5), (9, 13.5)])
        case .smart:
            // Y 字。原本兩端也有箭頭,但會切穿牌子的邊;這個大小岔開就看得懂了。
            c.setLineWidth(2)
            c.setLineCap(.butt)
            c.setLineJoin(.miter)
            c.move(to: CGPoint(x: 9, y: 3.5))
            c.addLine(to: CGPoint(x: 9, y: 8))
            c.move(to: CGPoint(x: 5.2, y: 12))
            c.addLine(to: CGPoint(x: 9, y: 7.6))
            c.addLine(to: CGPoint(x: 12.8, y: 12))
            c.strokePath()
        case .all:
            c.fill(CGRect(x: 5, y: 5, width: 2, height: 6))
            c.fill(CGRect(x: 5, y: 9, width: 5, height: 2))
            shape([(9.5, 6.5), (9.5, 13.5), (13.5, 10)])
        case .alert:
            c.fill(CGRect(x: 8, y: 8, width: 2, height: 5.5))
            c.fill(CGRect(x: 8, y: 4.5, width: 2, height: 2))
        case .offline:
            break   // 用系統的 Wi-Fi 斜線,見 image()
        }
    }

    /// template image:顏色由系統(選單列明暗)或 foregroundStyle 決定。
    ///
    /// 畫過就留著。面板每次更新都會要好幾個,每次重畫沒有意義。
    @MainActor func image(_ size: CGFloat = grid) -> NSImage {
        let key = "\(rawValue)@\(size)"
        if let hit = Self.cache[key] { return hit }
        let fresh = make(size)
        Self.cache[key] = fresh
        return fresh
    }
    @MainActor private static var cache: [String: NSImage] = [:]

    private func make(_ size: CGFloat) -> NSImage {
        // 「沒有網路」全系統都用同一個符號,自己畫一個只會更難認。
        if self == .offline, let symbol = NSImage(systemSymbolName: "wifi.slash", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: size * 0.8, weight: .semibold)) {
            symbol.isTemplate = true
            return symbol
        }
        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { _ in
            guard let c = NSGraphicsContext.current?.cgContext else { return false }
            c.scaleBy(x: size / Self.grid, y: size / Self.grid)
            // 挖空只能挖自己畫的,不能連底下的背景一起挖掉。
            c.beginTransparencyLayer(auxiliaryInfo: nil)
            draw(in: c)
            c.endTransparencyLayer()
            return true
        }
        image.isTemplate = true
        return image
    }
}
