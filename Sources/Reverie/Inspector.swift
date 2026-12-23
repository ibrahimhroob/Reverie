import SwiftUI
import AppKit
import UniformTypeIdentifiers
import ReverieCore

struct Inspector: View {
    @Bindable var model: AppModel
    var body: some View {
        let sel = model.selected
        VStack(spacing: 0) {
            if sel.isEmpty { ProjectInspector(model: model) } else {
                let p = model.project
                let vis = sel.filter { c in p.locate(c.id).map { p.tracks[$0.track].kind == .video } ?? false }, snd = sel.filter { c in p.locate(c.id).map { p.tracks[$0.track].kind == .audio } ?? false }
                let tabs = AppModel.InspectorTab.allCases.filter { t in
                    switch t { case .audio: !snd.isEmpty; case .text: vis.contains { $0.text != nil }; case .video: !vis.isEmpty; default: !vis.isEmpty }
                }
                let tab = tabs.contains(model.inspectorTab) ? model.inspectorTab : tabs.first ?? .video
                HStack(spacing: 2) {
                    ForEach(tabs, id: \.self) { t in
                        Button { model.inspectorTab = t } label: { Text(t.rawValue).font(.system(size: 11.5, weight: .medium)).foregroundStyle(tab == t ? Theme.text : Theme.faint).frame(maxWidth: .infinity).padding(.vertical, 6).background(RoundedRectangle(cornerRadius: 6).fill(tab == t ? Theme.raised : .clear)).contentShape(Rectangle()) }.buttonStyle(.plain).accessibilityAddTraits(tab == t ? .isSelected : [])
                    }
                }.padding(8)
                Rectangle().fill(Theme.line).frame(height: 1)
                ScrollView {
                    VStack(spacing: 0) {
                        switch tab {
                        case .video: if let c = vis.first { VideoPane(e: Editor(model, vis, c)) }
                        case .color: if let c = vis.first { ColorPane(e: Editor(model, vis, c)) }
                        case .effects: if let c = vis.first { EffectsPane(e: Editor(model, vis, c)) }
                        case .audio: if let c = snd.first { AudioPane(e: Editor(model, snd, c)) }
                        case .text: let t = vis.filter { $0.text != nil }; if let c = t.first { TextPane(e: Editor(model, t, c)) }
                        }
                    }
                }
            }
        }.frame(maxHeight: .infinity, alignment: .top).background(Theme.panel)
    }
}

/// Bindings that read the first selected clip and write to all of them as one coalesced undo step.
@MainActor
struct Editor {
    let model: AppModel, ids: [String], clip: Clip
    init(_ m: AppModel, _ clips: [Clip], _ first: Clip) { model = m; ids = clips.map(\.id); clip = first }

    func set(_ label: String, _ body: @escaping (inout Clip) -> Void) { model.session.edit(label, coalesce: label + ids.joined()) { $0.update(ids, body) } }
    func bind<T>(_ path: WritableKeyPath<Clip, T>, _ label: String, _ also: ((inout Clip) -> Void)? = nil) -> Binding<T> {
        Binding(get: { clip[keyPath: path] }, set: { v in set(label) { $0[keyPath: path] = v; also?(&$0) } })
    }
    func row(_ title: String, _ path: WritableKeyPath<Clip, Double>, _ r: ClosedRange<Double>, neutral: Double = 0, scale: Double = 100, unit: String = "", digits: Int = 0) -> ParamRow {
        ParamRow(title: title, value: bind(path, title) { if (path as AnyKeyPath).isGrade { $0.look = nil } }, range: r, neutral: neutral, scale: scale, unit: unit, digits: digits)
    }

    /// Clip-relative playhead. During playback the first frame's value is shown, so panels don't redraw 60 times a second.
    private var local: Double { model.engine.isPlaying ? 0 : (model.session.playhead - clip.start).clamped(0, clip.duration) }
    func anim(_ title: String, _ p: AnimProperty, _ path: WritableKeyPath<Clip, Double>, _ r: ClosedRange<Double>, neutral: Double = 0, scale: Double = 100, unit: String = "", digits: Int = 0) -> ParamRow {
        let keys = clip.keyframes[p.rawValue] ?? [], animated = !keys.isEmpty, t = animated ? local : 0
        let here = animated && keys.contains { abs($0.time - t) < 0.008 }
        return ParamRow(title: title, value: Binding(get: { animated ? clip.value(p, at: t, base: clip[keyPath: path]) : clip[keyPath: path] }, set: { v in
            set(title) { c in if c.keyframes[p.rawValue]?.isEmpty == false { c.setKey(p, at: t, v) } else { c[keyPath: path] = v }; if (path as AnyKeyPath).isGrade { c.look = nil } }
        }), range: r, neutral: neutral, scale: scale, unit: unit, digits: digits, keyed: here, animated: animated, toggleKey: {
            let at = (model.session.playhead - clip.start).clamped(0, clip.duration)
            model.session.edit("Keyframe") { q in q.update(ids) { c in
                if here { c.keyframes[p.rawValue]?.removeAll { abs($0.time - at) < 0.008 }; if c.keyframes[p.rawValue]?.isEmpty == true { c.keyframes[p.rawValue] = nil } }
                else { c.setKey(p, at: at, c.value(p, at: at, base: c[keyPath: path])) }
            } }
        })
    }
}
private extension AnyKeyPath { var isGrade: Bool { [\Clip.grade.exposure, \Clip.grade.contrast, \Clip.grade.saturation, \Clip.grade.temperature, \Clip.grade.tint, \Clip.grade.vibrance, \Clip.grade.highlights, \Clip.grade.shadows, \Clip.grade.whites, \Clip.grade.blacks, \Clip.grade.hue, \Clip.grade.fade].contains(self) } }

