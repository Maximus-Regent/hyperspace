// Draws the Hyperspace app icon and writes Resources/AppIcon.icns.
//
//   swift scripts/make-icon.swift
//
// A deep-space squircle with light-speed streaks, and the two screens of the menu bar icon in front:
// the back one as an outline, the front one as a lit pane of glass.
import AppKit

let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
let work = FileManager.default.temporaryDirectory.appendingPathComponent("hyperspace-icon-\(UUID().uuidString)")
let iconset = work.appendingPathComponent("AppIcon.iconset")
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)

func draw(_ ctx: CGContext, _ s: CGFloat) {
    let space = CGColorSpace(name: CGColorSpace.displayP3)!
    func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
        CGColor(colorSpace: space, components: [r, g, b, a])!
    }

    // The macOS icon grid: an 824 pt body in a 1024 pt canvas, with a soft drop shadow.
    let inset = s * 100 / 1024
    let body = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let radius = body.width * 0.225
    let bodyPath = CGPath(roundedRect: body, cornerWidth: radius, cornerHeight: radius, transform: nil)

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.012), blur: s * 0.03, color: color(0, 0, 0, 0.35))
    ctx.addPath(bodyPath)
    ctx.setFillColor(color(0.05, 0.04, 0.14))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(bodyPath)
    ctx.clip()

    // Deep indigo to violet, lit from the upper right.
    let bg = CGGradient(colorsSpace: space, colors: [
        color(0.42, 0.30, 0.98), color(0.20, 0.12, 0.55), color(0.04, 0.03, 0.14),
    ] as CFArray, locations: [0, 0.45, 1])!
    ctx.drawRadialGradient(
        bg, startCenter: CGPoint(x: body.maxX - body.width * 0.15, y: body.maxY - body.height * 0.1), startRadius: 0,
        endCenter: CGPoint(x: body.midX, y: body.midY), endRadius: body.width * 0.95, options: [.drawsAfterEndLocation]
    )

    // Light-speed streaks, radiating from a vanishing point behind the screens.
    let vanish = CGPoint(x: body.midX + body.width * 0.06, y: body.midY + body.height * 0.02)
    var seed: UInt64 = 0x9E3779B97F4A7C15
    func random() -> CGFloat {
        seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17
        return CGFloat(seed % 10_000) / 10_000
    }
    ctx.setLineCap(.round)
    for _ in 0..<64 {
        let angle = random() * 2 * .pi
        let start = body.width * (0.16 + random() * 0.25)
        let length = body.width * (0.08 + random() * 0.3)
        let from = CGPoint(x: vanish.x + cos(angle) * start, y: vanish.y + sin(angle) * start)
        let to = CGPoint(x: vanish.x + cos(angle) * (start + length), y: vanish.y + sin(angle) * (start + length))
        let streak = CGGradient(colorsSpace: space, colors: [
            color(0.85, 0.85, 1, 0), color(0.85, 0.88, 1, 0.25 + random() * 0.5),
        ] as CFArray, locations: [0, 1])!
        ctx.saveGState()
        ctx.setLineWidth(s * (0.003 + random() * 0.006))
        ctx.move(to: from)
        ctx.addLine(to: to)
        ctx.replacePathWithStrokedPath()
        ctx.clip()
        ctx.drawLinearGradient(streak, start: from, end: to, options: [])
        ctx.restoreGState()
    }

    // The two screens: back one outlined, upper right; front one glass, lower left.
    let line = s * 0.032
    let back = CGRect(x: body.minX + body.width * 0.32, y: body.minY + body.height * 0.34,
                      width: body.width * 0.52, height: body.height * 0.44)
    let front = CGRect(x: body.minX + body.width * 0.15, y: body.minY + body.height * 0.2,
                       width: body.width * 0.48, height: body.height * 0.34)
    let backR = back.width * 0.13, frontR = front.width * 0.13

    ctx.saveGState()
    ctx.setShadow(offset: .zero, blur: s * 0.03, color: color(0.6, 0.55, 1, 0.8))
    ctx.addPath(CGPath(roundedRect: back, cornerWidth: backR, cornerHeight: backR, transform: nil))
    ctx.setStrokeColor(color(0.93, 0.92, 1, 0.95))
    ctx.setLineWidth(line)
    ctx.strokePath()
    ctx.restoreGState()

    // Clear the outline behind the front pane, with a gap, as the menu bar icon does.
    let gap = line * 1.3
    let hole = front.insetBy(dx: -gap, dy: -gap)
    ctx.saveGState()
    ctx.addPath(CGPath(roundedRect: hole, cornerWidth: frontR + gap, cornerHeight: frontR + gap, transform: nil))
    ctx.clip()
    ctx.drawRadialGradient(
        bg, startCenter: CGPoint(x: body.maxX - body.width * 0.15, y: body.maxY - body.height * 0.1), startRadius: 0,
        endCenter: CGPoint(x: body.midX, y: body.midY), endRadius: body.width * 0.95, options: [.drawsAfterEndLocation]
    )
    ctx.restoreGState()

    let frontPath = CGPath(roundedRect: front, cornerWidth: frontR, cornerHeight: frontR, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.01), blur: s * 0.045, color: color(0.35, 0.3, 1, 0.9))
    ctx.addPath(frontPath)
    ctx.setFillColor(color(1, 1, 1, 1))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(frontPath)
    ctx.clip()
    let glass = CGGradient(colorsSpace: space, colors: [
        color(1, 1, 1), color(0.82, 0.84, 1), color(0.62, 0.62, 1),
    ] as CFArray, locations: [0, 0.55, 1])!
    ctx.drawLinearGradient(glass, start: CGPoint(x: front.minX, y: front.maxY),
                           end: CGPoint(x: front.maxX, y: front.minY), options: [])
    // A dock on the pane, so it reads as a desktop.
    let dock = CGRect(x: front.midX - front.width * 0.22, y: front.minY + front.height * 0.09,
                      width: front.width * 0.44, height: front.height * 0.1)
    ctx.addPath(CGPath(roundedRect: dock, cornerWidth: dock.height / 2, cornerHeight: dock.height / 2, transform: nil))
    ctx.setFillColor(color(0.30, 0.22, 0.75, 0.55))
    ctx.fillPath()
    ctx.restoreGState()

    // A fine highlight along the top edge of the body.
    ctx.addPath(bodyPath)
    ctx.setStrokeColor(color(1, 1, 1, 0.14))
    ctx.setLineWidth(s * 0.004)
    ctx.strokePath()
    ctx.restoreGState()
}

func png(size: Int) -> Data {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8, samplesPerPixel: 4,
        hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    )!
    let context = NSGraphicsContext(bitmapImageRep: rep)!
    draw(context.cgContext, CGFloat(size))
    context.flushGraphics()
    return rep.representation(using: .png, properties: [:])!
}

for base in [16, 32, 128, 256, 512] {
    try png(size: base).write(to: iconset.appendingPathComponent("icon_\(base)x\(base).png"))
    try png(size: base * 2).write(to: iconset.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}
try png(size: 1024).write(to: root.appendingPathComponent("assets/icon.png"))

let output = root.appendingPathComponent("Resources/AppIcon.icns")
let task = Process()
task.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
task.arguments = ["-c", "icns", iconset.path, "-o", output.path]
try task.run()
task.waitUntilExit()
try? FileManager.default.removeItem(at: work)
print(task.terminationStatus == 0 ? "Wrote \(output.path)" : "iconutil failed")
