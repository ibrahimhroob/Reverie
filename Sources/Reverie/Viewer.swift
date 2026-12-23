import SwiftUI
import AppKit
import ReverieCore

/// The picture, plus handles for moving, scaling and rotating the selected clip directly on it.
final class ViewerCanvas: NSView {
    unowned let model: AppModel
    private let backdrop = CALayer(), overlay = CAShapeLayer(), knobs = CAShapeLayer(), guides = CAShapeLayer()
    private enum Grab { case none, move(CGPoint, Transform), scale(CGFloat, Double), rotate(Double, Double) }
    private var grab = Grab.none
    private var target: String?

    init(model: AppModel) {
        self.model = model
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.addSublayer(backdrop)
        layer?.addSublayer(model.engine.videoLayer)
        for l in [guides, overlay, knobs] { l.fillColor = nil; l.lineWidth = 1.5; l.zPosition = 5; layer?.addSublayer(l) }
        overlay.strokeColor = Theme.NS.accent.cgColor
        knobs.fillColor = NSColor.white.cgColor; knobs.strokeColor = Theme.NS.accent.cgColor
        guides.strokeColor = NSColor.systemYellow.cgColor; guides.lineWidth = 1
        setAccessibilityLabel("Preview"); setAccessibilityRole(.image)
    }
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private(set) var frameRect = CGRect.zero
    private var k: CGFloat { frameRect.width / CGFloat(max(1, model.project.settings.width)) }
    private func toView(_ p: CGPoint) -> CGPoint { CGPoint(x: frameRect.minX + p.x * k, y: frameRect.minY + p.y * k) }
    private func toCanvas(_ p: CGPoint) -> CGPoint { CGPoint(x: (p.x - frameRect.minX) / k, y: (p.y - frameRect.minY) / k) }

    override func layout() { super.layout(); refresh() }
    func refresh() {
        let s = model.project.settings, pad: CGFloat = model.cinema ? 0 : 14, box = bounds.insetBy(dx: pad, dy: pad)
        guard box.width > 4, box.height > 4 else { return }
        let z = min(box.width / CGFloat(s.width), box.height / CGFloat(s.height)), w = CGFloat(s.width) * z, h = CGFloat(s.height) * z
        frameRect = CGRect(x: bounds.midX - w / 2, y: bounds.midY - h / 2, width: w, height: h).integral
        model.engine.layout(frameRect)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        backdrop.frame = frameRect; backdrop.backgroundColor = s.background.cgColor
        for l in [overlay, knobs, guides] { l.frame = bounds }
        drawHandles()
        CATransaction.commit()
    }

    /// The selected picture clip under the playhead.
    private var active: Clip? {
        guard !model.engine.isPlaying, !model.cinema else { return nil }
        let t = model.session.playhead
        return model.selected.first { c in t >= c.start - 1e-6 && t < c.end + 1e-6 && (model.project.locate(c.id).map { model.project.tracks[$0.track].kind == .video } ?? false) }
    }
    private func corners(_ b: LayerBox) -> [CGPoint] {
        let a = b.rotation * .pi / 180
        return [(-1, -1), (1, -1), (1, 1), (-1, 1)].map { s in
            let dx = CGFloat(s.0) * b.size.width / 2, dy = CGFloat(s.1) * b.size.height / 2
            return toView(CGPoint(x: b.center.x + dx * cos(a) - dy * sin(a), y: b.center.y + dx * sin(a) + dy * cos(a)))
        }
    }
    private func rotor(_ c: [CGPoint]) -> CGPoint {
        let m = CGPoint(x: (c[0].x + c[1].x) / 2, y: (c[0].y + c[1].y) / 2), n = CGPoint(x: (c[2].x + c[3].x) / 2, y: (c[2].y + c[3].y) / 2), d = max(1, hypot(m.x - n.x, m.y - n.y))
        return CGPoint(x: m.x + (m.x - n.x) / d * 22, y: m.y + (m.y - n.y) / d * 22)
    }
    private func drawHandles() {
        guard let c = active, let b = model.project.box(of: c, at: model.session.playhead) else { overlay.path = nil; knobs.path = nil; return }
        let q = corners(b), line = CGMutablePath(), dots = CGMutablePath(), r = rotor(q)
        line.addLines(between: q); line.closeSubpath()
        line.move(to: CGPoint(x: (q[0].x + q[1].x) / 2, y: (q[0].y + q[1].y) / 2)); line.addLine(to: r)
        for p in q { dots.addRect(CGRect(x: p.x - 4, y: p.y - 4, width: 8, height: 8)) }
        dots.addEllipse(in: CGRect(x: r.x - 4.5, y: r.y - 4.5, width: 9, height: 9))
        overlay.path = line; knobs.path = dots
    }