struct VideoPane: View {
    let e: Editor
    var body: some View {
        let c = e.clip, media = c.assetID != nil, a = e.model.project.asset(c.assetID), adjust = { if case .adjustment = c.content { true } else { false } }()
        if let tr = c.transitionIn {
            Group2("Transition in", reset: { e.set("Remove transition") { $0.transitionIn = nil } }) {
                PickRow(title: "Style", value: Binding(get: { tr.kind }, set: { k in e.set("Transition style") { $0.transitionIn?.kind = k } }), options: TransitionKind.allCases.map { ($0, spaced($0.rawValue)) })
                ParamRow(title: "Length", value: Binding(get: { tr.duration }, set: { v in e.set("Transition length") { $0.transitionIn?.duration = v } }), range: 0.1...3, neutral: 0.5, unit: "s", digits: 2)
            }
        }
        if !adjust {
            Group2("Position and size", reset: { e.set("Reset layout") { let f = $0.transform.fit; $0.transform = Transform(); $0.transform.fit = f; for k in ["x", "y", "scale", "rotation"] { $0.keyframes[k] = nil } } }) {
                e.anim("Scale", .scale, \.transform.scale, 0...4, neutral: 1, unit: "%")
                e.anim("Left–right", .x, \.transform.x, -1...1)
                e.anim("Up–down", .y, \.transform.y, -1...1)
                e.anim("Rotation", .rotation, \.transform.rotation, -180...180, scale: 1, unit: "°")
                if media {
                    PickRow(title: "Framing", value: e.bind(\.transform.fit, "Framing"), options: [(.fit, "Fit inside"), (.fill, "Fill frame"), (.stretch, "Stretch")])
                    ToggleRow(title: "Blurred background", value: e.bind(\.transform.blurFill, "Blurred background"))
                }
                HStack { ToggleRow(title: "Mirror", value: e.bind(\.transform.flipH, "Mirror")); Spacer(minLength: 18); ToggleRow(title: "Flip", value: e.bind(\.transform.flipV, "Flip")) }
            }
        }
        Group2("Blend", reset: { e.set("Reset blend") { $0.opacity = 1; $0.blend = .normal; $0.keyframes["opacity"] = nil; $0.videoFadeIn = 0; $0.videoFadeOut = 0 } }) {
            e.anim("Opacity", .opacity, \.opacity, 0...1, neutral: 1, unit: "%")
            if !adjust { PickRow(title: "Mode", value: e.bind(\.blend, "Blend mode"), options: BlendMode.allCases.map { ($0, spaced($0.rawValue)) }) }
            e.row("Fade in", \.videoFadeIn, 0...5, scale: 1, unit: "s", digits: 2)
            e.row("Fade out", \.videoFadeOut, 0...5, scale: 1, unit: "s", digits: 2)
        }
        if media {
            Group2("Crop", reset: { e.set("Reset crop") { $0.crop = Crop() } }) {
                e.row("Left", \.crop.left, 0...0.9, unit: "%"); e.row("Right", \.crop.right, 0...0.9, unit: "%")
                e.row("Top", \.crop.top, 0...0.9, unit: "%"); e.row("Bottom", \.crop.bottom, 0...0.9, unit: "%")
            }
            if a?.kind == .video, !c.freeze { SpeedGroup(e: e) }
            if a?.kind == .video {
                Group2("Smart framing") {
                    HStack { Button("Stabilise") { e.model.stabilise() }.help("Smooths shaky footage"); Button("Follow subject") { e.model.reframe() }.help("Keeps people in frame when the canvas is narrower") }.buttonStyle(PillStyle())
                }
            }
        }
        if case .solid(let s) = c.content {
            Group2("Colour") {
                ColorRow(title: "Colour", value: Binding(get: { s.color }, set: { v in e.set("Colour") { if case .solid(var q) = $0.content { q.color = v; $0.content = .solid(q) } } }))
                ToggleRow(title: "Gradient", value: Binding(get: { s.color2 != nil }, set: { v in e.set("Gradient") { if case .solid(var q) = $0.content { q.color2 = v ? RGBA(0.1, 0.11, 0.16) : nil; $0.content = .solid(q) } } }))
                if let c2 = s.color2 {
                    ColorRow(title: "Second", value: Binding(get: { c2 }, set: { v in e.set("Second colour") { if case .solid(var q) = $0.content { q.color2 = v; $0.content = .solid(q) } } }))
                    ParamRow(title: "Angle", value: Binding(get: { s.angle }, set: { v in e.set("Angle") { if case .solid(var q) = $0.content { q.angle = v; $0.content = .solid(q) } } }), range: 0...360, neutral: 90, unit: "°")
                }
            }
        }
    }
}

