import Foundation
import AppKit
import CoreText
import Metal

/// Rasterises styled text with Core Text and caches the resulting GPU textures.
final class TextRenderer: @unchecked Sendable {
    static let shared = TextRenderer()

    struct Rendered { let texture: MTLTexture; let width: Double; let height: Double }
    private struct Key: Hashable { var content: TextContent; var scale: Int; var width: Int; var active: Int; var visible: Int }
    private struct Entry { var value: Rendered; var used: Int }
    private let cache = Locked<(entries: [Key: Entry], clock: Int)>(([:], 0))

    static func font(_ s: TextStyle, size: CGFloat) -> CTFont {
        let table: [(Int, CGFloat)] = [(100, -0.8), (200, -0.6), (300, -0.4), (400, 0), (500, 0.23), (600, 0.3), (700, 0.4), (800, 0.56), (900, 0.62)]
        let weight = table.min { abs($0.0 - s.weight) < abs($1.0 - s.weight) }!.1
        let designs: [String: NSFontDescriptor.SystemDesign] = ["SF Pro Display": .default, "SF Pro": .default, "System": .default, "SF Rounded": .rounded, "New York": .serif, "SF Mono": .monospaced]
        var base: CTFont
        if let design = designs[s.font] {
            let sys = NSFont.systemFont(ofSize: size, weight: NSFont.Weight(weight))
            base = NSFont(descriptor: sys.fontDescriptor.withDesign(design) ?? sys.fontDescriptor, size: size) ?? sys
        } else {
            let d = CTFontDescriptorCreateWithAttributes([kCTFontFamilyNameAttribute: s.font, kCTFontTraitsAttribute: [kCTFontWeightTrait: weight]] as CFDictionary)
            base = CTFontCreateWithFontDescriptor(d, size, nil)
        }
        if s.italic, let i = CTFontCreateCopyWithSymbolicTraits(base, size, nil, .traitItalic, .traitItalic) { base = i }
        return base
    }

    /// `scale` converts 1080-reference points to output pixels; `canvasWidth` is in output pixels.
    func render(_ content: TextContent, scale: Double, canvasWidth: Double, activeWord: Int = -1, visibleCharacters: Int = -1) -> Rendered? {
        var keyed = content
        keyed.animateIn = .none; keyed.animateOut = .none; keyed.animationDuration = 0
        let byWord = content.style.highlight != .none || content.words.contains { $0.color != nil }
        keyed.words = byWord ? content.words.map { WordTiming($0.text, 0, 0, color: $0.color) } : []
        let active = content.style.highlight == .none ? -1 : activeWord
        let key = Key(content: keyed, scale: Int((scale * 4096).rounded()), width: Int(canvasWidth), active: active, visible: visibleCharacters)
        if let hit = cache.with({ c -> Rendered? in
            c.clock += 1
            c.entries[key]?.used = c.clock
            return c.entries[key]?.value
        }) { return hit }
        guard let made = rasterise(content, scale, canvasWidth, active, visibleCharacters) else { return nil }
        cache.with { c in
            c.entries[key] = Entry(value: made, used: c.clock)
            if c.entries.count > 160 { for k in c.entries.sorted(by: { $0.value.used < $1.value.used }).prefix(60).map(\.key) { c.entries[k] = nil } }
        }
        return made
    }

    private func rasterise(_ content: TextContent, _ scale: Double, _ canvasWidth: Double, _ active: Int, _ visible: Int) -> Rendered? {
        let s = content.style, size = CGFloat(max(1, s.size * scale))
        let useWords = !content.words.isEmpty && (s.highlight != .none || content.words.contains { $0.color != nil })
        var string = "", ranges: [NSRange] = []
        if useWords {
            for w in content.words {
                if !string.isEmpty { string += " " }
                let t = s.uppercase ? w.text.uppercased() : w.text
                // A word may start with a line break; its highlight belongs to the letters on the new line.
                let lead = t.utf16.count - t.drop(while: \.isWhitespace).utf16.count
                ranges.append(NSRange(location: string.utf16.count + lead, length: t.utf16.count - lead))
                string += t
            }
        } else { string = s.uppercase ? content.text.uppercased() : content.text }
        guard !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }

        let font = Self.font(s, size: size)
        var alignment: CTTextAlignment = s.align == .left ? .left : s.align == .right ? .right : .center
        var spacing = CGFloat(s.lineHeight - 1) * size
        var breaking = CTLineBreakMode.byWordWrapping
        let paragraph = withUnsafePointer(to: &alignment) { a in withUnsafePointer(to: &spacing) { l in withUnsafePointer(to: &breaking) { b in
            CTParagraphStyleCreate([CTParagraphStyleSetting(spec: .alignment, valueSize: MemoryLayout<CTTextAlignment>.size, value: a),
                                    CTParagraphStyleSetting(spec: .lineSpacingAdjustment, valueSize: MemoryLayout<CGFloat>.size, value: l),
                                    CTParagraphStyleSetting(spec: .lineBreakMode, valueSize: MemoryLayout<CTLineBreakMode>.size, value: b)], 3)
        } } }
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTParagraphStyleAttributeName as String): paragraph,
            NSAttributedString.Key(kCTKernAttributeName as String): CGFloat(s.tracking * scale),
        ]
        let colorKey = NSAttributedString.Key(kCTForegroundColorAttributeName as String)
        let fill = NSMutableAttributedString(string: string, attributes: attributes)
        let all = NSRange(location: 0, length: fill.length)
        fill.addAttribute(colorKey, value: s.color.cgColor, range: all)
        if useWords {
            for (r, w) in zip(ranges, content.words) { if let c = w.color { fill.addAttribute(colorKey, value: c.cgColor, range: r) } }
            if s.highlight == .color, ranges.indices.contains(active) { fill.addAttribute(colorKey, value: s.highlightColor.cgColor, range: ranges[active]) }
            if s.highlight == .reveal { for (i, r) in ranges.enumerated() where i > active { fill.addAttribute(colorKey, value: RGBA.clear.cgColor, range: r) } }
        }
        if visible >= 0 {
            let shown = String(string.prefix(visible)).utf16.count
            if shown < all.length { fill.addAttribute(colorKey, value: RGBA.clear.cgColor, range: NSRange(location: shown, length: all.length - shown)) }
        }

        let setter = CTFramesetterCreateWithAttributedString(fill)
        let limit = CGSize(width: max(size, canvasWidth * s.maxWidth), height: 100_000)
        let fit = CTFramesetterSuggestFrameSizeWithConstraints(setter, CFRange(), nil, limit, nil)
        let bgPad = s.background == nil ? 0 : CGFloat(s.backgroundPadding * scale)
        let stroke = CGFloat(s.strokeWidth * scale)
        let highlightPad = s.highlight == .box ? size * 0.16 : 0
        let shadowBlur = CGFloat(s.shadow) * size * 0.22
        let margin = ceil(max(bgPad, stroke, highlightPad) + max(shadowBlur * 1.6, s.paper && s.background != nil ? size * 0.3 : 0) + size * 0.12)
        let w = ceil(fit.width) + 2, h = ceil(fit.height) + 2
        let pw = Int(w + margin * 2), ph = Int(h + margin * 2)
        guard pw > 0, ph > 0, pw <= 16384, ph <= 16384,
              let ctx = CGContext(data: nil, width: pw, height: ph, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        ctx.setAllowsFontSmoothing(false)
        ctx.setShouldAntialias(true)
        let rect = CGRect(x: margin, y: margin, width: w, height: h)
        let frame = CTFramesetterCreateFrame(setter, CFRange(), CGPath(rect: rect, transform: nil), nil)

        if let bg = s.background {
            ctx.setFillColor(bg.cgColor)
            let r = rect.insetBy(dx: -bgPad, dy: -bgPad * 0.7), radius = min(CGFloat(s.backgroundRadius * scale), min(r.width, r.height) / 2)
            if s.paper { Self.drawPaper(in: r, bg, size: size, scale: scale, seed: content.text, ctx) } else {
                ctx.addPath(CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil))
                ctx.fillPath()
            }
        }
        if useWords, s.highlight == .box, ranges.indices.contains(active) {
            let lines = CTFrameGetLines(frame) as! [CTLine]
            var origins = [CGPoint](repeating: .zero, count: lines.count)
            CTFrameGetLineOrigins(frame, CFRange(), &origins)
            let word = ranges[active]
            for (line, origin) in zip(lines, origins) {
                let lr = CTLineGetStringRange(line)
                guard word.location >= lr.location, word.location < lr.location + lr.length else { continue }
                let x0 = CTLineGetOffsetForStringIndex(line, word.location, nil), x1 = CTLineGetOffsetForStringIndex(line, word.location + word.length, nil)
                var descent: CGFloat = 0
                CTLineGetTypographicBounds(line, nil, &descent, nil)
                // Centred on the capitals, with room for descenders and their outline.
                let below = descent * 0.9 + stroke * 0.5 + highlightPad * 0.4, above = CTFontGetCapHeight(font) + below * 0.85
                let box = CGRect(x: rect.minX + origin.x + x0 - highlightPad, y: rect.minY + origin.y - below,
                                 width: x1 - x0 + highlightPad * 2, height: above + below)
                ctx.setFillColor(s.highlightColor.cgColor)
                let corner = s.paper && s.background != nil ? size * 0.03 : size * 0.16
                ctx.addPath(CGPath(roundedRect: box, cornerWidth: corner, cornerHeight: corner, transform: nil))
                ctx.fillPath()
            }
        }
        ctx.saveGState()
        if s.shadow > 0 { ctx.setShadow(offset: CGSize(width: 0, height: -size * 0.03), blur: shadowBlur, color: CGColor(gray: 0, alpha: min(1, 0.35 + s.shadow * 0.65))) }
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        if stroke > 0 {
            let outline = NSMutableAttributedString(attributedString: fill)
            let solid = s.color.a < 0.01
            outline.addAttribute(NSAttributedString.Key(kCTStrokeWidthAttributeName as String), value: Double(stroke / size) * (solid ? 100 : 200), range: all)
            outline.enumerateAttribute(colorKey, in: all) { value, r, _ in
                let hidden = !solid && value != nil && (value as! CGColor).alpha < 0.01
                outline.addAttribute(NSAttributedString.Key(kCTStrokeColorAttributeName as String), value: hidden ? RGBA.clear.cgColor : s.strokeColor.cgColor, range: r)
            }
            ctx.setLineJoin(.round)
            CTFrameDraw(CTFramesetterCreateFrame(CTFramesetterCreateWithAttributedString(outline), CFRange(), CGPath(rect: rect, transform: nil), nil), ctx)
        }
        CTFrameDraw(frame, ctx)
        if s.stencil { Self.cutStencil(frame, string as NSString, font, size: size, at: rect.origin, ctx) }
        ctx.endTransparencyLayer()
        ctx.restoreGState()
        guard let data = ctx.data, let tex = MetalRenderer.shared.makeTexture(bgra: data, width: pw, height: ph, bytesPerRow: ctx.bytesPerRow, mipmapped: false) else { return nil }
        return Rendered(texture: tex, width: Double(pw), height: Double(ph))
    }

    /// A strip of aged paper with torn ends. The same words always tear the same way, so it holds still while words light up.
    private static func drawPaper(in r: CGRect, _ color: RGBA, size: CGFloat, scale: Double, seed: String, _ ctx: CGContext) {
        var g = SeededRandom(seed.utf8.reduce(17) { $0 &* 31 &+ UInt64($1) })
        func wander(_ k: CGFloat) -> CGFloat { CGFloat(g.unit() * 2 - 1) * k }
        let path = CGMutablePath(), step = max(3, size * 0.1), tear = size * 0.055, edge = size * 0.014
        path.move(to: CGPoint(x: r.minX, y: r.minY))
        for x in stride(from: r.minX + size, to: r.maxX - size * 0.4, by: size) { path.addLine(to: CGPoint(x: x, y: r.minY + wander(edge))) }
        for y in stride(from: r.minY, through: r.maxY, by: step) { path.addLine(to: CGPoint(x: r.maxX + wander(tear), y: y)) }
        for x in stride(from: r.maxX - size, to: r.minX + size * 0.4, by: -size) { path.addLine(to: CGPoint(x: x, y: r.maxY + wander(edge))) }
        for y in stride(from: r.maxY, through: r.minY, by: -step) { path.addLine(to: CGPoint(x: r.minX + wander(tear), y: y)) }
        path.closeSubpath()
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -size * 0.07), blur: size * 0.2, color: CGColor(gray: 0, alpha: 0.5))
        ctx.addPath(path); ctx.setFillColor(color.cgColor); ctx.fillPath()
        ctx.restoreGState()
        ctx.saveGState()
        ctx.addPath(path); ctx.clip()
        let brown = RGBA(0.42, 0.28, 0.1)
        func tint(_ a: Double) -> CGColor { var c = brown; c.a = a * color.a; return c.cgColor }
        // Darker towards the edges, then flecks of fibre.
        if let shade = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!, colors: [tint(0.2), tint(0), tint(0), tint(0.24)] as CFArray, locations: [0, 0.3, 0.72, 1]) {
            ctx.drawLinearGradient(shade, start: CGPoint(x: 0, y: r.maxY), end: CGPoint(x: 0, y: r.minY), options: [])
        }
        let area = Double(r.width * r.height) / (scale * scale), px = max(1, CGFloat(scale))
        for (n, a, w) in [(area / 95, 0.13, 1.5), (area / 700, 0.2, 2.6)] {
            ctx.setFillColor(tint(a))
            for _ in 0..<min(6000, Int(n)) {
                let d = px * CGFloat(w * (0.6 + g.unit()))
                ctx.fill(CGRect(x: r.minX + CGFloat(g.unit()) * r.width, y: r.minY + CGFloat(g.unit()) * r.height, width: d * CGFloat(1 + g.unit()), height: d))
            }
        }
        ctx.restoreGState()
    }

    /// Cuts the bridges that hold the middle of round letters in a real stencil.
    private static func cutStencil(_ frame: CTFrame, _ text: NSString, _ font: CTFont, size: CGFloat, at origin: CGPoint, _ ctx: CGContext) {
        let lines = CTFrameGetLines(frame) as! [CTLine], cut = Set("ABCDGHOPQRSU023689&".utf16), bar = max(1, size * 0.052)
        var origins = [CGPoint](repeating: .zero, count: lines.count)
        CTFrameGetLineOrigins(frame, CFRange(), &origins)
        ctx.saveGState(); ctx.setBlendMode(.clear)
        for (line, o) in zip(lines, origins) {
            for run in CTLineGetGlyphRuns(line) as! [CTRun] {
                let n = CTRunGetGlyphCount(run)
                var glyphs = [CGGlyph](repeating: 0, count: n), at = [CGPoint](repeating: .zero, count: n), index = [CFIndex](repeating: 0, count: n), box = [CGRect](repeating: .zero, count: n)
                CTRunGetGlyphs(run, CFRange(), &glyphs); CTRunGetPositions(run, CFRange(), &at); CTRunGetStringIndices(run, CFRange(), &index)
                CTFontGetBoundingRectsForGlyphs(font, .horizontal, glyphs, &box, n)
                for i in 0..<n where index[i] < text.length && cut.contains(text.character(at: index[i])) {
                    let b = box[i].offsetBy(dx: origin.x + o.x + at[i].x, dy: origin.y + o.y + at[i].y)
                    ctx.fill(CGRect(x: b.midX - bar / 2, y: b.minY - size * 0.05, width: bar, height: b.height + size * 0.1))
                }
            }
        }
        ctx.restoreGState()
    }

    /// Text size in 1080-reference pixels, for hit testing on the canvas.
    func measure(_ content: TextContent, canvas: CGSize) -> CGSize {
        let scale = canvas.height / 1080
        guard let r = render(content, scale: scale, canvasWidth: canvas.width) else { return .zero }
        return CGSize(width: r.width, height: r.height)
    }
}
