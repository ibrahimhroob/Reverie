// Draws the app icon. Usage: swift scripts/icon.swift <output.iconset>
import AppKit
let out = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
func draw(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!; NSGraphicsContext.current = ctx
    let g = ctx.cgContext, k = CGFloat(px) / 1024
    g.scaleBy(x: k, y: k)
    func rgb(_ r: CGFloat, _ gg: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor { CGColor(srgbRed: r, green: gg, blue: b, alpha: a) }
    let body = CGPath(roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824), cornerWidth: 186, cornerHeight: 186, transform: nil)
    g.saveGState(); g.setShadow(offset: CGSize(width: 0, height: -10 * k), blur: 28 * k, color: rgb(0, 0, 0, 0.35)); g.addPath(body); g.setFillColor(rgb(0.1, 0.11, 0.13)); g.fillPath(); g.restoreGState()
    g.saveGState(); g.addPath(body); g.clip()
    g.drawLinearGradient(CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [rgb(0.17, 0.18, 0.21), rgb(0.07, 0.075, 0.09)] as CFArray, locations: [0, 1])!, start: CGPoint(x: 0, y: 924), end: CGPoint(x: 0, y: 100), options: [])
    // Three clips on a timeline, crossed by the playhead.
    func bar(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ c: CGColor) { g.addPath(CGPath(roundedRect: CGRect(x: x, y: y, width: w, height: 132), cornerWidth: 34, cornerHeight: 34, transform: nil)); g.setFillColor(c); g.fillPath() }
    bar(300, 640, 420, rgb(0.62, 0.44, 0.68)); bar(180, 446, 330, rgb(0.33, 0.53, 0.76)); bar(534, 446, 310, rgb(0.33, 0.53, 0.76)); bar(180, 252, 560, rgb(0.36, 0.76, 0.67))
    g.setFillColor(rgb(1, 0.45, 0.32)); g.fill(CGRect(x: 602, y: 170, width: 26, height: 690))
    g.move(to: CGPoint(x: 540, y: 880)); g.addLine(to: CGPoint(x: 690, y: 880)); g.addLine(to: CGPoint(x: 690, y: 810)); g.addLine(to: CGPoint(x: 615, y: 736)); g.addLine(to: CGPoint(x: 540, y: 810)); g.closePath(); g.fillPath()
    g.restoreGState()
    return rep.representation(using: .png, properties: [:])!
}
for s in [16, 32, 128, 256, 512] { for x in [1, 2] { try draw(s * x).write(to: out.appendingPathComponent("icon_\(s)x\(s)\(x == 2 ? "@2x" : "").png")) } }