struct SpeedGroup: View {
    let e: Editor
    var body: some View {
        Group2("Speed", reset: { e.model.setSpeed(1) }) {
            ParamRow(title: "Speed", value: Binding(get: { log2(e.clip.speed) }, set: { v in let s = (pow(2, v) * 20).rounded() / 20; e.model.setSpeed(s.clamped(0.1, 16)) }), range: -3...4, neutral: 0, unit: "", digits: 1).overlay(alignment: .trailing) {
                Text(String(format: "%g×", (e.clip.speed * 100).rounded() / 100)).font(.system(size: 11).monospacedDigit()).foregroundStyle(Theme.text).frame(width: 54, height: 18).background(RoundedRectangle(cornerRadius: 4).fill(Theme.raised))
            }
            HStack { ForEach([0.5, 1, 1.5, 2], id: \.self) { v in Button(String(format: "%g×", v)) { e.model.setSpeed(v) }.buttonStyle(PillStyle()) } }
            HStack { ToggleRow(title: "Reverse", value: Binding(get: { e.clip.reversed }, set: { _ in e.model.reverse() })); Spacer(minLength: 18); Button("Freeze frame") { e.model.freeze() }.buttonStyle(PillStyle()) }
        }
    }
}

struct ColorPane: View {
    let e: Editor
    @UIState private var channel = 0
    private var paths: [WritableKeyPath<Clip, [CurvePoint]>] { [\.grade.curve, \.grade.curveR, \.grade.curveG, \.grade.curveB] }
    var body: some View {
        Group2("Light", reset: { e.set("Reset colour") { $0.grade = ColorGrade(); $0.look = nil; for k in ["exposure", "contrast", "saturation", "temperature"] { $0.keyframes[k] = nil } } }) {
            e.anim("Exposure", .exposure, \.grade.exposure, -3...3, scale: 1, digits: 2)
            e.anim("Contrast", .contrast, \.grade.contrast, -1...1)
            e.row("Highlights", \.grade.highlights, -1...1); e.row("Shadows", \.grade.shadows, -1...1)
            e.row("Whites", \.grade.whites, -1...1); e.row("Blacks", \.grade.blacks, -1...1)
        }
        Group2("Colour") {
            e.anim("Warmth", .temperature, \.grade.temperature, -1...1); e.row("Tint", \.grade.tint, -1...1)
            e.anim("Saturation", .saturation, \.grade.saturation, -1...1); e.row("Vibrance", \.grade.vibrance, -1...1)
            e.row("Hue", \.grade.hue, -180...180, scale: 1, unit: "°"); e.row("Fade", \.grade.fade, 0...1)
        }
        Group2("Wheels", reset: { e.set("Reset wheels") { let n = RGBA(0.5, 0.5, 0.5); $0.grade.lift = n; $0.grade.gamma = n; $0.grade.gain = n; $0.look = nil } }) {
            HStack(spacing: 8) {
                Wheel(title: "Shadows", value: e.bind(\.grade.lift, "Shadows wheel") { $0.look = nil }); Wheel(title: "Midtones", value: e.bind(\.grade.gamma, "Midtones wheel") { $0.look = nil }); Wheel(title: "Highlights", value: e.bind(\.grade.gain, "Highlights wheel") { $0.look = nil })
            }
        }
        Group2("Curves", reset: { e.set("Reset curves") { $0.grade.curve = []; $0.grade.curveR = []; $0.grade.curveG = []; $0.grade.curveB = [] } }) {
            Picker("", selection: $channel) { Text("All").tag(0); Text("Red").tag(1); Text("Green").tag(2); Text("Blue").tag(3) }.pickerStyle(.segmented).labelsHidden().controlSize(.small)
            CurveEditor(points: e.bind(paths[channel], "Curve \(channel)") { $0.look = nil }, tint: [Color.white, .red, .green, .blue][channel])
        }
        Group2("LUT", reset: e.clip.grade.lutPath == nil ? nil : { e.set("Remove LUT") { $0.grade.lutPath = nil } }) {
            HStack { Text(e.clip.grade.lutPath.map { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent } ?? "None").font(.system(size: 11)).foregroundStyle(Theme.dim).lineLimit(1); Spacer(); Button("Choose .cube…") {
                let p = NSOpenPanel(); p.allowedContentTypes = [UTType(filenameExtension: "cube") ?? .data]
                if p.runModal() == .OK, let u = p.url { e.set("LUT") { $0.grade.lutPath = u.path } }
            }.buttonStyle(PillStyle()) }
            if e.clip.grade.lutPath != nil { e.row("Strength", \.grade.lutIntensity, 0...1, neutral: 1, unit: "%") }
        }
    }
}

