// 圖示產生器
//
// 產出兩組東西:
//   build/AppIcon.iconset/*   — App 圖示各尺寸,交給 iconutil 打包成 .icns
//   build/Resources/*.png     — 選單列的 template image(黑色 + alpha,系統會自動配合明暗)
//
// 全部用 CoreGraphics 畫,不依賴任何素材檔。

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let outputRoot = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "build"

// MARK: - 調色

let ink = CGColor(red: 0.055, green: 0.071, blue: 0.086, alpha: 1)      // #0E1216
let inkTop = CGColor(red: 0.106, green: 0.145, blue: 0.192, alpha: 1)   // #1B2531
let cobalt = CGColor(red: 0.129, green: 0.282, blue: 1.0, alpha: 1)     // #2148FF
let rail = CGColor(red: 0.259, green: 0.310, blue: 0.365, alpha: 1)     // #424F5D
let bright = CGColor(red: 1, green: 1, blue: 1, alpha: 1)

// MARK: - 工具

func makeContext(_ size: Int) -> CGContext {
    let ctx = CGContext(
        data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setAllowsAntialiasing(true)
    ctx.interpolationQuality = .high
    return ctx
}

func write(_ image: CGImage, to path: String) {
    let url = URL(fileURLWithPath: path)
    try? FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    guard let dest = CGImageDestinationCreateWithURL(
        url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
    CGImageDestinationAddImage(dest, image, nil)
    CGImageDestinationFinalize(dest)
}

/// macOS 圖示的圓角矩形 — 用連續曲率的近似值,比一般圓角柔和。
func squirclePath(in rect: CGRect) -> CGPath {
    let radius = rect.width * 0.2237
    return CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
}

// MARK: - 主形狀:地道
//
// 一個拱門,底下三條軌道匯入 — 三個世界,一個入口。
// 這是整個專案的核心動作,拿來當識別。

func drawArch(in ctx: CGContext, size s: CGFloat, stroke: CGColor, dot: CGColor, ground: CGColor?) {
    let lineWidth = s * 0.095
    let archWidth = s * 0.52
    let baseline = s * 0.235
    let archTop = s * 0.80
    let centreX = s / 2
    let radius = archWidth / 2

    // 地平線 — 讓拱門站在地上,才讀得出是隧道口而不是磁鐵。
    if let ground {
        ctx.setStrokeColor(ground)
        ctx.setLineWidth(lineWidth * 0.62)
        ctx.setLineCap(.round)
        ctx.move(to: CGPoint(x: s * 0.135, y: baseline))
        ctx.addLine(to: CGPoint(x: s * 0.865, y: baseline))
        ctx.strokePath()
    }

    // 拱門本體:兩根柱子 + 半圓頂。
    ctx.setStrokeColor(stroke)
    ctx.setLineWidth(lineWidth)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    let path = CGMutablePath()
    path.move(to: CGPoint(x: centreX - radius, y: baseline + lineWidth * 0.35))
    path.addLine(to: CGPoint(x: centreX - radius, y: archTop - radius))
    path.addArc(center: CGPoint(x: centreX, y: archTop - radius),
                radius: radius, startAngle: .pi, endAngle: 0, clockwise: true)
    path.addLine(to: CGPoint(x: centreX + radius, y: baseline + lineWidth * 0.35))
    ctx.addPath(path)
    ctx.strokePath()

    // 隧道盡頭的光。
    ctx.setFillColor(dot)
    let dotRadius = s * 0.072
    ctx.fillEllipse(in: CGRect(x: centreX - dotRadius, y: archTop - radius - dotRadius,
                               width: dotRadius * 2, height: dotRadius * 2))
}

// MARK: - App 圖示

func renderAppIcon(_ size: Int) -> CGImage {
    let s = CGFloat(size)
    let ctx = makeContext(size)

    // Apple 的圖示格線:內容佔畫布約 80%,四周留白給系統陰影。
    let inset = s * 0.098
    let body = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)

    ctx.saveGState()
    ctx.addPath(squirclePath(in: body))
    ctx.clip()
    let gradient = CGGradient(
        colorsSpace: CGColorSpaceCreateDeviceRGB(),
        colors: [inkTop, ink] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(gradient,
                           start: CGPoint(x: 0, y: body.maxY),
                           end: CGPoint(x: 0, y: body.minY), options: [])
    ctx.restoreGState()

    // 內容畫在 body 的座標系裡。
    ctx.saveGState()
    ctx.translateBy(x: body.minX, y: body.minY)
    drawArch(in: ctx, size: body.width, stroke: cobalt, dot: bright, ground: rail)
    ctx.restoreGState()

    return ctx.makeImage()!
}

// MARK: - 選單列圖示
//
// Template image:只有黑色與 alpha 有意義,系統會依選單列明暗自動反轉。
// 四個模式各有明確不同的輪廓,16px 也分得出來。

enum Glyph: String, CaseIterable {
    case campus, tunnel, outside, `default`
}

func renderMenuIcon(_ glyph: Glyph, size: Int) -> CGImage {
    let s = CGFloat(size)
    let ctx = makeContext(size)
    let black = CGColor(red: 0, green: 0, blue: 0, alpha: 1)
    ctx.setStrokeColor(black)
    ctx.setFillColor(black)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    let w = s * 0.105
    ctx.setLineWidth(w)

    switch glyph {
    case .campus:
        // 學士帽:一片斜板 + 帽身 + 流蘇。
        let c = s / 2
        let half = s * 0.40
        let boardY = s * 0.62
        let path = CGMutablePath()
        path.move(to: CGPoint(x: c - half, y: boardY))
        path.addLine(to: CGPoint(x: c, y: boardY + s * 0.20))
        path.addLine(to: CGPoint(x: c + half, y: boardY))
        path.addLine(to: CGPoint(x: c, y: boardY - s * 0.20))
        path.closeSubpath()
        ctx.addPath(path)
        ctx.fillPath()
        // 帽身
        ctx.move(to: CGPoint(x: c - s * 0.20, y: boardY - s * 0.085))
        ctx.addLine(to: CGPoint(x: c - s * 0.20, y: s * 0.26))
        ctx.addCurve(to: CGPoint(x: c + s * 0.20, y: s * 0.26),
                     control1: CGPoint(x: c - s * 0.06, y: s * 0.16),
                     control2: CGPoint(x: c + s * 0.06, y: s * 0.16))
        ctx.addLine(to: CGPoint(x: c + s * 0.20, y: boardY - s * 0.085))
        ctx.strokePath()

    case .tunnel:
        // 拱門 — 跟 App 圖示同一個記號。
        drawArch(in: ctx, size: s, stroke: black, dot: black, ground: black)

    case .outside:
        // 地球:圓 + 赤道 + 一條經線。
        let r = s * 0.34
        let c = CGPoint(x: s / 2, y: s / 2)
        ctx.strokeEllipse(in: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2))
        ctx.move(to: CGPoint(x: c.x - r, y: c.y))
        ctx.addLine(to: CGPoint(x: c.x + r, y: c.y))
        ctx.strokePath()
        ctx.saveGState()
        ctx.translateBy(x: c.x, y: c.y)
        ctx.scaleBy(x: 0.46, y: 1)
        ctx.strokeEllipse(in: CGRect(x: -r, y: -r, width: r * 2, height: r * 2))
        ctx.restoreGState()

    case .default:
        // 逆時針迴轉箭頭 — 回到系統原本的設定。
        let r = s * 0.30
        let c = CGPoint(x: s / 2, y: s / 2)
        let start = CGFloat.pi * 0.42
        let end = CGFloat.pi * 1.52
        ctx.addArc(center: c, radius: r, startAngle: start, endAngle: end, clockwise: false)
        ctx.strokePath()

        // 箭頭放在弧的終點,朝著行進方向(切線)。
        let tip = CGPoint(x: c.x + r * cos(end), y: c.y + r * sin(end))
        let heading = end + .pi / 2          // 逆時針前進方向
        let barb = s * 0.30
        ctx.saveGState()
        ctx.translateBy(x: tip.x, y: tip.y)
        ctx.rotate(by: heading)
        let head = CGMutablePath()
        head.move(to: CGPoint(x: barb * 0.58, y: 0))
        head.addLine(to: CGPoint(x: -barb * 0.30, y: barb * 0.50))
        head.addLine(to: CGPoint(x: -barb * 0.30, y: -barb * 0.50))
        head.closeSubpath()
        ctx.addPath(head)
        ctx.fillPath()
        ctx.restoreGState()
    }

    return ctx.makeImage()!
}

// MARK: - 輸出

for size in [16, 32, 64, 128, 256, 512, 1024] {
    let image = renderAppIcon(size)
    // iconutil 認的檔名規則。
    let scale1 = size
    write(image, to: "\(outputRoot)/AppIcon.iconset/icon_\(scale1)x\(scale1).png")
    if size >= 32 {
        let half = size / 2
        write(image, to: "\(outputRoot)/AppIcon.iconset/icon_\(half)x\(half)@2x.png")
    }
}

for glyph in Glyph.allCases {
    write(renderMenuIcon(glyph, size: 18), to: "\(outputRoot)/Resources/mode-\(glyph.rawValue).png")
    write(renderMenuIcon(glyph, size: 36), to: "\(outputRoot)/Resources/mode-\(glyph.rawValue)@2x.png")
    write(renderMenuIcon(glyph, size: 54), to: "\(outputRoot)/Resources/mode-\(glyph.rawValue)@3x.png")
}

print("圖示已產生於 \(outputRoot)")
