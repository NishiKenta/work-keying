// 暫定のアプリアイコン（1024×1024 の PNG）を描く: ダークガラスの角丸の板に、光る縁のキーキャップと ⌘ の記号。
//   swift scripts/icon/make-icon.swift <出力.png>
// デザイナーの PNG に差し替えるときは、これは使わず scripts/build-icon.sh <png> を実行する。
import AppKit

let args = CommandLine.arguments
guard args.count == 2 else {
    FileHandle.standardError.write(Data("usage: make-icon.swift <out.png>\n".utf8))
    exit(2)
}
let px = 1024
guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                                 hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
else { exit(1) }
rep.size = NSSize(width: px, height: px)
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let ctx = NSGraphicsContext.current!.cgContext
ctx.setAllowsAntialiasing(true)
ctx.interpolationQuality = .high

func color(_ hex: UInt32, _ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: a)
}

// macOS のアイコンの格子: 1024 の中に 824 の角丸（半径 約 185）を置き、下に影
let plate = NSRect(x: 100, y: 100, width: 824, height: 824)
let plateRadius: CGFloat = 186
let platePath = NSBezierPath(roundedRect: plate, xRadius: plateRadius, yRadius: plateRadius)

// 影
NSGraphicsContext.saveGraphicsState()
let shadow = NSShadow()
shadow.shadowColor = color(0x000000, 0.45)
shadow.shadowBlurRadius = 28
shadow.shadowOffset = NSSize(width: 0, height: -14)
shadow.set()
color(0x101318).setFill()
platePath.fill()
NSGraphicsContext.restoreGraphicsState()

// 板: 濃紺〜黒の縦のグラデーション
NSGraphicsContext.saveGraphicsState()
platePath.addClip()
NSGradient(colors: [color(0x2A3140), color(0x161A22), color(0x0B0D12)], atLocations: [0, 0.55, 1], colorSpace: .sRGB)?
    .draw(in: plate, angle: -90)
// 左上からの淡い色の光（ガラスの奥行き）
NSGradient(colors: [color(0x5AC8FA, 0.30), color(0x5AC8FA, 0)])?
    .draw(fromCenter: NSPoint(x: plate.minX + 180, y: plate.maxY - 160), radius: 0,
          toCenter: NSPoint(x: plate.minX + 180, y: plate.maxY - 160), radius: 620, options: [])
NSGradient(colors: [color(0xAF52DE, 0.22), color(0xAF52DE, 0)])?
    .draw(fromCenter: NSPoint(x: plate.maxX - 120, y: plate.minY + 120), radius: 0,
          toCenter: NSPoint(x: plate.maxX - 120, y: plate.minY + 120), radius: 560, options: [])
// 上半分の光沢（ガラスの反射）
let gloss = NSBezierPath()
gloss.move(to: NSPoint(x: plate.minX, y: plate.midY + 120))
gloss.curve(to: NSPoint(x: plate.maxX, y: plate.midY + 220),
            controlPoint1: NSPoint(x: plate.minX + 300, y: plate.midY + 40),
            controlPoint2: NSPoint(x: plate.maxX - 260, y: plate.midY + 120))
gloss.line(to: NSPoint(x: plate.maxX, y: plate.maxY))
gloss.line(to: NSPoint(x: plate.minX, y: plate.maxY))
gloss.close()
NSGradient(colors: [color(0xFFFFFF, 0.10), color(0xFFFFFF, 0.02)])?.draw(in: gloss, angle: -90)
NSGraphicsContext.restoreGraphicsState()

// 板の縁（細い光沢の線）
let rim = NSBezierPath(roundedRect: plate.insetBy(dx: 3, dy: 3), xRadius: plateRadius - 3, yRadius: plateRadius - 3)
rim.lineWidth = 6
color(0xFFFFFF, 0.16).setStroke()
rim.stroke()

// キーキャップ: 下の段（側面）と上面
let capOuter = NSRect(x: 252, y: 236, width: 520, height: 520)
let capRadius: CGFloat = 112
NSGraphicsContext.saveGraphicsState()
let capShadow = NSShadow()
capShadow.shadowColor = color(0x000000, 0.55)
capShadow.shadowBlurRadius = 40
capShadow.shadowOffset = NSSize(width: 0, height: -22)
capShadow.set()
let side = NSBezierPath(roundedRect: capOuter, xRadius: capRadius, yRadius: capRadius)
NSGradient(colors: [color(0x3A4252), color(0x1A1E27)])?.draw(in: side, angle: -90)
NSGraphicsContext.restoreGraphicsState()

let top = NSRect(x: capOuter.minX + 34, y: capOuter.minY + 70, width: capOuter.width - 68, height: capOuter.height - 96)
let topPath = NSBezierPath(roundedRect: top, xRadius: 86, yRadius: 86)
NSGradient(colors: [color(0x4B5568), color(0x2B313E)])?.draw(in: topPath, angle: -90)
// 上面のガラスの光沢
NSGraphicsContext.saveGraphicsState()
topPath.addClip()
NSGradient(colors: [color(0xFFFFFF, 0.18), color(0xFFFFFF, 0)])?.draw(in: NSRect(x: top.minX, y: top.midY, width: top.width, height: top.height / 2), angle: -90)
NSGraphicsContext.restoreGraphicsState()
// 上面の縁の光（青〜紫のグラデーションの線。線の形で切り抜いて塗る）
NSGraphicsContext.saveGraphicsState()
let glow = NSShadow()
glow.shadowColor = color(0x64D2FF, 0.85)
glow.shadowBlurRadius = 26
glow.shadowOffset = .zero
glow.set()
let ring = NSBezierPath(roundedRect: top.insetBy(dx: -2.5, dy: -2.5), xRadius: 88.5, yRadius: 88.5)
ring.append(NSBezierPath(roundedRect: top.insetBy(dx: 2.5, dy: 2.5), xRadius: 83.5, yRadius: 83.5).reversed)
ring.addClip()
NSGradient(colors: [color(0x64D2FF, 0.95), color(0xBF5AF2, 0.85)])?.draw(in: top.insetBy(dx: -10, dy: -10), angle: -45)
NSGraphicsContext.restoreGraphicsState()

// ⌘ の記号（SF Symbols）
if let sym = NSImage(systemSymbolName: "command", accessibilityDescription: nil)?
    .withSymbolConfiguration(.init(pointSize: 230, weight: .semibold)) {
    let tinted = NSImage(size: sym.size, flipped: false) { r in
        sym.draw(in: r)
        color(0xF2F5FA).set()
        r.fill(using: .sourceAtop)
        return true
    }
    let s = tinted.size
    let rect = NSRect(x: top.midX - s.width / 2, y: top.midY - s.height / 2 + 4, width: s.width, height: s.height)
    NSGraphicsContext.saveGraphicsState()
    let symShadow = NSShadow()
    symShadow.shadowColor = color(0x64D2FF, 0.55)
    symShadow.shadowBlurRadius = 18
    symShadow.set()
    tinted.draw(in: rect)
    NSGraphicsContext.restoreGraphicsState()
}

NSGraphicsContext.restoreGraphicsState()
guard let png = rep.representation(using: .png, properties: [:]) else { exit(1) }
do { try png.write(to: URL(fileURLWithPath: args[1])) } catch {
    FileHandle.standardError.write(Data("cannot write \(args[1])\n".utf8))
    exit(1)
}