/// Colour-balance wheel: distance and angle push the range towards a colour, the slider moves its brightness.
struct Wheel: View {
    let title: String
    @Binding var value: RGBA
    private static let dirs = [CGPoint(x: 0, y: -1), CGPoint(x: 0.866, y: 0.5), CGPoint(x: -0.866, y: 0.5)]
    private static let reach = 0.16
    private var luma: Double { (value.r + value.g + value.b) / 3 - 0.5 }
    private var puck: CGPoint {
        let c = [value.r, value.g, value.b].map { $0 - 0.5 - luma }
        return CGPoint(x: zip(c, Self.dirs).reduce(0) { $0 + $1.0 * $1.1.x } * 2 / 3 / Self.reach, y: zip(c, Self.dirs).reduce(0) { $0 + $1.0 * $1.1.y } * 2 / 3 / Self.reach)
    }
    private func put(_ p: CGPoint, _ l: Double) { let v = Self.dirs.map { 0.5 + l + ($0.x * p.x + $0.y * p.y) * Self.reach }; value = RGBA(v[0], v[1], v[2]) }
    var body: some View {
        VStack(spacing: 5) {
            Text(title).font(.system(size: 10)).foregroundStyle(Theme.dim)
            GeometryReader { g in
                let r = min(g.size.width, g.size.height) / 2, p = puck
                ZStack {
                    Canvas { c, s in
                        // Hue follows the push directions: red up, green lower right, blue lower left.
                        for i in 0..<72 { let a = Double(i) * 5 * .pi / 180, d = CGPoint(x: cos(a), y: sin(a)), k = Self.dirs.map { 0.5 + 0.42 * ($0.x * d.x + $0.y * d.y) }
                            var path = Path(); path.addArc(center: CGPoint(x: s.width / 2, y: s.height / 2), radius: r - 2, startAngle: .degrees(Double(i) * 5 - 3), endAngle: .degrees(Double(i) * 5 + 3), clockwise: false)
                            c.stroke(path, with: .color(Color(red: k[0], green: k[1], blue: k[2])), lineWidth: 3.5) }
                    }
                    Circle().fill(Theme.raised.opacity(0.7)).padding(5)
                    Circle().fill(.white).frame(width: 9, height: 9).shadow(radius: 1).offset(x: p.x * (r - 7), y: p.y * (r - 7))
                }
                .contentShape(Circle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { d in
                    var q = CGPoint(x: (d.location.x - g.size.width / 2) / (r - 7), y: (d.location.y - g.size.height / 2) / (r - 7)); let m = hypot(q.x, q.y)
                    if m > 1 { q.x /= m; q.y /= m } else if m < 0.07 { q = .zero }
                    put(q, luma)
                })
                .simultaneousGesture(TapGesture(count: 2).onEnded { value = RGBA(0.5, 0.5, 0.5) })
            }.aspectRatio(1, contentMode: .fit).help("Drag to tint, double-click to reset").accessibilityLabel("\(title) colour wheel")
            Slider(value: Binding(get: { luma }, set: { v in put(puck, abs(v) < 0.008 ? 0 : v) }), in: -0.25...0.25).controlSize(.mini)
        }
    }
}

