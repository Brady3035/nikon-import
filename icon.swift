// Draws the app icon. Usage: swift icon.swift out.png
import AppKit

let S = 1024
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: S, pixelsHigh: S, bitsPerSample: 8,
    samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
func c(_ h: Int, _ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat(h >> 16 & 255)/255, green: CGFloat(h >> 8 & 255)/255, blue: CGFloat(h & 255)/255, alpha: a)
}
func rr(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat) -> NSBezierPath {
    NSBezierPath(roundedRect: NSRect(x: x, y: y, width: w, height: h), xRadius: r, yRadius: r)
}
func shadowed(_ blur: CGFloat, _ dy: CGFloat, _ a: CGFloat, _ draw: () -> Void) {
    NSGraphicsContext.saveGraphicsState()
    let s = NSShadow(); s.shadowBlurRadius = blur; s.shadowOffset = NSSize(width: 0, height: dy)
    s.shadowColor = c(0x04201F, a); s.set(); draw()
    NSGraphicsContext.restoreGraphicsState()
}

// Background tile
let tile = rr(100, 100, 824, 824, 186)
shadowed(24, -10, 0.35) { c(0x12504F).setFill(); tile.fill() }
NSGradient(starting: c(0x4FB6A8), ending: c(0x12504F))!.draw(in: tile, angle: -90)

// Camera
shadowed(44, -20, 0.45) { c(0x20282B).setFill(); rr(400, 560, 224, 130, 36).fill(); rr(202, 196, 620, 430, 64).fill() }
NSGradient(starting: c(0x3A4549), ending: c(0x1D2527))!.draw(in: rr(400, 560, 224, 130, 36), angle: -90)
NSGradient(starting: c(0x3A4549), ending: c(0x1D2527))!.draw(in: rr(202, 196, 620, 430, 64), angle: -90)
c(0xFFD21F).setFill(); rr(704, 540, 70, 34, 12).fill()
for (r, h) in [(182, 0x11181A), (160, 0x56646A), (140, 0x10202B), (84, 0x24506B)] as [(CGFloat, Int)] {
    c(h).setFill(); NSBezierPath(ovalIn: NSRect(x: 512 - r, y: 396 - r, width: 2 * r, height: 2 * r)).fill()
}

// Arrow dropping into the page
let a = NSBezierPath()
a.move(to: NSPoint(x: 462, y: 850)); a.line(to: NSPoint(x: 562, y: 850))
a.line(to: NSPoint(x: 562, y: 610)); a.line(to: NSPoint(x: 648, y: 610))
a.line(to: NSPoint(x: 512, y: 456)); a.line(to: NSPoint(x: 376, y: 610))
a.line(to: NSPoint(x: 462, y: 610)); a.close()
a.lineJoinStyle = .round; a.lineWidth = 28
shadowed(22, -10, 0.35) { c(0xFFB52E).set(); a.fill(); a.stroke() }
c(0xFFB52E).set(); a.fill(); a.stroke()

try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