    private func local(_ c: Clip) -> Double { model.session.playhead - c.start }
    /// Writes a value the way the inspector does: into a keyframe if the property is animated, else as the base value.
    private func set(_ c: inout Clip, _ p: AnimProperty, _ v: Double, _ path: WritableKeyPath<Clip, Double>, _ t: Double) {
        if c.keyframes[p.rawValue]?.isEmpty == false { c.setKey(p, at: t, v) } else { c[keyPath: path] = v }
    }

    override func mouseDown(with e: NSEvent) {
        window?.makeFirstResponder(self)
        let q = convert(e.locationInWindow, from: nil), t = model.session.playhead
        model.engine.pause()
        if let c = active, let b = model.project.box(of: c, at: t), !(model.project.locate(c.id).map { model.project.tracks[$0.track].locked } ?? true) {
            let pts = corners(b), center = toView(b.center), r = rotor(pts), l = local(c)
            func near(_ p: CGPoint) -> Bool { hypot(p.x - q.x, p.y - q.y) < 10 }
            target = c.id
            if near(r) { grab = .rotate(atan2(q.y - center.y, q.x - center.x), c.value(.rotation, at: l, base: c.transform.rotation)); return }
            if pts.contains(where: near) { grab = .scale(max(4, hypot(q.x - center.x, q.y - center.y)), c.value(.scale, at: l, base: c.transform.scale)); return }
        }
        guard let c = model.project.clip(at: toCanvas(q), time: t) else { model.session.selection = []; return refresh() }
        if !model.session.selection.contains(c.id) { model.session.selection = Set(model.project.linked(c.id)) }
        if e.clickCount == 2, c.text != nil { model.inspectorTab = .text; model.focusText += 1; return }
        var tr = c.transform; tr.x = c.value(.x, at: local(c), base: tr.x); tr.y = c.value(.y, at: local(c), base: tr.y)
        target = c.id; grab = .move(q, tr)
        refresh()
    }
    override func mouseDragged(with e: NSEvent) {
        guard let id = target, let c = model.project.clip(id) else { return }
        let q = convert(e.locationInWindow, from: nil), l = local(c), W = frameRect.width, H = frameRect.height
        guides.path = nil
        switch grab {
        case .none: return
        case .move(let from, let t):
            var x = t.x + Double((q.x - from.x) / W), y = t.y + Double((q.y - from.y) / H)
            if hypot(q.x - from.x, q.y - from.y) < 3 { return }
            let g = CGMutablePath()
            if !e.modifierFlags.contains(.control) {
                if abs(x) * Double(W) < 6 { x = 0; g.move(to: CGPoint(x: frameRect.midX, y: frameRect.minY)); g.addLine(to: CGPoint(x: frameRect.midX, y: frameRect.maxY)) }
                if abs(y) * Double(H) < 6 { y = 0; g.move(to: CGPoint(x: frameRect.minX, y: frameRect.midY)); g.addLine(to: CGPoint(x: frameRect.maxX, y: frameRect.midY)) }
            }
            guides.path = g
            model.session.edit("Move", coalesce: "vm\(id)") { p in p.update([id]) { c in set(&c, .x, x, \.transform.x, l); set(&c, .y, y, \.transform.y, l) } }
        case .scale(let d0, let s0):
            guard let b = model.project.box(of: c, at: model.session.playhead) else { return }
            let o = toView(b.center), v = (s0 * Double(hypot(q.x - o.x, q.y - o.y) / d0)).clamped(0.02, 20)
            model.session.edit("Scale", coalesce: "vs\(id)") { p in p.update([id]) { c in set(&c, .scale, v, \.transform.scale, l) } }
        case .rotate(let a0, let r0):
            guard let b = model.project.box(of: c, at: model.session.playhead) else { return }
            let o = toView(b.center)
            var v = r0 + Double(atan2(q.y - o.y, q.x - o.x) - a0) * 180 / .pi
            if v - r0 > 180 { v -= 360 } else if v - r0 < -180 { v += 360 }
            let near = (v / 45).rounded() * 45; if abs(v - near) < 2.5 { v = near }
            model.session.edit("Rotate", coalesce: "vr\(id)") { p in p.update([id]) { c in set(&c, .rotation, v, \.transform.rotation, l) } }
        }
        refresh()
    }
    override func mouseUp(with e: NSEvent) { grab = .none; target = nil; guides.path = nil }
}