struct CurveEditor: View {
    @Binding var points: [CurvePoint]
    let tint: Color
    @UIState private var active: Int?
    private var full: [CurvePoint] { points.isEmpty ? [CurvePoint(0, 0), CurvePoint(1, 1)] : points }
    var body: some View {
        GeometryReader { g in
            let s = g.size, pts = full
            Canvas { c, s in
                var grid = Path(); for i in 1..<4 { let k = CGFloat(i) / 4; grid.move(to: CGPoint(x: s.width * k, y: 0)); grid.addLine(to: CGPoint(x: s.width * k, y: s.height)); grid.move(to: CGPoint(x: 0, y: s.height * k)); grid.addLine(to: CGPoint(x: s.width, y: s.height * k)) }
                c.stroke(grid, with: .color(Theme.line), lineWidth: 1)
                let table = CurveMath.table(pts), n = table.count
                var path = Path(); for i in 0..<n { let q = CGPoint(x: s.width * CGFloat(i) / CGFloat(n - 1), y: s.height * (1 - CGFloat(table[i]))); if i == 0 { path.move(to: q) } else { path.addLine(to: q) } }
                c.stroke(path, with: .color(tint.opacity(0.9)), lineWidth: 1.5)
                for p in pts { c.fill(Path(ellipseIn: CGRect(x: s.width * p.x - 4, y: s.height * (1 - p.y) - 4, width: 8, height: 8)), with: .color(tint)) }
            }
            .background(Theme.raised.opacity(0.6), in: RoundedRectangle(cornerRadius: 6)).contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { d in
                var p = full
                let q = CurvePoint(Double(d.location.x / s.width).clamped(0, 1), Double(1 - d.location.y / s.height).clamped(0, 1))
                if active == nil {
                    let near = p.indices.min { abs(p[$0].x - q.x) < abs(p[$1].x - q.x) }!
                    if hypot((p[near].x - q.x) * s.width, (p[near].y - q.y) * s.height) < 13 { active = near }
                    else { let at = p.firstIndex { $0.x > q.x } ?? p.count; p.insert(q, at: at); active = at }
                }
                guard let i = active, p.indices.contains(i) else { return }
                // Dragging an inner point off the top or bottom removes it.
                let out = d.location.y < -24 || d.location.y > s.height + 24
                if out, i > 0, i < p.count - 1 { p.remove(at: i); active = -1; points = p; return }
                let lo = i == 0 ? 0 : p[i - 1].x + 0.01, hi = i == p.count - 1 ? 1 : p[i + 1].x - 0.01
                p[i] = CurvePoint(i == 0 ? min(q.x, hi) : i == p.count - 1 ? max(q.x, lo) : q.x.clamped(lo, max(lo, hi)), q.y); points = p
            }.onEnded { _ in active = nil })
        }.frame(height: 170).help("Click to add a point, drag it out to remove it").accessibilityLabel("Tone curve")
    }
}

struct EffectsPane: View {
    let e: Editor
    private func b(_ p: WritableKeyPath<ChromaKey, Double>, _ n: String) -> Binding<Double> { Binding(get: { (e.clip.effects.chromaKey ?? ChromaKey())[keyPath: p] }, set: { v in e.set(n) { $0.effects.chromaKey?[keyPath: p] = v } }) }
    var body: some View {
        let c = e.clip, adjust = { if case .adjustment = c.content { true } else { false } }()
        Group2("Effects", reset: { e.set("Reset effects") { let k = $0.effects.chromaKey, q = $0.effects.cutout; $0.effects = Effects(); $0.effects.chromaKey = k; $0.effects.cutout = q; $0.keyframes["blur"] = nil } }) {
            e.anim("Blur", .blur, \.effects.blur, 0...1); e.row("Sharpen", \.effects.sharpen, 0...1); e.row("Glow", \.effects.glow, 0...1)
            e.row("Vignette", \.effects.vignette, 0...1); e.row("Grain", \.effects.grain, 0...1); e.row("Pixelate", \.effects.pixelate, 0...1)
            e.row("Colour split", \.effects.chromaticAberration, 0...1); e.row("Glitch", \.effects.glitch, 0...1)
        }
        if c.assetID != nil {
            Group2("Background") {
                PickRow(title: "Person", value: e.bind(\.effects.cutout, "Cut out person"), options: [(.off, "Leave as is"), (.removeBackground, "Remove background"), (.blurBackground, "Blur background")])
                ToggleRow(title: "Green screen", value: Binding(get: { c.effects.chromaKey != nil }, set: { v in e.set("Green screen") { $0.effects.chromaKey = v ? ChromaKey() : nil } }))
                if let k = c.effects.chromaKey {
                    ColorRow(title: "Key colour", value: Binding(get: { k.color }, set: { v in e.set("Key colour") { $0.effects.chromaKey?.color = v } }), opacity: false)
                    ParamRow(title: "Range", value: b(\.tolerance, "Range"), range: 0...0.6, neutral: 0.18, scale: 100); ParamRow(title: "Soft edge", value: b(\.softness, "Soft edge"), range: 0...0.5, neutral: 0.1, scale: 100); ParamRow(title: "Spill", value: b(\.spill, "Spill"), range: 0...1, neutral: 0.6, scale: 100)
                }
            }
        }
        if !adjust {
            Group2("Frame", reset: { e.set("Reset frame") { $0.effects.cornerRadius = 0; $0.effects.borderWidth = 0; $0.effects.shadow = 0 } }) {
                e.row("Corners", \.effects.cornerRadius, 0...1); e.row("Border", \.effects.borderWidth, 0...1)
                if c.effects.borderWidth > 0 { ColorRow(title: "Border colour", value: e.bind(\.effects.borderColor, "Border colour")) }
                e.row("Shadow", \.effects.shadow, 0...1)
            }
        }
        Group2("Motion", reset: c.keyframes.isEmpty ? nil : { e.set("Remove animation") { $0.keyframes = [:] } }) {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 74), spacing: 6)], spacing: 6) { ForEach(MotionPreset.allCases, id: \.self) { m in Button { e.model.session.edit("Motion") { $0.update(e.ids) { m.apply(to: &$0) } } } label: { Text(spaced(m.rawValue)).frame(maxWidth: .infinity) }.buttonStyle(PillStyle()) } }
        }
    }
}

