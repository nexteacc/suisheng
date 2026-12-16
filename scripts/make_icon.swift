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
        let green = NSColor(srgbRed: 52.0 / 255.0, green: 199.0 / 255.0, blue: 89.0 / 255.0, alpha: 1) // Apple HIG #34C759
        let glyph = NSRect(x: rect.minX + rect.width * 0.20, y: rect.minY + rect.height * 0.27,
                           width: rect.width * 0.62, height: rect.height * 0.46)
        drawGlyph(in: glyph, color: green, cursorColor: NSColor(srgbRed: 40.0 / 255.0, green: 180.0 / 255.0, blue: 74.0 / 255.0, alpha: 1))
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

// 输入法菜单与光标胶囊图标（16x16 矢量 PDF，纯黑圆角方块 + 镂空声波光标，对标系统 [A] 与豆包矢量 PDF 规范）
// macOS TextInputMenuAgent 与 CursorUIViewService 会自动将单色黑矢量 PDF 识别为模板遮罩：
// 深色顶栏与绿色光标胶囊内自动反白，浅色下拉菜单内保持纯黑。
func writeMenuTemplatePDF(to path: String) {
    var mediaBox = CGRect(x: 0, y: 0, width: 16, height: 16)
    let url = URL(fileURLWithPath: path) as CFURL
    guard let pdfCtx = CGContext(url, mediaBox: &mediaBox, nil) else { return }

    pdfCtx.beginPDFPage(nil)
    let nsCtx = NSGraphicsContext(cgContext: pdfCtx, flipped: false)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = nsCtx

    let combined = NSBezierPath()
    combined.windingRule = .evenOdd

    // 外层圆角徽章（与系统 [A] 输入法图标同尺寸 15x13.5 居中）
    let badgeRect = NSRect(x: 0.75, y: 1.25, width: 14.5, height: 13.5)
    combined.appendRoundedRect(badgeRect, xRadius: 3.2, yRadius: 3.2)

    // 内层镂空：3 根声波竖条 + 右侧文字光标竖线
    let bars: [(x: CGFloat, h: CGFloat)] = [
        (3.1, 4.2),
        (5.6, 7.6),
        (8.1, 5.4)
    ]
    let barW: CGFloat = 1.45
    for bar in bars {
        let r = NSRect(x: bar.x, y: 8.0 - bar.h / 2.0, width: barW, height: bar.h)
        combined.appendRoundedRect(r, xRadius: barW / 2.0, yRadius: barW / 2.0)
    }

    // 右侧 I 形光标（单一闭合 12 顶点多边形，零自交，确保 evenOdd 镂空干净锋利）
    let cx: CGFloat = 11.5
    let hs: CGFloat = 0.62   // 竖干半宽
    let hw: CGFloat = 1.55   // 上下横杠半宽
    let top: CGFloat = 11.8
    let tIn: CGFloat = 10.7
    let bIn: CGFloat = 5.3
    let bot: CGFloat = 4.2
    let cursorPoly = NSBezierPath()
    cursorPoly.move(to: NSPoint(x: cx - hw, y: top))
    cursorPoly.line(to: NSPoint(x: cx + hw, y: top))
    cursorPoly.line(to: NSPoint(x: cx + hw, y: tIn))
    cursorPoly.line(to: NSPoint(x: cx + hs, y: tIn))
    cursorPoly.line(to: NSPoint(x: cx + hs, y: bIn))
    cursorPoly.line(to: NSPoint(x: cx + hw, y: bIn))
    cursorPoly.line(to: NSPoint(x: cx + hw, y: bot))
    cursorPoly.line(to: NSPoint(x: cx - hw, y: bot))
    cursorPoly.line(to: NSPoint(x: cx - hw, y: bIn))
    cursorPoly.line(to: NSPoint(x: cx - hs, y: bIn))
    cursorPoly.line(to: NSPoint(x: cx - hs, y: tIn))
    cursorPoly.line(to: NSPoint(x: cx - hw, y: tIn))
    cursorPoly.close()
    combined.append(cursorPoly)

    NSColor.black.setFill()
    combined.fill()

    NSGraphicsContext.restoreGraphicsState()
    pdfCtx.endPDFPage()
    pdfCtx.closePDF()
}

writeMenuTemplatePDF(to: "\(outDir)/MenuIconTemplate.pdf")
print("icons -> \(outDir)")
