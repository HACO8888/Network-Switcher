// 圖示產生器:build/AppIcon.iconset/* — App 圖示各尺寸,交給 iconutil 打包成 .icns。
// 選單列的圖示在 Sources/App/RouteIcon.swift,同一個造型。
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

let backdrop = [rgb(0x4C7DFF), rgb(0x1B34D6)]   // 底:鈷藍
let sign = [rgb(0xFFFFFF), rgb(0xDCE7FF)]       // 牌面
let arrow = [rgb(0x2F5BFF), rgb(0x1629B8)]      // 箭頭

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

// MARK: - 主形狀:路牌
//
// 一塊指示轉彎的路牌:「前面不通,往這邊走」正是整個專案在做的事。

func fill(_ ctx: CGContext, _ path: CGPath, _ colors: [CGColor], from: CGPoint, to: CGPoint) {
    ctx.saveGState()
    ctx.addPath(path)
    ctx.clip()
    let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: nil)!
    ctx.drawLinearGradient(g, start: from, end: to, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    ctx.restoreGState()
}

/// 圓角菱形,中心在原點。
func diamond(_ side: CGFloat) -> CGPath {
    var turn = CGAffineTransform(rotationAngle: .pi / 4)
    return CGPath(roundedRect: CGRect(x: -side / 2, y: -side / 2, width: side, height: side),
                  cornerWidth: side * 0.2, cornerHeight: side * 0.2, transform: &turn)
}

/// 往右轉的箭頭:桿子帶圓角轉彎,尖端圓潤。`u` 是牌面邊長。
func turnArrow(_ u: CGFloat) -> CGPath {
    let stem = CGMutablePath()
    stem.move(to: CGPoint(x: -u * 0.21, y: -u * 0.27))
    stem.addArc(tangent1End: CGPoint(x: -u * 0.21, y: u * 0.10), tangent2End: CGPoint(x: u * 0.14, y: u * 0.10),
                radius: u * 0.13)
    stem.addLine(to: CGPoint(x: u * 0.14, y: u * 0.10))
    let shape = CGMutablePath()
    shape.addPath(stem.copy(strokingWithWidth: u * 0.145, lineCap: .round, lineJoin: .round, miterLimit: 4))
    let head = CGMutablePath()
    head.move(to: CGPoint(x: u * 0.12, y: u * 0.29))
    head.addLine(to: CGPoint(x: u * 0.35, y: u * 0.10))
    head.addLine(to: CGPoint(x: u * 0.12, y: -u * 0.09))
    head.closeSubpath()
    shape.addPath(head)
    shape.addPath(head.copy(strokingWithWidth: u * 0.05, lineCap: .round, lineJoin: .round, miterLimit: 4))
    return shape
}

func renderAppIcon(_ size: Int) -> CGImage {
    let s = CGFloat(size)
    let ctx = makeContext(size)

    // Apple 的圖示格線:內容佔畫布約 80%,四周留白給系統陰影。
    let inset = s * 0.098
    let body = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    fill(ctx, squirclePath(in: body), backdrop, from: CGPoint(x: 0, y: body.maxY), to: CGPoint(x: 0, y: body.minY))

    ctx.translateBy(x: body.midX, y: body.midY)
    // 小尺寸的牌子要大一點,箭頭才有足夠的像素。
    let side = body.width * (size <= 32 ? 0.60 : 0.54)
    let plate = diamond(side)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.012), blur: s * 0.05,
                  color: rgb(0x0A1466).copy(alpha: 0.55))
    ctx.addPath(plate)
    ctx.setFillColor(sign[1])
    ctx.fillPath()
    ctx.restoreGState()
    let reach = side * 0.7
    fill(ctx, plate, sign, from: CGPoint(x: 0, y: reach), to: CGPoint(x: 0, y: -reach))
    // 牌子內側的邊線,真的路牌都有;太小的尺寸畫了只會糊。
    if size >= 128 {
        ctx.addPath(diamond(side * 0.9))
        ctx.setStrokeColor(rgb(0x2F5BFF).copy(alpha: 0.30)!)
        ctx.setLineWidth(side * 0.018)
        ctx.strokePath()
    }
    // 箭頭整體的重心偏左下,往右上推一點才會看起來置中。
    ctx.translateBy(x: -side * 0.035, y: side * 0.035)
    fill(ctx, turnArrow(side * 0.84), arrow, from: CGPoint(x: 0, y: side * 0.3), to: CGPoint(x: 0, y: -side * 0.3))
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