struct AudioPane: View {
    let e: Editor
    /// Volume is shown in decibels; the slider's left end is silence.
    private var db: Binding<Double> {
        let keyed = !(e.clip.keyframes["volume"] ?? []).isEmpty
        return Binding(get: { e.clip.volume < 0.001 ? -60 : 20 * log10(e.clip.volume) }, set: { v in let g = v <= -59.5 ? 0 : pow(10, v / 20); e.set("Volume") { c in
            // An animated level is scaled as a whole, which keeps ducking intact.
            if keyed, c.volume > 0.001 { let k = g / c.volume; c.keyframes["volume"] = c.keyframes["volume"]?.map { Keyframe($0.time, ($0.value * k).clamped(0, 4), $0.easing) } }
            c.volume = g } })
    }
    var body: some View {
        Group2("Level", reset: { e.set("Reset level") { $0.volume = 1; $0.muted = false; $0.fadeIn = 0; $0.fadeOut = 0; $0.keyframes["volume"] = nil } }) {
            ParamRow(title: "Volume", value: db, range: -60...12, neutral: 0, unit: " dB", digits: 1)
            ToggleRow(title: "Mute", value: e.bind(\.muted, "Mute"))
            e.row("Fade in", \.fadeIn, 0...10, scale: 1, unit: "s", digits: 2); e.row("Fade out", \.fadeOut, 0...10, scale: 1, unit: "s", digits: 2)
            if e.clip.keyframes["volume"] != nil { HStack { Text("Level is animated").font(.system(size: 11)).foregroundStyle(Theme.accent); Spacer(); Button("Remove animation") { e.set("Remove volume animation") { $0.keyframes["volume"] = nil } }.buttonStyle(PillStyle()) } }
        }
        Group2("Enhance", reset: { e.set("Reset sound") { $0.audioFX = AudioFX() } }) {
            e.row("Isolate voice", \.audioFX.voiceIsolation, 0...1, unit: "%")
            PickRow(title: "Equaliser", value: e.bind(\.audioFX.eq, "Equaliser"), options: AudioFX.EQ.allCases.map { ($0, $0 == .none ? "Off" : spaced($0.rawValue)) })
            ToggleRow(title: "Even out loudness", value: e.bind(\.audioFX.compressor, "Compressor"))
            ToggleRow(title: "Bring to speech level", value: Binding(get: { e.clip.audioFX.loudness != nil }, set: { v in e.set("Speech level") { $0.audioFX.loudness = v ? -16 : nil } }))
            e.row("Reverb", \.audioFX.reverb, 0...1, unit: "%")
        }
        Group2("Mix") {
            Button { e.model.duck() } label: { Text("Lower this under speech").frame(maxWidth: .infinity) }.buttonStyle(PillStyle())
            Button { e.model.beatMarkers() } label: { Text("Mark the beat").frame(maxWidth: .infinity) }.buttonStyle(PillStyle())
            Button { e.model.normalise() } label: { Text("Set mix to −14 LUFS").frame(maxWidth: .infinity) }.buttonStyle(PillStyle()).help("The level YouTube and most streaming services aim for")
        }
        if e.clip.assetID != nil { SpeedGroup(e: e) }
    }
}

