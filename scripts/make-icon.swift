// Draws the TVMirror app icon and writes Resources/AppIcon.icns.
// Run: swift scripts/make-icon.swift
import AppKit
import CoreGraphics

let size: CGFloat = 1024

func render() -> CGImage {
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(data: nil, width: Int(size), height: Int(size), bitsPerComponent: 8, bytesPerRow: 0,
                        space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    func color(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
        CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: a)
    }

    // macOS icon grid: 824pt rounded square centred on a 1024 canvas.
    let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
    let tilePath = CGPath(roundedRect: tile, cornerWidth: 185, cornerHeight: 185, transform: nil)

    // Drop shadow under the tile.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: color(0x000000, 0.35))
    ctx.addPath(tilePath); ctx.setFillColor(color(0x1B1F4B)); ctx.fillPath()
    ctx.restoreGState()

    // Tile background: deep indigo to electric blue.
    ctx.saveGState()
    ctx.addPath(tilePath); ctx.clip()
    let bg = CGGradient(colorsSpace: cs, colors: [color(0x2A1E6B), color(0x2F5BFF)] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(bg, start: CGPoint(x: 100, y: 100), end: CGPoint(x: 924, y: 924), options: [])
    // Soft highlight in the top-left.
    let glow = CGGradient(colorsSpace: cs, colors: [color(0xFFFFFF, 0.18), color(0xFFFFFF, 0)] as CFArray,
                          locations: [0, 1])!
    ctx.drawRadialGradient(glow, startCenter: CGPoint(x: 300, y: 820), startRadius: 0,
                           endCenter: CGPoint(x: 300, y: 820), endRadius: 560, options: [])
    ctx.restoreGState()

    // TV body.
    let tv = CGRect(x: 212, y: 330, width: 600, height: 400)
    let tvPath = CGPath(roundedRect: tv, cornerWidth: 54, cornerHeight: 54, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: color(0x000000, 0.3))
    ctx.addPath(tvPath); ctx.setFillColor(color(0xF4F6FF)); ctx.fillPath()
    ctx.restoreGState()

    // Screen.
    let screen = tv.insetBy(dx: 30, dy: 30)
    let screenPath = CGPath(roundedRect: screen, cornerWidth: 28, cornerHeight: 28, transform: nil)
    ctx.saveGState()
    ctx.addPath(screenPath); ctx.clip()
    let sg = CGGradient(colorsSpace: cs, colors: [color(0x10133A), color(0x1D2C7A)] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(sg, start: CGPoint(x: screen.minX, y: screen.minY),
                           end: CGPoint(x: screen.maxX, y: screen.maxY), options: [])
    ctx.restoreGState()

    // Stand.
    ctx.setFillColor(color(0xF4F6FF))
    ctx.fill(CGRect(x: 482, y: 268, width: 60, height: 66))
    ctx.addPath(CGPath(roundedRect: CGRect(x: 382, y: 244, width: 260, height: 34),
                       cornerWidth: 17, cornerHeight: 17, transform: nil))
    ctx.fillPath()

    // Cast waves from the screen's bottom-left corner.
    let origin = CGPoint(x: screen.minX + 70, y: screen.minY + 62)
    ctx.setFillColor(color(0x7CF2FF))
    ctx.fillEllipse(in: CGRect(x: origin.x - 26, y: origin.y - 26, width: 52, height: 52))
    ctx.setLineCap(.round)
    for (i, r) in [CGFloat(105), 180, 255].enumerated() {
        ctx.setStrokeColor(color(0x7CF2FF, 1 - CGFloat(i) * 0.18))
        ctx.setLineWidth(38)
        ctx.addArc(center: origin, radius: r, startAngle: 0.08 * .pi, endAngle: 0.42 * .pi, clockwise: false)
        ctx.strokePath()
    }
    return ctx.makeImage()!
}

let root = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().deletingLastPathComponent()
let iconset = FileManager.default.temporaryDirectory.appendingPathComponent("AppIcon.iconset")
try? FileManager.default.removeItem(at: iconset)
try! FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)

let master = render()
func write(_ px: Int, _ name: String) {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSGraphicsContext.current?.imageInterpolation = .high
    NSGraphicsContext.current?.cgContext.draw(master, in: CGRect(x: 0, y: 0, width: px, height: px))
    NSGraphicsContext.restoreGraphicsState()
    try! rep.representation(using: .png, properties: [:])!.write(to: iconset.appendingPathComponent(name))
}
for base in [16, 32, 128, 256, 512] {
    write(base, "icon_\(base)x\(base).png")
    write(base * 2, "icon_\(base)x\(base)@2x.png")
}

let resources = root.appendingPathComponent("Resources")
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", iconset.path, "-o", resources.appendingPathComponent("AppIcon.icns").path]
try! p.run(); p.waitUntilExit()
try? FileManager.default.copyItem(at: iconset.appendingPathComponent("icon_512x512@2x.png"),
                                  to: resources.appendingPathComponent("AppIcon.png"))
print(p.terminationStatus == 0 ? "Wrote Resources/AppIcon.icns" : "iconutil failed")
