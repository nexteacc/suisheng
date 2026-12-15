// 生成随声的应用图标（AppIcon.icns）和输入法菜单图标（MenuIcon.tiff）
// 用法：swift scripts/make_icon.swift <输出目录>
import AppKit

let outDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "build/icons"
try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

func bitmap(_ px: Int, _ draw: (CGFloat) -> Void) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    draw(CGFloat(px))
    NSGraphicsContext.restoreGraphicsState()
    return rep
}

/// 声波 + 文字光标：几根竖条，最右边是一个 I 形光标
func drawGlyph(in rect: NSRect, color: NSColor, cursorColor: NSColor) {
    let heights: [CGFloat] = [0.30, 0.55, 0.85, 0.60, 0.95, 0.45]
    let barW = rect.width * 0.075
    let gap = rect.width * 0.05
    var x = rect.minX
    color.setFill()
    for h in heights {
        let bh = rect.height * h
        let r = NSRect(x: x, y: rect.midY - bh / 2, width: barW, height: bh)
        NSBezierPath(roundedRect: r, xRadius: barW / 2, yRadius: barW / 2).fill()
        x += barW + gap
    }
    // I 形光标
    let cx = x + barW * 0.6
    let top = rect.minY + rect.height * 0.95
    let bottom = rect.minY + rect.height * 0.05
    let serif = rect.width * 0.09
    let path = NSBezierPath()
    path.lineWidth = barW * 0.8
    path.lineCapStyle = .round
    path.move(to: NSPoint(x: cx, y: bottom)); path.line(to: NSPoint(x: cx, y: top))
    path.move(to: NSPoint(x: cx - serif, y: top)); path.line(to: NSPoint(x: cx + serif, y: top))
    path.move(to: NSPoint(x: cx - serif, y: bottom)); path.line(to: NSPoint(x: cx + serif, y: bottom))
    cursorColor.setStroke()
    path.stroke()
}

func appIcon(_ px: Int) -> NSBitmapImageRep {
    bitmap(px) { s in
        let inset = s * 0.09
        let rect = NSRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
        let bg = NSBezierPath(roundedRect: rect, xRadius: rect.width * 0.225, yRadius: rect.width * 0.225)
        NSGradient(colors: [NSColor(white: 1.0, alpha: 1), NSColor(calibratedRed: 0.90, green: 0.95, blue: 0.92, alpha: 1)])!
            .draw(in: bg, angle: -90)
        NSColor(white: 0, alpha: 0.08).setStroke(); bg.lineWidth = max(1, s * 0.004); bg.stroke()
        let green = NSColor(calibratedRed: 0.20, green: 0.66, blue: 0.42, alpha: 1)
        let glyph = NSRect(x: rect.minX + rect.width * 0.20, y: rect.minY + rect.height * 0.27,
                           width: rect.width * 0.62, height: rect.height * 0.46)
        drawGlyph(in: glyph, color: green, cursorColor: NSColor(calibratedRed: 0.12, green: 0.45, blue: 0.28, alpha: 1))
    }
}

let icnsSpecs: [(Int, String)] = [
    (16, "icp4"), (32, "ic11"), (32, "icp5"), (64, "ic12"),
    (128, "ic07"), (256, "ic13"), (256, "ic08"), (512, "ic14"),
    (512, "ic09"), (1024, "ic10")
]

var icnsBody = Data()
for (px, chunkType) in icnsSpecs {
    let png = appIcon(px).representation(using: .png, properties: [:])!
    icnsBody.append(chunkType.data(using: .ascii)!)
    var len = UInt32(8 + png.count).bigEndian
    withUnsafeBytes(of: &len) { icnsBody.append(contentsOf: $0) }
    icnsBody.append(png)
}

var icnsFile = Data("icns".utf8)
var totalLen = UInt32(8 + icnsBody.count).bigEndian
withUnsafeBytes(of: &totalLen) { icnsFile.append(contentsOf: $0) }
icnsFile.append(icnsBody)
try! icnsFile.write(to: URL(fileURLWithPath: "\(outDir)/AppIcon.icns"))

// 输入法菜单与光标切换气泡图标：必须以 Template 结尾且使用纯黑 + Alpha，macOS 才会在深色模式自动反白
let menu1 = bitmap(16) { s in drawGlyph(in: NSRect(x: 1, y: 2, width: s - 2, height: s - 4), color: .black, cursorColor: .black) }
let menu2 = bitmap(32) { s in drawGlyph(in: NSRect(x: 2, y: 4, width: s - 4, height: s - 8), color: .black, cursorColor: .black) }
menu1.size = NSSize(width: 16, height: 16)
menu2.size = NSSize(width: 16, height: 16)
let tiff = NSBitmapImageRep.tiffRepresentationOfImageReps(in: [menu1, menu2], using: .none, factor: 0)!
try! tiff.write(to: URL(fileURLWithPath: "\(outDir)/MenuIconTemplate.tiff"))
print("icons -> \(outDir)")