struct TextPane: View {
    let e: Editor
    @FocusState private var focus: Bool
    private static let fonts = ["SF Pro Display", "SF Rounded", "New York", "SF Mono"] + NSFontManager.shared.availableFontFamilies.filter { !$0.hasPrefix(".") }
    private func t<T>(_ p: WritableKeyPath<TextContent, T>, _ label: String) -> Binding<T> { Binding(get: { e.clip.text![keyPath: p] }, set: { v in e.set(label) { if var q = $0.text { q[keyPath: p] = v; $0.text = q } } }) }
    private func row(_ title: String, _ p: WritableKeyPath<TextContent, Double>, _ r: ClosedRange<Double>, neutral: Double = 0, scale: Double = 1, unit: String = "", digits: Int = 0) -> ParamRow { ParamRow(title: title, value: t(p, title), range: r, neutral: neutral, scale: scale, unit: unit, digits: digits) }
    var body: some View {
        let c = e.clip.text!, first = e.clip.id
        Group2("Text") {
            TextEditor(text: Binding(get: { c.text }, set: { v in e.model.session.edit("Edit text", coalesce: "text\(first)") { p in p.update([first]) { q in if var x = q.text { x.setText(v, duration: q.duration); q.text = x; q.name = v } } } }))
                .font(.system(size: 13)).scrollContentBackground(.hidden).frame(height: 74).padding(6).background(Theme.raised.opacity(0.7), in: RoundedRectangle(cornerRadius: 6)).focused($focus)
                .onChange(of: e.model.focusText, initial: false) { _, _ in focus = true }
            if c.isCaption { Button { let s = c.style, y = e.clip.transform.y; e.model.session.edit("Style all captions") { p in p.captionStyle = s; p.captionY = y; p.update(p.allClips.filter(\.isCaption).map(\.id)) { q in if var x = q.text { x.style = s; q.text = x }; q.transform.y = y } } } label: { Text("Use this style for all captions").frame(maxWidth: .infinity) }.buttonStyle(PillStyle()) }
        }
        Group2("Style") {
            PickRow(title: "Font", value: t(\.style.font, "Font"), options: (Self.fonts.contains(c.style.font) ? Self.fonts : [c.style.font] + Self.fonts).map { ($0, $0) })
            PickRow(title: "Weight", value: t(\.style.weight, "Weight"), options: [(300, "Light"), (400, "Regular"), (500, "Medium"), (600, "Semibold"), (700, "Bold"), (800, "Heavy"), (900, "Black")])
            row("Size", \.style.size, 12...400, neutral: 72)
            HStack {
                Picker("", selection: t(\.style.align, "Align")) { Image(systemName: "text.alignleft").tag(TextAlign.left); Image(systemName: "text.aligncenter").tag(TextAlign.center); Image(systemName: "text.alignright").tag(TextAlign.right) }.pickerStyle(.segmented).labelsHidden().controlSize(.small).fixedSize()
                Spacer(); IconButton("italic", "Italic", active: c.style.italic) { t(\.style.italic, "Italic").wrappedValue.toggle() }; IconButton("textformat.size.larger", "All capitals", active: c.style.uppercase) { t(\.style.uppercase, "Capitals").wrappedValue.toggle() }
            }
            ColorRow(title: "Colour", value: t(\.style.color, "Text colour"))
            row("Spacing", \.style.tracking, -10...40, digits: 1); row("Line height", \.style.lineHeight, 0.7...2, neutral: 1.1, digits: 2); row("Width", \.style.maxWidth, 0.1...1, neutral: 0.86, scale: 100, unit: "%")
        }
        Group2("Outline and background") {
            row("Outline", \.style.strokeWidth, 0...30, digits: 1)
            if c.style.strokeWidth > 0 { ColorRow(title: "Outline colour", value: t(\.style.strokeColor, "Outline colour")) }
            row("Shadow", \.style.shadow, 0...1, scale: 100)
            ToggleRow(title: "Background box", value: Binding(get: { c.style.background != nil }, set: { v in e.set("Background box") { if var q = $0.text { q.style.background = v ? RGBA(0, 0, 0, 0.7) : nil; $0.text = q } } }))
            if let bg = c.style.background { ColorRow(title: "Box colour", value: Binding(get: { bg }, set: { v in e.set("Box colour") { if var q = $0.text { q.style.background = v; $0.text = q } } })); row("Padding", \.style.backgroundPadding, 0...80, neutral: 18); if !c.style.paper { row("Rounding", \.style.backgroundRadius, 0...80, neutral: 14) }; ToggleRow(title: "Old paper", value: t(\.style.paper, "Old paper")) }
            ToggleRow(title: "Stencil letters", value: t(\.style.stencil, "Stencil letters"))
        }
        if c.isCaption, !c.words.isEmpty {
            Group2("Spoken word") {
                PickRow(title: "Highlight", value: t(\.style.highlight, "Highlight"), options: [(.none, "None"), (.color, "Colour"), (.box, "Box"), (.reveal, "Reveal")])
                if c.style.highlight != .none { ColorRow(title: "Highlight", value: t(\.style.highlightColor, "Highlight colour")) }
            }
            Group2("Key words", reset: c.words.contains { $0.color != nil } ? { e.set("Clear key words") { if var q = $0.text { for i in q.words.indices { q.words[i].color = nil }; $0.text = q } } } : nil) {
                Flow(spacing: 4) {
                    ForEach(Array(c.words.enumerated()), id: \.offset) { i, w in
                        Button { e.set("Key word") { if var q = $0.text, q.words.indices.contains(i) { q.words[i].color = w.color == nil ? c.words.first { $0.color != nil }?.color ?? RGBA(1, 0.84, 0.04) : nil; $0.text = q } } } label: {
                            Text(w.text).font(.system(size: 12, weight: w.color == nil ? .regular : .bold)).foregroundStyle(w.color?.color ?? Theme.text).padding(.horizontal, 7).padding(.vertical, 3).background(Theme.raised, in: RoundedRectangle(cornerRadius: 5))
                        }.buttonStyle(.plain).help("Click to colour this word")
                    }
                }
                if let i = c.words.firstIndex(where: { $0.color != nil }) { ColorRow(title: "Colour", value: Binding(get: { c.words[i].color ?? .white }, set: { v in e.set("Key word colour") { if var q = $0.text { for k in q.words.indices where q.words[k].color != nil { q.words[k].color = v }; $0.text = q } } })) }
            }
        }
        Group2("Animation") {
            PickRow(title: "In", value: t(\.animateIn, "Animate in"), options: TextAnimation.allCases.map { ($0, spaced($0.rawValue)) })
            PickRow(title: "Out", value: t(\.animateOut, "Animate out"), options: TextAnimation.allCases.filter { $0 != .typewriter }.map { ($0, spaced($0.rawValue)) })
            row("Length", \.animationDuration, 0.05...3, neutral: 0.35, unit: "s", digits: 2)
        }
    }
}