extension Clip {
    /// Adds or replaces the keyframe at a clip-relative time.
    mutating func setKey(_ p: AnimProperty, at t: Double, _ v: Double) {
        var k = keyframes[p.rawValue] ?? []
        let at = t.clamped(0, duration)
        if let i = k.firstIndex(where: { abs($0.time - at) < 0.008 }) { k[i].value = v } else { k.append(Keyframe(at, v)); k.sort { $0.time < $1.time } }
        keyframes[p.rawValue] = k
    }
}

private struct ViewerHost: NSViewRepresentable {
    let model: AppModel, project: Project, selection: Set<String>, playing: Bool, playhead: Double, cinema: Bool
    func makeNSView(context: Context) -> ViewerCanvas { ViewerCanvas(model: model) }
    func updateNSView(_ v: ViewerCanvas, context: Context) { v.refresh() }
}

struct Viewer: View {
    let model: AppModel
    var body: some View {
        let s = model.session, e = model.engine
        VStack(spacing: 0) {
            // While playing the overlay is hidden, so the position is read only when paused.
            ViewerHost(model: model, project: s.project, selection: s.selection, playing: e.isPlaying, playhead: e.isPlaying ? 0 : s.playhead, cinema: model.cinema)
                .background(model.cinema ? Color.black : Theme.window)
                .overlay(alignment: .top) { if let p = e.problem { Text(p).font(.system(size: 11)).padding(8).background(.red.opacity(0.8), in: RoundedRectangle(cornerRadius: 6)).padding(20) } }
            Transport(model: model)
        }
    }
}

struct Timecode: View {
    let model: AppModel
    var short = false
    var body: some View {
        let p = model.project
        HStack(spacing: 5) {
            Text(formatTime(model.session.playhead, fps: p.settings.fps)).foregroundStyle(Theme.text)
            if !short {
                Text("/").foregroundStyle(Theme.faint)
                Text(formatTime(p.duration, fps: p.settings.fps)).foregroundStyle(Theme.faint)
            }
        }.font(.system(size: 12, weight: .medium).monospacedDigit()).lineLimit(1).fixedSize()
    }
}

struct Transport: View {
    let model: AppModel
    /// The side controls give way before they reach the play buttons in the middle.
    @UIState private var width: CGFloat = 1000
    var body: some View {
        @Bindable var engine = model.engine
        ZStack {
            HStack {
                Timecode(model: model, short: width < 460)
                Spacer()
                if width >= 620 {
                    Image(systemName: "speaker.wave.2").font(.system(size: 10)).foregroundStyle(Theme.faint)
                    Slider(value: $engine.volume, in: 0...1).controlSize(.mini).frame(width: 64).help("Preview volume. Doesn't affect exports.")
                }
                if width >= 460 { Menu {
                    ForEach([(2160, "Full"), (1080, "1080p"), (720, "720p"), (480, "480p")], id: \.0) { v, t in Button { engine.maxHeight = v; UserDefaults.standard.set(v, forKey: "previewHeight") } label: { if engine.maxHeight == v { Label(t, systemImage: "checkmark") } else { Text(t) } } }
                } label: { Text(verbatim: engine.maxHeight == 2160 ? "Full" : "\(engine.maxHeight)p").font(.system(size: 11)) }.menuStyle(.borderlessButton).tint(Theme.dim).fixedSize().help("Preview quality. Exports always use full quality.") }
                IconButton("camera", "Save this frame as an image") { model.saveFrame() }
                IconButton(model.cinema ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right", model.cinema ? "Back to editing (Esc)" : "Large preview (F)") { model.cinema.toggle() }
            }
            HStack(spacing: 2) {
                IconButton("backward.end.fill", "Go to start (Home)", size: 11) { engine.seek(to: 0) }
                IconButton("backward.frame.fill", "Back one frame (←)", size: 12) { engine.step(-1) }
                Button { engine.toggle() } label: {
                    Image(systemName: engine.isPlaying ? "pause.fill" : "play.fill").font(.system(size: 15, weight: .semibold)).foregroundStyle(.black.opacity(0.85))
                        .frame(width: 34, height: 34).background(Circle().fill(Color(white: 0.94))).contentShape(Circle())
                }.buttonStyle(.plain).help("Play or pause (Space)").accessibilityLabel(engine.isPlaying ? "Pause" : "Play").padding(.horizontal, 6)
                IconButton("forward.frame.fill", "Forward one frame (→)", size: 12) { engine.step(1) }
                IconButton("repeat", "Loop playback", active: engine.loops, size: 11) { engine.loops.toggle() }
                if engine.isPlaying, abs(engine.rate) != 1 || engine.rate < 0 { Text(String(format: "%g×", engine.rate)).font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.accent) }
            }
        }
        .padding(.horizontal, 12).frame(height: 46).background(Theme.panel).onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }
}
