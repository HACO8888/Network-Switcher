// 選單列與面板的隧道圖示,跟 App 圖示(Sources/IconGen)同一個造型。
//
// 自己畫而不用 SF Symbol:原本的空心盾牌在 1x 螢幕上只有一條細線,擠在一排圖示裡幾乎看不見,
// 而且跟 App 圖示是兩個不相干的東西。這裡的座標全部落在整數點上 —— 18pt 的格子在 1x 螢幕
// 就是 18 個像素,線條落在半個像素上會糊成兩條灰的。

import AppKit
import SwiftUI

enum TunnelIcon: String, CaseIterable {
    /// 空的隧道:全部直連。
    case off
    /// 隧道裡亮著:一部分走跳板。
    case smart
    /// 整個填滿、中間一條路:全部走跳板。
    case all
    /// 有東西壞了。
    case alert
    /// 沒有網路。
    case offline

    /// 設計用的格子邊長。其他尺寸等比例放大。
    private static let grid: CGFloat = 18

    /// 拱形:兩側直牆、半圓頂。
    private static func arch(_ r: CGRect) -> CGPath {
        let p = CGMutablePath(), radius = r.width / 2
        p.move(to: CGPoint(x: r.minX, y: r.minY))
        p.addLine(to: CGPoint(x: r.minX, y: r.maxY - radius))
        p.addArc(center: CGPoint(x: r.midX, y: r.maxY - radius), radius: radius,
                 startAngle: .pi, endAngle: 0, clockwise: true)
        p.addLine(to: CGPoint(x: r.maxX, y: r.minY))
        p.closeSubpath()
        return p
    }

    private func draw(in c: CGContext) {
        c.setFillColor(.black)
        let outer = Self.arch(CGRect(x: 1, y: 1, width: 16, height: 16))
        let inner = Self.arch(CGRect(x: 3, y: 3, width: 12, height: 12))

        if self == .all {
            c.addPath(outer)
            c.fillPath()
            // 往隧道深處收窄的路面,挖空。
            c.setBlendMode(.clear)
            c.move(to: CGPoint(x: 6, y: 1))
            c.addLine(to: CGPoint(x: 8, y: 9))
            c.addLine(to: CGPoint(x: 10, y: 9))
            c.addLine(to: CGPoint(x: 12, y: 1))
            c.closePath()
            c.fillPath()
            return
        }

        c.addPath(outer)
        c.addPath(inner)
        c.fillPath(using: .evenOdd)

        switch self {
        case .smart:
            c.addPath(Self.arch(CGRect(x: 5, y: 3, width: 8, height: 10)))
            c.fillPath()
        case .alert:
            c.fill(CGRect(x: 8, y: 8, width: 2, height: 5))
            c.fill(CGRect(x: 8, y: 5, width: 2, height: 2))
        case .offline:
            // 先挖一條寬的再畫一條窄的,斜線才不會跟拱門黏成一團。
            c.setLineCap(.round)
            for (mode, width) in [(CGBlendMode.clear, 5.0), (.normal, 2.0)] {
                c.setBlendMode(mode)
                c.setLineWidth(width)
                c.move(to: CGPoint(x: 2, y: 16))
                c.addLine(to: CGPoint(x: 16, y: 2))
                c.strokePath()
            }
        case .off, .all:
            break
        }
    }

    /// template image:顏色由系統(選單列明暗)或 foregroundStyle 決定。
    func image(_ size: CGFloat = grid) -> NSImage {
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
