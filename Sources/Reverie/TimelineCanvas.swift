import SwiftUI
import AppKit
import ReverieCore

/// The timeline. Draws only what's visible; the playhead is its own layer so playback never redraws clips.
/// Drags run the real edit on a copy of the project and draw the result, then commit it on release.
final class TimelineCanvas: NSView {
    unowned let model: AppModel
    private var session: EditorSession { model.session }
    /// What is on screen: the project, or the preview of a drag in progress.
    private var shown: Project { preview ?? session.project }

    static let headerW: CGFloat = 156, rulerH: CGFloat = 26, topPad: CGFloat = 22, bottomPad: CGFloat = 40
    private(set) var pps: CGFloat = 60
    private var origin = CGPoint.zero
    private var preview: Project?
    private var previewSelection: Set<String>?
    private var snapLine: Double?
    private var marquee: CGRect?
    private var hint: (text: String, at: CGPoint)?
    private var dropAt: (time: Double, row: Int?)?
    private var needsFit = true
    private var waves: [String: Waveform] = [:], waveJobs = Set<String>()
    private let playhead = CALayer(), knob = CAShapeLayer(), clipper = CALayer()
    private(set) var lastDraw = 0.0

    private enum Part { case body, left, right, fadeIn, fadeOut, volume, transition }
    private enum Drag {
        case none, scrub, pan(CGPoint, CGPoint)
        case pending(id: String, at: CGPoint, grab: Double, copy: Bool), move(id: String, at: CGPoint, grab: Double, copy: Bool)
        case slip(id: String, from: CGFloat), trim(id: String, edge: TrimEdge), fade(id: String, out: Bool), volume(id: String), marquee(CGPoint, Set<String>), marker(String), transition(String), range(start: Bool)
    }
    private var drag = Drag.none