struct ProjectInspector: View {
    let model: AppModel
    static let shapes: [(String, Int, Int, String)] = [("16:9", 16, 9, "Landscape"), ("9:16", 9, 16, "Vertical"), ("1:1", 1, 1, "Square"), ("4:5", 4, 5, "Portrait"), ("21:9", 21, 9, "Wide")]
    var body: some View {
        let s = model.project.settings, short = min(s.width, s.height)
        ScrollView {
            VStack(spacing: 0) {
                Group2("Project") {
                    TextField("Name", text: Binding(get: { model.project.name }, set: { v in model.session.edit("Rename", coalesce: "name") { $0.name = v } })).textFieldStyle(.roundedBorder)
                }
                Group2("Canvas") {
                    HStack(spacing: 6) {
                        ForEach(Self.shapes, id: \.0) { n, w, h, title in
                            let on = abs(s.aspect - Double(w) / Double(h)) < 0.01
                            Button { shape(w, h, short) } label: {
                                VStack(spacing: 5) { RoundedRectangle(cornerRadius: 2).stroke(on ? Theme.accent : Theme.dim, lineWidth: 1.5).frame(width: w >= h ? 22 : 22 * CGFloat(w) / CGFloat(h), height: w >= h ? 22 * CGFloat(h) / CGFloat(w) : 22).frame(width: 24, height: 24); Text(n).font(.system(size: 10)).foregroundStyle(on ? Theme.text : Theme.faint) }
                                    .frame(maxWidth: .infinity).padding(.vertical, 6).background(RoundedRectangle(cornerRadius: 6).fill(on ? Theme.raised : .clear)).contentShape(Rectangle())
                            }.buttonStyle(.plain).help(title)
                        }
                    }
                    PickRow(title: "Resolution", value: Binding(get: { short }, set: { v in let k = Double(v) / Double(short); model.matchFirstClip = false; model.session.edit("Resolution") { $0.settings.width = Int(Double(s.width) * k / 2) * 2; $0.settings.height = Int(Double(s.height) * k / 2) * 2 } }),
                            options: ([720, 1080, 1440, 2160].contains(short) ? [] : [(short, "\(s.width)×\(s.height)")]) + [(720, "720p"), (1080, "1080p"), (1440, "1440p"), (2160, "4K")])
                    PickRow(title: "Frame rate", value: Binding(get: { s.fps }, set: { v in model.matchFirstClip = false; model.session.edit("Frame rate") { $0.setFPS(v) } }),
                            options: ([24, 25, 30, 50, 60, 120].contains(s.fps) ? [] : [(s.fps, String(format: "%.4g", s.fps))]) + [(24, "24"), (25, "25"), (30, "30"), (50, "50"), (60, "60"), (120, "120")])
                    ColorRow(title: "Background", value: Binding(get: { s.background }, set: { v in model.session.edit("Background", coalesce: "bg") { $0.settings.background = v } }), opacity: false)
                }
                Group2("Sound") {
                    ParamRow(title: "Mix level", value: Binding(get: { s.masterVolume < 0.001 ? -60 : 20 * log10(s.masterVolume) }, set: { v in model.session.edit("Mix level", coalesce: "master") { $0.settings.masterVolume = v <= -59.5 ? 0 : pow(10, v / 20) } }), range: -60...18, neutral: 0, unit: " dB", digits: 1)
                    Button { model.normalise() } label: { Text("Set mix to −14 LUFS").frame(maxWidth: .infinity) }.buttonStyle(PillStyle()).help("The level YouTube and most streaming services aim for")
                }
                Text("Select a clip to adjust it.").font(.system(size: 11.5)).foregroundStyle(Theme.faint).padding(18)
            }
        }
    }
    private func shape(_ w: Int, _ h: Int, _ short: Int) {
        let k = Double(w) / Double(h); model.matchFirstClip = false
        model.session.edit("Canvas shape") { $0.settings.width = Int((k >= 1 ? Double(short) * k : Double(short)) / 2) * 2; $0.settings.height = Int((k >= 1 ? Double(short) : Double(short) / k) / 2) * 2 }
    }
}
