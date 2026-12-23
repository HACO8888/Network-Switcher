// 圖示產生器:build/AppIcon.iconset/* — App 圖示各尺寸,交給 iconutil 打包成 .icns。
// 選單列的圖示在 Sources/App/TunnelIcon.swift,同一個造型。
//
// 全部用 CoreGraphics 畫,不依賴任何素材檔。

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let outputRoot = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "build"

// MARK: - 調色

func rgb(_ hex: Int) -> CGColor {
    CGColor(red: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
}

let backdrop = [rgb(0x3D6BFF), rgb(0x1A2FC4)]                       // 山體:鈷藍
let rings = [rgb(0x1626A0), rgb(0x101B78), rgb(0x0A1152)]           // 洞壁:越深越暗
let glow = [rgb(0xFFFFFF), rgb(0xBFE3FF)]                           // 盡頭的光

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

// MARK: - 主形狀:隧道
//
// 一層一層往內縮、越來越暗的洞壁,盡頭是亮的,路從亮處鋪出來。
// 「從這頭進去、從牆外出來」是整個專案的核心動作,拿來當識別。

func archPath(_ r: CGRect) -> CGPath {
    let p = CGMutablePath(), radius = r.width / 2
    p.move(to: CGPoint(x: r.minX, y: r.minY))
    p.addLine(to: CGPoint(x: r.minX, y: r.maxY - radius))
    p.addArc(center: CGPoint(x: r.midX, y: r.maxY - radius), radius: radius,
             startAngle: .pi, endAngle: 0, clockwise: true)
    p.addLine(to: CGPoint(x: r.maxX, y: r.minY))
    p.closeSubpath()
    return p
}

func fill(_ ctx: CGContext, _ path: CGPath, _ colors: [CGColor], from: CGPoint, to: CGPoint) {
    ctx.saveGState()
    ctx.addPath(path)
    ctx.clip()
    let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: nil)!
    ctx.drawLinearGradient(g, start: from, end: to, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    ctx.restoreGState()
}

func renderAppIcon(_ size: Int) -> CGImage {
    let s = CGFloat(size)
    let ctx = makeContext(size)

    // Apple 的圖示格線:內容佔畫布約 80%,四周留白給系統陰影。
    let inset = s * 0.098
    let body = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let w = body.width
    let plate = squirclePath(in: body)
    fill(ctx, plate, backdrop, from: CGPoint(x: 0, y: body.maxY), to: CGPoint(x: 0, y: body.minY))

    ctx.saveGState()
    ctx.addPath(plate)
    ctx.clip()
    ctx.translateBy(x: body.midX, y: body.minY)

    // 洞壁。小尺寸只留一層:16px 裡擠三層就是一團灰。
    let widths: [CGFloat] = size < 64 ? [0.74] : [0.78, 0.64, 0.51]
    let floor = w * 0.17
    for (i, k) in widths.enumerated() {
        let width = w * k
        ctx.addPath(archPath(CGRect(x: -width / 2, y: floor, width: width, height: width * 0.90)))
        ctx.setFillColor(size < 64 ? rings[2] : rings[i])
        ctx.fillPath()
    }

    // 盡頭的光。
    let mouth = w * (size < 64 ? 0.42 : 0.37)
    let opening = CGRect(x: -mouth / 2, y: floor, width: mouth, height: mouth * 1.02)
    ctx.saveGState()
    if size >= 64 {
        ctx.setShadow(offset: .zero, blur: w * 0.09, color: rgb(0x6FB6FF))
    }
    ctx.addPath(archPath(opening))
    ctx.setFillColor(glow[1])
    ctx.fillPath()
    ctx.restoreGState()
    fill(ctx, archPath(opening), glow, from: CGPoint(x: 0, y: opening.maxY), to: CGPoint(x: 0, y: opening.minY))

    // 路:從洞口往前鋪開。
    let road = CGMutablePath()
    road.move(to: CGPoint(x: -mouth / 2, y: floor))
    road.addLine(to: CGPoint(x: mouth / 2, y: floor))
    road.addLine(to: CGPoint(x: w * 0.40, y: 0))
    road.addLine(to: CGPoint(x: -w * 0.40, y: 0))
    road.closeSubpath()
    fill(ctx, road, [glow[1], rgb(0x7DB4FF)], from: CGPoint(x: 0, y: floor), to: .zero)
    ctx.restoreGState()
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


print("圖示已產生於 \(outputRoot)")