    init(model: AppModel) {
        self.model = model
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        clipper.masksToBounds = true; clipper.zPosition = 10
        playhead.backgroundColor = Theme.NS.accent.cgColor
        let k = CGMutablePath(); k.move(to: CGPoint(x: -6, y: 0)); k.addLine(to: CGPoint(x: 6, y: 0)); k.addLine(to: CGPoint(x: 6, y: 9)); k.addLine(to: CGPoint(x: 0, y: 15)); k.addLine(to: CGPoint(x: -6, y: 9)); k.closeSubpath()
        knob.path = k; knob.fillColor = Theme.NS.accent.cgColor
        registerForDraggedTypes([.fileURL, .string])
        setAccessibilityLabel("Timeline"); setAccessibilityRole(.group)
    }
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func makeBackingLayer() -> CALayer { let l = super.makeBackingLayer(); l.drawsAsynchronously = true; return l }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let layer, window != nil else { return }
        if clipper.superlayer == nil { layer.addSublayer(clipper); clipper.addSublayer(playhead); clipper.addSublayer(knob) }
        for l in [clipper, playhead, knob] { l.contentsScale = window!.backingScaleFactor }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect, .cursorUpdate], owner: self))
    }

    // MARK: Geometry

    private struct Row { var track: Int; var y: CGFloat; var h: CGFloat }
    private func height(_ t: Track) -> CGFloat {
        if t.kind == .audio { return 46 }
        return !t.clips.isEmpty && t.clips.allSatisfy({ $0.assetID == nil }) ? 28 : 58
    }
    private func rows(_ p: Project) -> [Row] {
        var y = Self.rulerH + Self.topPad - origin.y, out: [Row] = []
        for i in p.tracks.indices.filter({ p.tracks[$0].kind == .video }).reversed() { let h = height(p.tracks[i]); out.append(Row(track: i, y: y, h: h)); y += h + 3 }
        y += 5
        for i in p.tracks.indices where p.tracks[i].kind == .audio { let h = height(p.tracks[i]); out.append(Row(track: i, y: y, h: h)); y += h + 3 }
        return out
    }
    private var contentHeight: CGFloat { (rows(shown).last.map { $0.y + $0.h } ?? 0) + origin.y + Self.bottomPad }
    private func x(_ t: Double) -> CGFloat { Self.headerW + CGFloat(t) * pps - origin.x }
    private func time(_ x: CGFloat) -> Double { Double((x - Self.headerW + origin.x) / pps) }
    private var laneW: CGFloat { max(10, bounds.width - Self.headerW) }
    private func rect(_ c: Clip, _ r: Row) -> CGRect { CGRect(x: x(c.start), y: r.y, width: max(2, CGFloat(c.duration) * pps - 1), height: r.h) }

    /// Position of a time on a track, for tests: `dy` is a fraction of the row's height.
    func point(_ t: Double, _ track: Int, _ dy: CGFloat) -> CGPoint { let r = rows(session.project).first { $0.track == track }!; return CGPoint(x: x(t), y: r.y + r.h * dy) }

    private func clampOrigin() {
        let w = CGFloat(shown.duration) * pps + laneW * 0.6
        origin.x = origin.x.clamped(0, max(0, w - laneW))
        origin.y = origin.y.clamped(0, max(0, contentHeight - bounds.height))
    }
    func setZoom(_ z: CGFloat, around anchor: CGFloat? = nil) {
        let a = anchor ?? { let p = x(session.playhead); return p > Self.headerW && p < bounds.width ? p : bounds.midX }()
        let t = time(a)
        pps = z.clamped(0.05, 1200)
        origin.x = CGFloat(t) * pps - (a - Self.headerW)
        clampOrigin()
        if abs(model.zoom - Double(pps)) > 0.001 { model.zoom = Double(pps) }
        refresh()
    }
    func fit() {
        guard bounds.width > Self.headerW + 40 else { needsFit = true; return }
        needsFit = false
        let d = max(session.project.duration, 1)
        origin.x = 0
        pps = ((laneW - 60) / CGFloat(d)).clamped(0.05, 120); model.zoom = Double(pps)
        clampOrigin(); refresh()
    }
    override func setFrameSize(_ s: NSSize) {
        super.setFrameSize(s)
        if needsFit { fit() }
        clampOrigin(); refresh()
    }
    func refresh() { needsDisplay = true; placePlayhead() }

    func moved(to t: Double, follow: Bool) {
        if follow {
            let px = x(t)
            if px > bounds.width - 40 || px < Self.headerW { origin.x = CGFloat(t) * pps - laneW * 0.08; clampOrigin(); needsDisplay = true }
        }
        placePlayhead()
    }
    private func placePlayhead() {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        clipper.frame = CGRect(x: Self.headerW, y: 0, width: laneW, height: bounds.height)
        let px = (x(session.playhead) - Self.headerW).rounded(.toNearestOrAwayFromZero)
        playhead.frame = CGRect(x: px, y: 0, width: 1.5, height: bounds.height)
        // The layer tree is flipped with the view, so the knob hangs from the ruler.
        knob.position = CGPoint(x: px + 0.75, y: layer?.isGeometryFlipped == true || layer?.contentsAreFlipped() == true ? 8 : bounds.height - 8)
        if layer?.isGeometryFlipped != true, layer?.contentsAreFlipped() != true { knob.transform = CATransform3DMakeScale(1, -1, 1) }
        CATransaction.commit()
    }

    // MARK: Drawing

    override func draw(_ dirty: NSRect) {
        let t0 = CACurrentMediaTime(); defer { lastDraw = CACurrentMediaTime() - t0 }
        guard let g = NSGraphicsContext.current?.cgContext else { return }
        let p = shown, rows = rows(p), sel = previewSelection ?? session.selection
        g.setFillColor(Theme.NS.window.cgColor); g.fill(bounds)
        g.saveGState(); g.clip(to: CGRect(x: Self.headerW, y: Self.rulerH, width: laneW, height: bounds.height))
        for r in rows {
            g.setFillColor(Theme.NS.row.cgColor); g.fill(CGRect(x: Self.headerW, y: r.y, width: laneW, height: r.h))
            if let d = dropAt, d.row == r.track { g.setFillColor(NSColor.white.withAlphaComponent(0.05).cgColor); g.fill(CGRect(x: Self.headerW, y: r.y, width: laneW, height: r.h)) }
        }
        let t1 = time(Self.headerW), t2 = time(bounds.width)
        for r in rows {
            let t = p.tracks[r.track]
            var lo = 0, hi = t.clips.count
            while lo < hi { let m = (lo + hi) / 2; if t.clips[m].end < t1 { lo = m + 1 } else { hi = m } }
            for c in t.clips[lo...].prefix(while: { $0.start <= t2 }) { draw(c, t, r, p, sel.contains(c.id), g) }
            for c in t.clips[lo...].prefix(while: { $0.start <= t2 }) { if let tr = c.transitionIn { draw(tr, c, r, g) } }
            if t.hidden || (t.kind == .audio && t.muted) { g.setFillColor(Theme.NS.window.withAlphaComponent(0.55).cgColor); g.fill(CGRect(x: Self.headerW, y: r.y, width: laneW, height: r.h)) }
            if t.locked { hatch(CGRect(x: Self.headerW, y: r.y, width: laneW, height: r.h), g) }
        }
        if p.allClips.isEmpty { label("Drag media here, or press + on a file in the library", CGPoint(x: Self.headerW + laneW / 2, y: (rows.first?.y ?? 60) + 20), 12, .init(white: 1, alpha: 0.4), center: true) }
        if let rg = session.range {
            g.setFillColor(NSColor.black.withAlphaComponent(0.35).cgColor)
            g.fill(CGRect(x: Self.headerW, y: 0, width: max(0, x(rg.start) - Self.headerW), height: bounds.height)); g.fill(CGRect(x: x(rg.end), y: 0, width: max(0, bounds.width - x(rg.end)), height: bounds.height))
        }
        for m in p.markers where m.time >= t1 && m.time <= t2 { g.setFillColor(m.color.cgColor.copy(alpha: 0.35)!); g.fill(CGRect(x: x(m.time), y: Self.rulerH, width: 1, height: bounds.height)) }
        if let s = snapLine { g.setFillColor(NSColor.systemYellow.cgColor); g.fill(CGRect(x: x(s) - 0.5, y: Self.rulerH, width: 1, height: bounds.height)) }
        if let d = dropAt { g.setFillColor(Theme.NS.accent.cgColor); g.fill(CGRect(x: x(d.time) - 1, y: Self.rulerH, width: 2, height: bounds.height)) }
        if let m = marquee { g.setFillColor(NSColor.white.withAlphaComponent(0.08).cgColor); g.fill(m); g.setStrokeColor(NSColor.white.withAlphaComponent(0.5).cgColor); g.stroke(m.insetBy(dx: 0.5, dy: 0.5)) }
        g.restoreGState()
        drawRuler(p, g); drawHeaders(p, rows, g)
        if let h = hint {
            let s = NSAttributedString(string: h.text, attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium), .foregroundColor: NSColor.white]), z = s.size()
            let r = CGRect(x: min(h.at.x + 12, bounds.width - z.width - 18), y: max(Self.rulerH + 2, h.at.y - 28), width: z.width + 12, height: z.height + 6)
            g.setFillColor(NSColor.black.withAlphaComponent(0.85).cgColor); g.addPath(CGPath(roundedRect: r, cornerWidth: 5, cornerHeight: 5, transform: nil)); g.fillPath()
            s.draw(at: CGPoint(x: r.minX + 6, y: r.minY + 3))
        }
    }

    private func label(_ s: String, _ at: CGPoint, _ size: CGFloat, _ color: NSColor, weight: NSFont.Weight = .regular, width: CGFloat = 0, center: Bool = false) {
        let para = NSMutableParagraphStyle(); para.lineBreakMode = .byTruncatingTail
        let a = NSAttributedString(string: s, attributes: [.font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color, .paragraphStyle: para])
        if center { let z = a.size(); a.draw(at: CGPoint(x: at.x - z.width / 2, y: at.y)) } else if width > 0 { a.draw(with: CGRect(x: at.x, y: at.y, width: width, height: size * 1.4), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine]) } else { a.draw(at: at) }
    }
    private func hatch(_ r: CGRect, _ g: CGContext) {
        g.saveGState(); g.clip(to: r); g.setStrokeColor(NSColor.white.withAlphaComponent(0.05).cgColor); g.setLineWidth(3)
        var a = r.minX - r.height; while a < r.maxX { g.move(to: CGPoint(x: a, y: r.maxY)); g.addLine(to: CGPoint(x: a + r.height, y: r.minY)); a += 10 }
        g.strokePath(); g.restoreGState()
    }
    private func image(_ i: CGImage, _ r: CGRect, _ g: CGContext) {
        g.saveGState(); g.translateBy(x: r.minX, y: r.maxY); g.scaleBy(x: 1, y: -1); g.draw(i, in: CGRect(origin: .zero, size: r.size)); g.restoreGState()
    }

    private func draw(_ c: Clip, _ t: Track, _ row: Row, _ p: Project, _ selected: Bool, _ g: CGContext) {
        let r = rect(c, row), vis = r.intersection(CGRect(x: Self.headerW, y: row.y, width: laneW, height: row.h))
        guard !vis.isNull, vis.width > 0 else { return }
        let path = CGPath(roundedRect: r, cornerWidth: min(5, r.width / 2), cornerHeight: min(5, r.height / 2), transform: nil), a = p.asset(c.assetID)
        g.saveGState(); g.addPath(path); g.clip()
        if !c.enabled { g.setAlpha(0.35) }
        let fill: NSColor = t.kind == .audio ? Theme.NS.audio : { switch c.content { case .media: return Theme.NS.video; case .text(let t): return t.isCaption ? Theme.NS.caption : Theme.NS.title; case .solid: return Theme.NS.solid; case .adjustment: return Theme.NS.adjust } }()
        g.setFillColor(fill.cgColor); g.fill(vis)
        let bar: CGFloat = r.height > 34 ? 15 : 0
        if t.kind == .audio { if let a { wave(c, a, CGRect(x: r.minX, y: r.minY + bar, width: r.width, height: r.height - bar), vis, g) } }
        else if let a { strip(c, a, CGRect(x: r.minX, y: r.minY + bar, width: r.width, height: r.height - bar), vis, g) }
        else if case .solid(let s) = c.content { g.setFillColor(s.color.cgColor); g.fill(CGRect(x: r.minX + 5, y: r.midY - 7, width: 14, height: 14)) }
        if let a, !a.exists { g.setFillColor(NSColor.systemRed.withAlphaComponent(0.45).cgColor); g.fill(vis) }
        if r.width > 26 {
            var name = c.text?.text.replacingOccurrences(of: "\n", with: " ") ?? a?.name ?? c.name
            if c.speed != 1 { name = String(format: "%g× ", (c.speed * 100).rounded() / 100) + name }
            if c.reversed { name = "◀ " + name }; if c.freeze { name = "❄︎ " + name }; if c.muted { name = "🔇 " + name }
            if let a, !a.exists { name = "Missing: " + name }
            let lx = max(r.minX, Self.headerW) + (({ if case .solid = c.content { return true }; return false })() ? 24 : selected && !t.locked && r.width > 40 ? 13 : 6), w = r.maxX - lx - 4
            if w > 14 { label(name, CGPoint(x: lx, y: bar > 0 ? r.minY + 1 : r.midY - 7), 10, NSColor.white.withAlphaComponent(0.9), weight: .medium, width: w) }
        }
        // Fades and level.
        let fi = CGFloat(t.kind == .audio ? c.fadeIn : c.videoFadeIn) * pps, fo = CGFloat(t.kind == .audio ? c.fadeOut : c.videoFadeOut) * pps
        g.setFillColor(NSColor.black.withAlphaComponent(0.45).cgColor)
        if fi > 1 { g.move(to: r.origin); g.addLine(to: CGPoint(x: r.minX + fi, y: r.minY)); g.addLine(to: CGPoint(x: r.minX, y: r.maxY)); g.fillPath() }
        if fo > 1 { g.move(to: CGPoint(x: r.maxX, y: r.minY)); g.addLine(to: CGPoint(x: r.maxX - fo, y: r.minY)); g.addLine(to: CGPoint(x: r.maxX, y: r.maxY)); g.fillPath() }
        if t.kind == .audio, r.width > 18 {
            g.setStrokeColor(NSColor.white.withAlphaComponent(selected ? 0.85 : 0.35).cgColor); g.setLineWidth(1)
            if let keys = c.keyframes["volume"], keys.count > 1 {
                for (i, k) in keys.enumerated() { let q = CGPoint(x: r.minX + CGFloat(k.time) * pps, y: volumeY(k.value, r)); if i == 0 { g.move(to: q) } else { g.addLine(to: q) } }
                g.strokePath()
            } else { let y = volumeY(c.keyframes["volume"]?.first?.value ?? c.volume, r); g.move(to: CGPoint(x: vis.minX, y: y)); g.addLine(to: CGPoint(x: vis.maxX, y: y)); g.strokePath() }
        }
        if selected {
            let keys = Set(c.keyframes.values.flatMap { $0.map { ($0.time * 100).rounded() / 100 } })
            if t.kind == .video, keys.count < 200 { g.setFillColor(Theme.NS.accent.cgColor); for k in keys { let q = CGPoint(x: r.minX + CGFloat(k) * pps, y: r.maxY - 6); g.move(to: CGPoint(x: q.x, y: q.y - 3.5)); g.addLine(to: CGPoint(x: q.x + 3.5, y: q.y)); g.addLine(to: CGPoint(x: q.x, y: q.y + 3.5)); g.addLine(to: CGPoint(x: q.x - 3.5, y: q.y)); g.closePath() }; g.fillPath() }
            if r.width > 40, !t.locked { g.setFillColor(NSColor.white.cgColor); for hx in [r.minX + max(6, fi), r.maxX - max(6, fo)] { g.fillEllipse(in: CGRect(x: hx - 3, y: r.minY + 4, width: 6, height: 6)) } }
        }
        g.restoreGState()
        g.addPath(CGPath(roundedRect: r.insetBy(dx: selected ? 1 : 0.5, dy: selected ? 1 : 0.5), cornerWidth: min(4.5, r.width / 2 - 1).clamped(0, 4.5), cornerHeight: 4.5, transform: nil))
        g.setStrokeColor((selected ? Theme.NS.accent : NSColor.black.withAlphaComponent(0.4)).cgColor); g.setLineWidth(selected ? 2 : 1); g.strokePath()
    }
    private func volumeY(_ v: Double, _ r: CGRect) -> CGFloat { r.maxY - 3 - (r.height - 20) * CGFloat((v / 2).clamped(0, 1).squareRoot()) }
    private func volume(_ y: CGFloat, _ r: CGRect) -> Double { let k = Double(((r.maxY - 3 - y) / (r.height - 20)).clamped(0, 1)), v = k * k * 2; return abs(v - 1) < 0.07 ? 1 : v }

    private func strip(_ c: Clip, _ a: MediaAsset, _ r: CGRect, _ vis: CGRect, _ g: CGContext) {
        guard a.width > 0, a.height > 0 else { return }
        let w = max(12, r.height * CGFloat(a.width) / CGFloat(a.height))
        var i = max(0, ((vis.minX - r.minX) / w).rounded(.down))
        while r.minX + i * w < vis.maxX {
            let tile = CGRect(x: r.minX + i * w, y: r.minY, width: w, height: r.height)
            let t = c.sourceTime(at: c.start + Double((i + 0.5) * w / pps).clamped(0, c.duration))
            if let img = Thumbnails.shared.image(a, at: t.clamped(0, max(0, a.duration)), ready: { [weak self] in MainActor.assumeIsolated { self?.needsDisplay = true } }) { image(img, tile, g) }
            i += 1
        }
    }
    private func wave(_ c: Clip, _ a: MediaAsset, _ r: CGRect, _ vis: CGRect, _ g: CGContext) {
        guard let w = waves[a.path] else {
            if waveJobs.insert(a.path).inserted { let url = a.url, path = a.path; Task { [weak self] in if let w = try? await AudioAnalysis.waveform(url) { self?.waves[path] = w; self?.needsDisplay = true } } }
            return
        }
        g.setFillColor(Theme.NS.wave.withAlphaComponent(c.muted ? 0.3 : 0.9).cgColor)
        let per = c.speed / Double(pps) * Waveform.rate, n = w.peaks.count
        var px = vis.minX.rounded(.down)
        var bars: [CGRect] = []
        while px < vis.maxX {
            let local = Double((px - r.minX) / pps), s = c.sourceTime(at: c.start + local.clamped(0, c.duration)) * Waveform.rate
            let i = Int(s).clamped(0, max(0, n - 1)), j = min(n, max(i + 1, Int(s + max(1, per))))
            if i < j {
                var m: Float = 0; for q in i..<j { m = max(m, w.peaks[q]) }
                let h = max(1, pow(CGFloat(min(1, m * Float(c.value(.volume, at: local, base: c.volume)))), 0.7) * (r.height - 4))
                bars.append(CGRect(x: px, y: r.maxY - 2 - h, width: 1, height: h))
            }
            px += 1
        }
        g.fill(bars)
    }
    private func transitionRect(_ tr: Transition, _ c: Clip, _ r: Row) -> CGRect { let w = max(14, CGFloat(tr.duration) * pps); return CGRect(x: x(c.start) - w / 2, y: r.y + r.h / 2 - 9, width: w, height: 18) }
    private func draw(_ tr: Transition, _ c: Clip, _ r: Row, _ g: CGContext) {
        let q = transitionRect(tr, c, r)
        g.setFillColor(NSColor(white: 0.93, alpha: 0.95).cgColor); g.addPath(CGPath(roundedRect: q, cornerWidth: 4, cornerHeight: 4, transform: nil)); g.fillPath()
        g.setFillColor(NSColor(white: 0.15, alpha: 1).cgColor)
        g.move(to: CGPoint(x: q.midX - 5, y: q.midY - 4)); g.addLine(to: CGPoint(x: q.midX, y: q.midY)); g.addLine(to: CGPoint(x: q.midX - 5, y: q.midY + 4)); g.closePath()
        g.move(to: CGPoint(x: q.midX + 5, y: q.midY - 4)); g.addLine(to: CGPoint(x: q.midX, y: q.midY)); g.addLine(to: CGPoint(x: q.midX + 5, y: q.midY + 4)); g.closePath(); g.fillPath()
    }

    private func drawRuler(_ p: Project, _ g: CGContext) {
        g.setFillColor(Theme.NS.panel.cgColor); g.fill(CGRect(x: 0, y: 0, width: bounds.width, height: Self.rulerH))
        g.saveGState(); g.clip(to: CGRect(x: Self.headerW, y: 0, width: laneW, height: Self.rulerH))
        if let rg = session.range { g.setFillColor(Theme.NS.accent.withAlphaComponent(0.22).cgColor); g.fill(CGRect(x: x(rg.start), y: 0, width: x(rg.end) - x(rg.start), height: Self.rulerH)); g.setFillColor(Theme.NS.accent.cgColor); g.fill(CGRect(x: x(rg.start), y: 0, width: 2, height: Self.rulerH)); g.fill(CGRect(x: x(rg.end) - 2, y: 0, width: 2, height: Self.rulerH)) }
        let f = p.frame, steps = [f, 2 * f, 5 * f, 10 * f, 0.5, 1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 1800, 3600].filter { $0 >= f * 0.99 }.sorted()
        let step = steps.first { CGFloat($0) * pps >= 78 } ?? 3600, minor = CGFloat(step / 5) * pps >= 7 ? step / 5 : step / 2
        var i = max(0, (time(Self.headerW) / minor).rounded(.down))
        g.setFillColor(NSColor.white.withAlphaComponent(0.22).cgColor)
        while x(i * minor) < bounds.width { g.fill(CGRect(x: x(i * minor), y: Self.rulerH - 5, width: 1, height: 5)); i += 1 }
        i = max(0, (time(Self.headerW) / step).rounded(.down))
        while x(i * step) < bounds.width {
            let t = i * step
            g.setFillColor(NSColor.white.withAlphaComponent(0.4).cgColor); g.fill(CGRect(x: x(t), y: Self.rulerH - 10, width: 1, height: 10))
            label(step < 0.99 ? formatTime(t, fps: p.settings.fps) : formatClock(t), CGPoint(x: x(t) + 4, y: 5), 9.5, NSColor.white.withAlphaComponent(0.55)); i += 1
        }
        for m in p.markers {
            let mx = x(m.time); guard mx > Self.headerW - 8, mx < bounds.width + 60 else { continue }
            g.setFillColor(m.color.cgColor); g.move(to: CGPoint(x: mx - 4.5, y: 12)); g.addLine(to: CGPoint(x: mx + 4.5, y: 12)); g.addLine(to: CGPoint(x: mx + 4.5, y: 19)); g.addLine(to: CGPoint(x: mx, y: 24)); g.addLine(to: CGPoint(x: mx - 4.5, y: 19)); g.closePath(); g.fillPath()
            if m.id == model.selectedMarker { g.setStrokeColor(.white); g.setLineWidth(1.5); g.stroke(CGRect(x: mx - 5.5, y: 11, width: 11, height: 10)) }
            if !m.label.isEmpty { label(m.label, CGPoint(x: mx + 7, y: 13), 9, NSColor.white.withAlphaComponent(0.8)) }
        }
        g.restoreGState()
        g.setFillColor(Theme.NS.line.cgColor); g.fill(CGRect(x: 0, y: Self.rulerH - 1, width: bounds.width, height: 1))
    }

    private static let icons = Locked<[String: CGImage]>([:])
    private func icon(_ name: String, _ on: Bool, _ at: CGPoint, _ tint: NSColor, _ g: CGContext) {
        let key = "\(name)\(tint.hashValue)"
        let img = Self.icons.with { d -> CGImage? in
            if let i = d[key] { return i }
            guard let s = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 11, weight: .medium).applying(.init(paletteColors: [tint]))) else { return nil }
            let i = s.cgImage(forProposedRect: nil, context: nil, hints: [.ctm: AffineTransform(scale: 2)]); d[key] = i
            return i
        }
        guard let img else { return }
        let h: CGFloat = 12, w = h * CGFloat(img.width) / CGFloat(img.height)
        image(img, CGRect(x: at.x - w / 2, y: at.y - h / 2, width: w, height: h), g)
    }
    private enum HeaderIcon: Int { case view, solo, sync, lock }
    private func headerIcons(_ t: Track) -> [(HeaderIcon, String, Bool)] {
        let sync = (HeaderIcon.sync, t.syncLock ? "link" : "link.badge.plus", !t.syncLock), lock = (HeaderIcon.lock, t.locked ? "lock.fill" : "lock.open", t.locked)
        return t.kind == .video ? [(.view, t.hidden ? "eye.slash" : "eye", t.hidden), sync, lock] : [(.view, t.muted ? "speaker.slash.fill" : "speaker.wave.2", t.muted), (.solo, "headphones", t.solo), sync, lock]
    }
    private func drawHeaders(_ p: Project, _ rows: [Row], _ g: CGContext) {
        g.saveGState(); g.clip(to: CGRect(x: 0, y: Self.rulerH, width: Self.headerW, height: bounds.height))
        g.setFillColor(Theme.NS.panel.cgColor); g.fill(CGRect(x: 0, y: Self.rulerH, width: Self.headerW, height: bounds.height))
        for r in rows {
            let t = p.tracks[r.track], icons = headerIcons(t)
            g.setFillColor(Theme.NS.raised.withAlphaComponent(0.55).cgColor); g.fill(CGRect(x: 0, y: r.y, width: Self.headerW - 3, height: r.h))
            g.setFillColor((t.kind == .video ? Theme.NS.videoTop : Theme.NS.wave).cgColor); g.fill(CGRect(x: 0, y: r.y, width: 2.5, height: r.h))
            label(t.name, CGPoint(x: 11, y: r.y + r.h / 2 - 7), 11, NSColor.white.withAlphaComponent(0.85), weight: .medium, width: Self.headerW - 22 - CGFloat(icons.count) * 19)
            for (i, ic) in icons.enumerated() { icon(ic.1, ic.2, CGPoint(x: Self.headerW - 15 - CGFloat(icons.count - 1 - i) * 19, y: r.y + r.h / 2), ic.2 ? Theme.NS.accent : NSColor(white: 1, alpha: 0.5), g) }
        }
        g.restoreGState()
        g.setFillColor(Theme.NS.line.cgColor); g.fill(CGRect(x: Self.headerW - 1, y: 0, width: 1, height: bounds.height))
    }

    // MARK: Hit testing

    private func hit(_ q: CGPoint) -> (clip: Clip, part: Part, row: Row)? {
        let p = session.project
        for r in rows(p) where q.y >= r.y && q.y < r.y + r.h {
            let t = p.tracks[r.track]
            for c in t.clips { if let tr = c.transitionIn, transitionRect(tr, c, r).insetBy(dx: 0, dy: -2).contains(q) { return (c, .transition, r) } }
            let near = t.clips.filter { rect($0, r).insetBy(dx: -4, dy: 0).contains(q) }
            guard let c = near.first(where: { rect($0, r).contains(q) }) ?? near.first else { return nil }
            let b = rect(c, r), zone = min(8, b.width / 3)
            if session.selection.contains(c.id), b.width > 40 {
                let fi = CGFloat(t.kind == .audio ? c.fadeIn : c.videoFadeIn) * pps, fo = CGFloat(t.kind == .audio ? c.fadeOut : c.videoFadeOut) * pps
                if abs(q.x - (b.minX + max(6, fi))) < 6, abs(q.y - (b.minY + 7)) < 7 { return (c, .fadeIn, r) }
                if abs(q.x - (b.maxX - max(6, fo))) < 6, abs(q.y - (b.minY + 7)) < 7 { return (c, .fadeOut, r) }
            }
            if q.x < b.minX + zone { return (c, .left, r) }
            if q.x > b.maxX - zone { return (c, .right, r) }
            if t.kind == .audio, session.selection.contains(c.id), c.keyframes["volume"] == nil, abs(q.y - volumeY(c.volume, b)) < 4 { return (c, .volume, r) }
            return (c, .body, r)
        }
        return nil
    }
    private func rowAt(_ y: CGFloat) -> Row? { rows(session.project).first { y >= $0.y - 2 && y < $0.y + $0.h + 2 } }

    /// Moves a proposed time onto a nearby edge, marker or the playhead.
    private func snap(_ edges: [Double], excluding ids: Set<String>, playhead: Bool = true) -> Double {
        snapLine = nil
        guard model.snapping, !NSEvent.modifierFlags.contains(.control) else { return 0 }
        var pts = session.project.snapPoints(excluding: ids); if playhead { pts.append(session.playhead) }
        var best = (Double(8 / pps), 0.0, nil as Double?)
        for e in edges { for q in pts where abs(q - e) < best.0 { best = (abs(q - e), q - e, q) } }
        snapLine = best.2
        return best.1
    }

    override func mouseMoved(with e: NSEvent) { cursor(convert(e.locationInWindow, from: nil)) }
    override func cursorUpdate(with e: NSEvent) { cursor(convert(e.locationInWindow, from: nil)) }
    private func cursor(_ q: CGPoint) {
        guard q.x > Self.headerW, q.y > Self.rulerH else { return NSCursor.arrow.set() }
        if model.tool == .razor { return (hit(q) == nil ? NSCursor.arrow : NSCursor.iBeam).set() }
        switch hit(q)?.part { case .left, .right, .transition: NSCursor.resizeLeftRight.set(); case .volume: NSCursor.resizeUpDown.set(); case .fadeIn, .fadeOut: NSCursor.pointingHand.set(); default: NSCursor.arrow.set() }
    }

    // MARK: Mouse

    override func mouseDown(with e: NSEvent) {
        window?.makeFirstResponder(self)
        let q = convert(e.locationInWindow, from: nil), p = session.project
        if q.x < Self.headerW { return header(q, e) }
        if q.y < Self.rulerH {
            if let r = session.range, abs(q.x - x(r.start)) < 5 || abs(q.x - x(r.end)) < 5 { drag = .range(start: abs(q.x - x(r.start)) < 5); return }
            if let m = p.markers.first(where: { abs(x($0.time) - q.x) < 6 }), q.y > 9 {
                model.selectedMarker = m.id; session.selection = []
                if e.clickCount == 2 { rename("Marker name", m.label) { v in self.session.edit("Marker") { p in if let i = p.markers.firstIndex(where: { $0.id == m.id }) { p.markers[i].label = v } } } } else { drag = .marker(m.id) }
                return refresh()
            }
            model.selectedMarker = nil; drag = .scrub; model.engine.pause(); return model.engine.seek(to: time(q.x))
        }
        model.selectedMarker = nil
        guard let h = hit(q) else {
            if !e.modifierFlags.contains(.shift), !e.modifierFlags.contains(.command) { session.selection = [] }
            drag = .marquee(q, session.selection); return
        }
        if h.part == .transition { session.selection = [h.clip.id]; model.inspectorTab = .video; drag = .transition(h.clip.id); return }
        if model.tool == .razor {
            let t = time(q.x) + snap([time(q.x)], excluding: []); snapLine = nil
            model.attempt { try session.edit("Split") { _ = try $0.split(h.clip.id, at: t) } }; return
        }
        let group = Set(e.modifierFlags.contains(.option) ? [h.clip.id] : p.linked(h.clip.id))
        if e.modifierFlags.contains(.shift) || e.modifierFlags.contains(.command) { if session.selection.contains(h.clip.id) { session.selection.subtract(group) } else { session.selection.formUnion(group) } }
        else if !session.selection.contains(h.clip.id) { session.selection = group }
        if e.clickCount == 2, h.clip.text != nil { model.inspectorTab = .text; model.focusText += 1; return }
        guard !p.tracks[h.row.track].locked else { return }
        if e.modifierFlags.isSuperset(of: [.option, .command]), h.clip.assetID != nil { session.selection = Set(p.linked(h.clip.id)); drag = .slip(id: h.clip.id, from: q.x); return }
        switch h.part {
        case .left: drag = .trim(id: h.clip.id, edge: .start)
        case .right: drag = .trim(id: h.clip.id, edge: .end)
        case .fadeIn: drag = .fade(id: h.clip.id, out: false)
        case .fadeOut: drag = .fade(id: h.clip.id, out: true)
        case .volume: drag = .volume(id: h.clip.id)
        default: drag = .pending(id: h.clip.id, at: q, grab: time(q.x) - h.clip.start, copy: e.modifierFlags.contains(.option))
        }
    }

    override func mouseDragged(with e: NSEvent) {
        let q = convert(e.locationInWindow, from: nil), p = session.project
        autoscroll(q)
        switch drag {
        case .none, .pan: break
        case .scrub: let t = time(q.x); model.engine.seek(to: t + snap([t], excluding: [], playhead: false))
        case .range(let start):
            guard let r = session.range else { break }
            let t = p.snap(time(q.x) + snap([time(q.x)], excluding: [])).clamped(0, p.duration)
            session.range = start ? TimeSpan(min(t, r.end - p.frame), r.end) : TimeSpan(r.start, max(t, r.start + p.frame))
        case .marker(let id): let t = p.snap(max(0, time(q.x))); session.edit("Move marker", coalesce: id) { p in if let i = p.markers.firstIndex(where: { $0.id == id }) { p.markers[i].time = t } }
        case .pending(let id, let at, let grab, let copy): if hypot(q.x - at.x, q.y - at.y) > 4 { drag = .move(id: id, at: at, grab: grab, copy: copy); mouseDragged(with: e) }
        case .move(let id, _, let grab, let copy): move(id, q, grab, copy)
        case .slip(let id, let from):
            guard let c = p.clip(id) else { break }
            // The picture follows the pointer: dragging right shows earlier footage.
            var n = p; try? n.slip(id, by: Double((from - q.x) / pps) * c.speed * (c.reversed ? -1 : 1)); preview = n
            if let d = n.clip(id) { hint = (String(format: "Slip %+.2fs", d.sourceIn - c.sourceIn), q) }
        case .trim(let id, let edge):
            guard let c = p.clip(id) else { break }
            var t = time(q.x)
            t += snap([t], excluding: Set(p.linked(id)))
            var n = p
            try? n.trim(id, edge, to: t, ripple: ripples(id, e))
            preview = n
            if let d = n.clip(id) { let delta = d.duration - c.duration; hint = (formatTime(d.duration, fps: p.settings.fps) + String(format: "  %@%.2fs", delta < 0 ? "−" : "+", abs(delta)), q) }
        case .fade(let id, let out):
            guard let l = p.locate(id) else { break }
            let c = p.tracks[l.track].clips[l.clip], audio = p.tracks[l.track].kind == .audio
            var v = (out ? c.end - time(q.x) : time(q.x) - c.start).clamped(0, c.duration); if v < Double(7 / pps) { v = 0 }
            session.edit("Fade", coalesce: "fade\(id)\(out)") { $0.update([id]) { c in if audio { if out { c.fadeOut = v } else { c.fadeIn = v } } else { if out { c.videoFadeOut = v } else { c.videoFadeIn = v } } } }
            hint = (String(format: "Fade %.2fs", v), q)
        case .volume(let id):
            guard let l = p.locate(id), let r = rows(p).first(where: { $0.track == l.track }) else { break }
            let v = volume(q.y, rect(p.tracks[l.track].clips[l.clip], r))
            session.edit("Volume", coalesce: "vol\(id)") { $0.update([id]) { $0.volume = v } }
            hint = (v < 0.001 ? "Silent" : String(format: "%+.1f dB", 20 * log10(v)), q)
        case .transition(let id):
            guard let c = p.clip(id), let tr = c.transitionIn else { break }
            let d = p.snap(abs(time(q.x) - c.start) * 2).clamped(p.frame * 2, min(5, c.duration))
            session.edit("Transition length", coalesce: "tr\(id)") { $0.update([id]) { $0.transitionIn = Transition(tr.kind, d) } }
            hint = (String(format: "%.2fs", d), q)
        case .marquee(let from, let base):
            let r = CGRect(x: min(from.x, q.x), y: min(from.y, q.y), width: abs(q.x - from.x), height: abs(q.y - from.y))
            marquee = r
            var s = base; for row in rows(p) { for c in p.tracks[row.track].clips where rect(c, row).intersects(r) { s.formUnion(p.linked(c.id)) } }
            session.selection = s
        }
        refresh()
    }
    private func ripples(_ id: String, _ e: NSEvent) -> Bool { model.isMagnetic(id) != e.modifierFlags.contains(.command) }

    private func move(_ id: String, _ q: CGPoint, _ grab: Double, _ copy: Bool) {
        let p = session.project
        guard let l = p.locate(id), let c = p.clip(id) else { return }
        let kind = p.tracks[l.track].kind, all = p.withLinked(session.selection.contains(id) ? session.selection.sorted() : [id])
        let ids = [id] + session.selection.filter { $0 != id }.sorted()
        let same = p.tracks.indices.filter { p.tracks[$0].kind == kind }, rs = rows(p)
        var dest = l.track, fresh = false
        if let r = rowAt(q.y), p.tracks[r.track].kind == kind { dest = r.track }
        else if kind == .video, let top = rs.first, q.y < top.y { dest = same.last!; fresh = true }
        else if kind == .audio, let low = rs.last, q.y > low.y + low.h { dest = same.last!; fresh = true }
        let delta = same.firstIndex(of: dest)! - same.firstIndex(of: l.track)!
        let start = time(q.x) - grab
        let edges = all.compactMap { p.clip($0) }.flatMap { [$0.start - c.start + start, $0.end - c.start + start] }
        var n = p, sel = Set(all)
        do {
            if copy {
                let made = try n.duplicate(ids); sel = Set(made)
                guard let first = made.first(where: { m in n.clip(m).map { x in x.assetID == c.assetID && x.name == c.name && abs(x.sourceIn - c.sourceIn) < 1e-6 && n.locate(m)!.track == l.track } ?? false }) ?? made.first, let d = n.clip(first) else { return }
                try n.move(made, by: start + snap(edges, excluding: []) - d.start, trackDelta: fresh ? 0 : delta)
            } else if !fresh, model.isMagnetic(id), delta == 0, !NSEvent.modifierFlags.contains(.command) {
                // Reordering on the main track: aim with the pointer and land on the nearest cut.
                let t = p.insertionPoint(track: p.tracks[l.track].id, near: max(0, time(q.x)), excluding: Set(all))
                try n.rearrange(ids, to: t); snapLine = nil
            } else {
                let d = start + snap(edges, excluding: Set(all)) - c.start
                if fresh { let t = n.addTrack(kind); try n.move(ids, by: d, toTrack: t) } else { try n.move(ids, by: d, trackDelta: delta) }
            }
            preview = n; previewSelection = sel
            if let m = n.clip(sel.contains(id) ? id : sel.first ?? id) { hint = (formatTime(m.start, fps: p.settings.fps), q) }
        } catch { hint = (error.localizedDescription, q) }
    }

    override func mouseUp(with e: NSEvent) {
        let q = convert(e.locationInWindow, from: nil)
        if case .marquee(let from, _) = drag, hypot(q.x - from.x, q.y - from.y) < 4 { model.engine.seek(to: time(q.x)) }
        if case .pending(let id, _, _, _) = drag, e.modifierFlags.isDisjoint(with: [.shift, .command]), session.selection.contains(id), session.selection.count > session.project.linked(id).count { session.selection = Set(session.project.linked(id)) }
        if let n = preview, n != session.project {
            let sel = previewSelection, name: String = { switch drag { case .trim: "Trim"; case .slip: "Slip"; case .move(_, _, _, true): "Duplicate"; default: "Move" } }()
            session.edit(name) { $0 = n }
            if let sel { session.selection = sel.filter { n.clip($0) != nil } }
        }
        drag = .none; preview = nil; previewSelection = nil; hint = nil; marquee = nil; snapLine = nil
        refresh()
    }
    private func autoscroll(_ q: CGPoint) {
        let edge: CGFloat = 26, right = q.x - (bounds.width - edge), left = Self.headerW + edge - q.x
        if case .scrub = drag { if q.x < bounds.width, q.x > Self.headerW { return } }
        if right > 0 { origin.x += min(24, right) } else if left > 0, origin.x > 0 { origin.x -= min(24, left) } else { return }
        clampOrigin()
    }

    override func scrollWheel(with e: NSEvent) {
        if e.modifierFlags.contains(.option) || e.modifierFlags.contains(.command) { return setZoom(pps * exp(e.scrollingDeltaY * (e.hasPreciseScrollingDeltas ? 0.012 : 0.12)), around: convert(e.locationInWindow, from: nil).x) }
        let k: CGFloat = e.hasPreciseScrollingDeltas ? 1 : 12
        // A plain wheel has no sideways axis, so it scrolls through time when all tracks fit.
        let sideways = e.scrollingDeltaX == 0 && !e.hasPreciseScrollingDeltas && contentHeight <= bounds.height
        origin.x -= (sideways ? e.scrollingDeltaY : e.scrollingDeltaX) * k; if !sideways { origin.y -= e.scrollingDeltaY * k }
        clampOrigin(); refresh()
    }
    override func magnify(with e: NSEvent) { setZoom(pps * (1 + e.magnification), around: convert(e.locationInWindow, from: nil).x) }

    // MARK: Headers and menus

    private func header(_ q: CGPoint, _ e: NSEvent) {
        guard let r = rowAt(q.y) else { return }
        let t = session.project.tracks[r.track], icons = headerIcons(t), i = r.track
        let k = icons.count - 1 - Int(((Self.headerW - 6 - q.x) / 19).rounded(.down))
        guard icons.indices.contains(k) else { if e.clickCount == 2 { renameTrack(t) }; return }
        session.edit("Track") { p in
            switch icons[k].0 {
            case .view: if t.kind == .video { p.tracks[i].hidden.toggle() } else { p.tracks[i].muted.toggle() }
            case .solo: p.tracks[i].solo.toggle()
            case .sync: p.tracks[i].syncLock.toggle()
            case .lock: p.tracks[i].locked.toggle()
            }
        }
        if icons[k].0 == .sync { model.say(t.syncLock ? "“\(t.name)” now stays put when other tracks are cut" : "“\(t.name)” follows cuts on other tracks") }
    }
    private func renameTrack(_ t: Track) { rename("Track name", t.name) { v in self.session.edit("Rename track") { p in if let i = p.trackIndex(t.id), !v.isEmpty { p.tracks[i].name = v } } } }
    private func rename(_ title: String, _ value: String, _ done: @escaping (String) -> Void) {
        let a = NSAlert(); a.messageText = title; a.addButton(withTitle: "OK"); a.addButton(withTitle: "Cancel")
        let f = NSTextField(frame: CGRect(x: 0, y: 0, width: 240, height: 24)); f.stringValue = value; a.accessoryView = f; a.window.initialFirstResponder = f
        if a.runModal() == .alertFirstButtonReturn { done(f.stringValue) }
    }

    override func menu(for e: NSEvent) -> NSMenu? {
        let q = convert(e.locationInWindow, from: nil), m = NSMenu()
        func add(_ title: String, _ key: String = "", on: Bool? = nil, enabled: Bool = true, to menu: NSMenu? = nil, _ run: @escaping () -> Void) {
            let i = BlockItem(title, run); i.state = on == true ? .on : .off; i.isEnabled = enabled; if !key.isEmpty { i.title = title; i.toolTip = key }
            (menu ?? m).addItem(i)
        }
        m.autoenablesItems = false
        if q.x < Self.headerW {
            guard let r = rowAt(q.y) else { return nil }
            let t = session.project.tracks[r.track]
            add("Rename…") { self.renameTrack(t) }
            let vol = NSMenu()
            if t.kind == .audio { for db in [6, 3, 0, -3, -6, -12, -18] { let v = pow(10, Double(db) / 20); add(db == 0 ? "0 dB" : String(format: "%+d dB", db), on: abs(v - t.volume) < 0.02, to: vol) { self.session.edit("Track volume") { $0.tracks[r.track].volume = v } } }; let i = NSMenuItem(title: "Track volume", action: nil, keyEquivalent: ""); i.submenu = vol; m.addItem(i) }
            add("Close gaps") { self.model.attempt { try self.session.edit("Close gaps") { try $0.closeGaps(track: t.id) } } }
            m.addItem(.separator())
            add("Add video track") { self.session.edit("Add track") { $0.addTrack(.video) } }
            add("Add audio track") { self.session.edit("Add track") { $0.addTrack(.audio) } }
            add("Move up") { self.session.edit("Move track") { $0.moveTrack(t.id, by: t.kind == .video ? 1 : -1) } }
            add("Move down") { self.session.edit("Move track") { $0.moveTrack(t.id, by: t.kind == .video ? -1 : 1) } }
            m.addItem(.separator())
            add("Delete track") { self.model.attempt { try self.session.edit("Delete track") { try $0.removeTrack(t.id) } } }
            return m
        }
        guard let h = hit(q) else {
            add("Paste") { self.model.paste() }; add("Add marker") { self.model.engine.seek(to: self.time(q.x)); self.model.addMarker() }
            add("Clear in and out points", enabled: session.range != nil) { self.session.range = nil }
            return m
        }
        if !session.selection.contains(h.clip.id) { session.selection = Set(session.project.linked(h.clip.id)); refresh() }
        let c = h.clip, a = session.project.asset(c.assetID), video = session.project.tracks[h.row.track].kind == .video
        if c.transitionIn != nil { add("Remove transition") { self.session.edit("Remove transition") { $0.update([c.id]) { $0.transitionIn = nil } } }; m.addItem(.separator()) }
        add("Split at playhead") { self.model.split() }
        add("Delete") { self.model.delete() }
        add("Delete and close gap") { self.model.delete(ripple: true) }
        add("Delete and leave gap") { self.model.delete(ripple: false) }
        add("Duplicate") { self.model.duplicate() }
        add("Copy") { self.model.copy() }; add("Paste attributes") { self.model.pasteAttributes() }
        m.addItem(.separator())
        if a != nil, a?.kind != .image, !c.freeze {
            let s = NSMenu(); for v in [0.25, 0.5, 0.75, 1, 1.25, 1.5, 2, 4, 8] { add(String(format: "%g×", v), on: abs(c.speed - v) < 0.001, to: s) { self.model.setSpeed(v) } }
            let i = NSMenuItem(title: "Speed", action: nil, keyEquivalent: ""); i.submenu = s; m.addItem(i)
            add("Reverse", on: c.reversed) { self.model.reverse() }
            if video { add("Freeze frame at playhead") { self.model.freeze() } }
        }
        add(c.enabled ? "Disable" : "Enable") { self.model.toggleEnabled() }
        add(c.linkID == nil ? "Link" : "Unlink sound and picture", enabled: c.linkID != nil || session.selection.count > 1) { self.model.linkToggle() }
        m.addItem(.separator())
        if video, a?.kind == .video { add("Split at scene changes") { self.model.detectScenes() }; add("Stabilise") { self.model.stabilise() }; add("Follow subject") { self.model.reframe() } }
        if !video { add("Lower under speech") { self.model.duck() }; add("Mark the beat") { self.model.beatMarkers() } }
        if let a { add("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([a.url]) } }
        return m
    }

    // MARK: Drops

    override func draggingEntered(_ s: any NSDraggingInfo) -> NSDragOperation { draggingUpdated(s) }
    override func draggingUpdated(_ s: any NSDraggingInfo) -> NSDragOperation {
        let q = convert(s.draggingLocation, from: nil), text = s.draggingPasteboard.string(forType: .string) ?? ""
        var t = max(0, time(max(q.x, Self.headerW)))
        if text.hasPrefix("reverie:transition:") { t = model.cutClip(near: t, track: rowAt(q.y).map { session.project.tracks[$0.track].id }).flatMap { session.project.clip($0)?.start } ?? t }
        else { t += snap([t], excluding: []); snapLine = nil }
        dropAt = (t, rowAt(q.y)?.track); refresh()
        return .copy
    }
    override func draggingExited(_ s: (any NSDraggingInfo)?) { dropAt = nil; refresh() }
    override func performDragOperation(_ s: any NSDraggingInfo) -> Bool {
        let d = dropAt, q = convert(s.draggingLocation, from: nil); dropAt = nil; refresh()
        guard let d else { return false }
        let p = session.project, track = d.row.map { p.tracks[$0] }, above = rows(p).first.map { q.y < $0.y } ?? false
        func place(_ a: MediaAsset, at t: Double) {
            let fits = track.map { ($0.kind == .audio) == (a.kind == .audio) } ?? false
            if above, a.kind != .audio, !p.allClips.isEmpty { model.attempt { session.selection = Set(try session.edit("Add \(a.name)") { p in try p.place(asset: a, at: t, track: p.addTrack(.video)) }) } }
            else { model.add(a, at: t, track: fits ? track!.id : nil) }
        }
        if let urls = s.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            model.importFiles(urls) { assets in var t = d.time; for a in assets { place(a, at: t); t += a.kind == .image ? 5 : a.duration } }
            return true
        }
        guard let text = s.draggingPasteboard.string(forType: .string), text.hasPrefix("reverie:") else { return false }
        let parts = text.split(separator: ":", maxSplits: 2).map(String.init)
        switch parts[1] {
        case "asset": if let a = p.asset(parts[2]) { place(a, at: d.time) }
        case "title": if let t = TitlePresets.find(parts[2]) { model.addTitle(t, at: d.time) }
        case "sound": if let x = SoundLibrary.find(parts[2]) { model.add(x, at: d.time) }
        case "transition": if let k = TransitionKind(rawValue: parts[2]) { model.addTransition(k, to: model.cutClip(near: d.time, track: track?.id)) }
        case "look": if let r = d.row, let c = p.tracks[r].clips.first(where: { d.time >= $0.start && d.time < $0.end }) { session.selection = [c.id]; model.apply(Looks.find(parts[2])) }
        default: return false
        }
        window?.makeFirstResponder(self)
        return true
    }

    override func accessibilityChildren() -> [Any]? {
        let p = session.project
        return rows(p).flatMap { r in p.tracks[r.track].clips.prefix(200).map { c in
            let e = NSAccessibilityElement(); let f = rect(c, r)
            e.setAccessibilityRole(.button); e.setAccessibilityParent(self)
            e.setAccessibilityLabel("\(p.tracks[r.track].name): \(c.text?.text ?? p.asset(c.assetID)?.name ?? c.name), \(formatClock(c.start)) to \(formatClock(c.end))")
            e.setAccessibilityFrameInParentSpace(CGRect(x: f.minX, y: bounds.height - f.maxY, width: f.width, height: f.height)); return e
        } }
    }
}

