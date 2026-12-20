// 起源浏览器：打包时用随仓库分发的 Fluent Emoji 星球矢量图，不需要网络。
// 用法：swift scripts/make-icon.swift OUTPUT.png（build-app.sh 调用，再由 iconutil 转成 .icns）。
import AppKit
import CoreGraphics

guard CommandLine.arguments.count == 2 else {
    FileHandle.standardError.write(Data("用法：swift make-icon.swift OUTPUT.png\n".utf8))
    exit(64)
}

func srgb(_ hex: UInt32, _ alpha: CGFloat = 1.0) -> NSColor {
    NSColor(
        srgbRed: CGFloat((hex >> 16) & 0xFF) / 255.0,
        green: CGFloat((hex >> 8) & 0xFF) / 255.0,
        blue: CGFloat(hex & 0xFF) / 255.0,
        alpha: alpha
    )
}

func cgColor(_ hex: UInt32, _ alpha: CGFloat = 1.0) -> CGColor {
    srgb(hex, alpha).cgColor
}

func renderCanvas(size: Int = 1024, draw: (CGContext) -> Void) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: size,
        pixelsHigh: size,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    NSGraphicsContext.saveGraphicsState()
    let nsCtx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = nsCtx
    let cg = nsCtx.cgContext
    cg.setAllowsAntialiasing(true)
    cg.setShouldAntialias(true)
    cg.interpolationQuality = .high
    draw(cg)
    NSGraphicsContext.restoreGraphicsState()
    return rep
}

func drawSquircleBase(
    _ cg: CGContext,
    topColor: UInt32,
    midColor: UInt32,
    bottomColor: UInt32,
    glowColor: UInt32,
    glowCenter: CGPoint = CGPoint(x: 512, y: 740)
) -> CGPath {
    let rect = CGRect(x: 100, y: 100, width: 824, height: 824)
    let path = CGPath(roundedRect: rect, cornerWidth: 185.4, cornerHeight: 185.4, transform: nil)

    cg.saveGState()
    cg.setShadow(offset: CGSize(width: 0, height: -14), blur: 32, color: srgb(0x000000, 0.38).cgColor)
    cg.setFillColor(cgColor(bottomColor))
    cg.addPath(path)
    cg.fillPath()
    cg.restoreGState()

    cg.saveGState()
    cg.addPath(path)
    cg.clip()

    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let grad = CGGradient(
        colorsSpace: space,
        colors: [cgColor(topColor), cgColor(midColor), cgColor(bottomColor)] as CFArray,
        locations: [0.0, 0.52, 1.0]
    )!
    cg.drawLinearGradient(grad, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])

    let radial = CGGradient(
        colorsSpace: space,
        colors: [cgColor(glowColor, 0.55), cgColor(glowColor, 0.0)] as CFArray,
        locations: [0.0, 1.0]
    )!
    cg.drawRadialGradient(
        radial,
        startCenter: glowCenter, startRadius: 0,
        endCenter: glowCenter, endRadius: 520,
        options: [.drawsAfterEndLocation]
    )
    cg.restoreGState()

    cg.saveGState()
    let insetRect = rect.insetBy(dx: 2.5, dy: 2.5)
    let insetPath = CGPath(roundedRect: insetRect, cornerWidth: 183, cornerHeight: 183, transform: nil)
    cg.addPath(insetPath)
    cg.replacePathWithStrokedPath()
    cg.clip()
    let rimGrad = CGGradient(
        colorsSpace: space,
        colors: [cgColor(0xFFFFFF, 0.45), cgColor(0xFFFFFF, 0.08), cgColor(0xFFFFFF, 0.18)] as CFArray,
        locations: [0.0, 0.6, 1.0]
    )!
    cg.setLineWidth(5)
    cg.addPath(insetPath)
    cg.replacePathWithStrokedPath()
    cg.clip()
    cg.drawLinearGradient(rimGrad, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])
    cg.restoreGState()

    return path
}

// https://github.com/microsoft/fluentui-emoji/tree/main/assets/Ringed%20planet/Color (MIT)
let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
let asset = root.appendingPathComponent("Resources/ThirdParty/FluentEmoji/ringed_planet_color.svg")
guard let planet = NSImage(contentsOf: asset) else {
    FileHandle.standardError.write(Data("无法读取图标：\(asset.path)\n".utf8))
    exit(1)
}

let rep = renderCanvas { cg in
    let squircle = drawSquircleBase(
        cg,
        topColor: 0x3449BC,
        midColor: 0x172369,
        bottomColor: 0x0B0E38,
        glowColor: 0x7095FF,
        glowCenter: CGPoint(x: 264, y: 880)
    )
    cg.addPath(squircle)
    cg.clip()
    cg.setShadow(offset: CGSize(width: 0, height: -14), blur: 32, color: cgColor(0x080B35, 0.45))
    planet.draw(in: CGRect(x: 70, y: 70, width: 884, height: 884))
}

guard let png = rep.representation(using: .png, properties: [:]) else {
    FileHandle.standardError.write(Data("PNG 编码失败\n".utf8))
    exit(1)
}
do {
    try png.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
} catch {
    FileHandle.standardError.write(Data("写入 \(CommandLine.arguments[1]) 失败：\(error)\n".utf8))
    exit(1)
}