final class BlockItem: NSMenuItem {
    private let run: () -> Void
    init(_ title: String, key: String = "", mods: NSEvent.ModifierFlags = .command, _ run: @escaping () -> Void) { self.run = run; super.init(title: title, action: #selector(fire), keyEquivalent: key); keyEquivalentModifierMask = mods; target = self }
    required init(coder: NSCoder) { fatalError() }
    @objc private func fire() { run() }
}

struct TimelineView: View {
    let model: AppModel
    var body: some View {
        let s = model.session
        Host(model: model, project: s.project, selection: s.selection, range: s.range, zoom: model.zoom, fit: model.fitRequest, marker: model.selectedMarker, tool: model.tool)
    }
    private struct Host: NSViewRepresentable {
        let model: AppModel, project: Project, selection: Set<String>, range: TimeSpan?, zoom: Double, fit: Int, marker: String?, tool: AppModel.Tool
        final class Memory { var fit = -1 }
        func makeCoordinator() -> Memory { Memory() }
        func makeNSView(context: Context) -> TimelineCanvas {
            let v = TimelineCanvas(model: model); model.canvas = v
            model.engine.onTime = { [weak v, weak model] t in v?.moved(to: t, follow: model?.engine.isPlaying ?? false) }
            return v
        }
        func updateNSView(_ v: TimelineCanvas, context: Context) {
            if context.coordinator.fit != fit { context.coordinator.fit = fit; v.fit() }
            else if abs(Double(v.pps) - zoom) > 0.001 { v.setZoom(CGFloat(zoom)) }
            v.refresh()
        }
    }
}
