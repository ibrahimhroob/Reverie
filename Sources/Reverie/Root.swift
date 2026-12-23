import SwiftUI
import AppKit
import ReverieCore

struct Root: View {
    @Bindable var model: AppModel
    var body: some View {
        ZStack {
            if model.showHome { Home(model: model) } else { EditorLayout(model: model) }
            VStack { Spacer(); feedback }.allowsHitTesting(false)
        }
        .background(Theme.window).foregroundStyle(Theme.text).preferredColorScheme(.dark).tint(Theme.accent)
        .sheet(isPresented: $model.showExport) { ExportSheet(model: model) }
        .sheet(isPresented: $model.showShortcuts) { Shortcuts { model.showShortcuts = false } }
    }
    @ViewBuilder private var feedback: some View {
        VStack(spacing: 8) {
            if let a = model.session.activity { HStack(spacing: 8) { ProgressView().controlSize(.small); Text(a) }.modifier(Bubble()) }
            if let t = model.toast { HStack(spacing: 8) { if t.isError { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.accent) }; Text(t.text).fixedSize(horizontal: false, vertical: true) }.modifier(Bubble()).transition(.opacity) }
        }.frame(maxWidth: 460).padding(.bottom, 18).animation(.easeOut(duration: 0.2), value: model.toast)
    }
    private struct Bubble: ViewModifier { func body(content: Content) -> some View { content.font(.system(size: 12.5)).padding(.horizontal, 14).padding(.vertical, 9).background(RoundedRectangle(cornerRadius: 9).fill(Color(white: 0.17))).overlay(RoundedRectangle(cornerRadius: 9).stroke(Color.white.opacity(0.12))).shadow(color: .black.opacity(0.4), radius: 10, y: 4) } }
}

struct EditorLayout: View {
    let model: AppModel
    var body: some View {
        VStack(spacing: 0) {
            if !model.cinema { TopBar(model: model); line }
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    Split(vertical: true, key: "timelineHeight", initial: 300, range: 150...620, hidden: model.cinema) {
                        HStack(spacing: 0) {
                            if !model.cinema { Library(model: model).frame(width: 264); vline }
                            Viewer(model: model).frame(minWidth: 320)
                            if !model.cinema { vline; Inspector(model: model).frame(width: 286) }
                        }
                    } second: { VStack(spacing: 0) { TimelineBar(model: model); line; TimelineView(model: model) }.background(Theme.window) }
                }
                if model.showAssistant, !model.cinema { vline; Assistant(model: model).frame(width: 312) }
            }
        }
    }
    private var line: some View { Rectangle().fill(Theme.line).frame(height: 1) }
    private var vline: some View { Rectangle().fill(Theme.line).frame(width: 1) }
}

/// Two stacked panes with a draggable divider; remembers the lower pane's height.
struct Split<A: View, B: View>: View {
    let key: String, range: ClosedRange<CGFloat>, hidden: Bool
    @ViewBuilder let first: A
    @ViewBuilder let second: B
    @UIState private var size: CGFloat
    @UIState private var start: CGFloat?
    init(vertical: Bool, key: String, initial: CGFloat, range: ClosedRange<CGFloat>, hidden: Bool, @ViewBuilder _ first: () -> A, @ViewBuilder second: () -> B) {
        self.key = key; self.range = range; self.hidden = hidden; self.first = first(); self.second = second()
        _size = UIState(initialValue: (UserDefaults.standard.object(forKey: key) as? Double).map { CGFloat($0) } ?? initial)
    }
    var body: some View {
        GeometryReader { g in
            let h = size.clamped(range.lowerBound, max(range.lowerBound, min(range.upperBound, g.size.height - 220)))
            VStack(spacing: 0) {
                first.frame(height: hidden ? g.size.height : g.size.height - h - 1)
                if !hidden {
                    Rectangle().fill(Theme.line).frame(height: 1).overlay(Color.clear.frame(height: 9).contentShape(Rectangle())
                        .onHover { $0 ? NSCursor.resizeUpDown.set() : NSCursor.arrow.set() }
                        .gesture(DragGesture(coordinateSpace: .global).onChanged { d in if start == nil { start = h }; size = (start! - d.translation.height).clamped(range.lowerBound, range.upperBound) }.onEnded { _ in start = nil; UserDefaults.standard.set(Double(size), forKey: key) }))
                        .zIndex(1)
                    second.frame(height: h)
                }
            }
        }
    }
}

struct TopBar: View {
    let model: AppModel
    var body: some View {
        let s = model.session
        ZStack {
            Text(s.project.name).font(.system(size: 12.5, weight: .medium)).foregroundStyle(Theme.dim).lineLimit(1).frame(maxWidth: 320)
            HStack(spacing: 4) {
                Color.clear.frame(width: 74)   // window buttons
                IconButton("house", "All projects") { model.goHome() }
                IconButton("arrow.uturn.backward", "Undo (⌘Z)") { s.undo() }.disabled(!s.canUndo)
                IconButton("arrow.uturn.forward", "Redo (⇧⌘Z)") { s.redo() }.disabled(!s.canRedo)
                Spacer()
                if case .running(let f, _, _) = s.export, !model.showExport { Button { model.showExport = true } label: { HStack(spacing: 6) { ProgressView(value: f).frame(width: 60).tint(Theme.accent); Text("\(Int(f * 100))%").font(.system(size: 11).monospacedDigit()) } }.buttonStyle(.plain).help("Exporting") }
                IconButton("sparkles", "Assistant (⌘/)", active: model.showAssistant) { model.showAssistant.toggle() }
                Button { model.showExport = true } label: { Label("Export", systemImage: "square.and.arrow.up") }.buttonStyle(PillStyle(primary: true)).disabled(s.project.duration == 0).help("Export (⌘E)")
            }
        }.padding(.horizontal, 10).frame(height: 44).background(Theme.panel).background(DragArea())
    }
}
/// Lets the custom title bar move the window.
struct DragArea: NSViewRepresentable {
    final class V: NSView { override var mouseDownCanMoveWindow: Bool { true }; override func mouseDown(with e: NSEvent) { if e.clickCount == 2 { window?.performZoom(nil) } else { window?.performDrag(with: e) } } }
    func makeNSView(context: Context) -> V { V() }
    func updateNSView(_ v: V, context: Context) {}
}

struct TimelineBar: View {
    @Bindable var model: AppModel
    var body: some View {
        let has = !model.session.selection.isEmpty
        HStack(spacing: 2) {
            IconButton("cursorarrow", "Select (V)", active: model.tool == .select) { model.tool = .select }
            IconButton("scissors", "Blade (B)", active: model.tool == .razor) { model.tool = model.tool == .razor ? .select : .razor }
            gap
            IconButton("square.split.2x1", "Split at the playhead (S)") { model.split() }
            IconButton("arrow.left.to.line", "Trim start to the playhead (Q)") { model.trimToPlayhead(.start) }
            IconButton("arrow.right.to.line", "Trim end to the playhead (W)") { model.trimToPlayhead(.end) }
            IconButton("trash", "Delete (⌫)") { model.delete() }.disabled(!has && model.selectedMarker == nil)
            gap
            IconButton("snowflake", "Freeze frame at the playhead") { model.freeze() }
            IconButton("bookmark", "Add marker (M)") { model.addMarker() }
            Spacer()
            IconButton("rectangle.compress.vertical", "Magnetic main track: edits close and open gaps (R)", active: model.ripple) { model.ripple.toggle() }.rotationEffect(.degrees(90))
            IconButton("dot.squareshape.split.2x2", "Snapping (N)", active: model.snapping) { model.snapping.toggle() }
            gap
            IconButton("minus.magnifyingglass", "Zoom out (⌘−)", size: 12) { model.zoom /= 1.5 }
            Slider(value: Binding(get: { log2(max(0.05, model.zoom)) }, set: { model.zoom = pow(2, $0) }), in: -4...10).controlSize(.mini).frame(width: 110).accessibilityLabel("Timeline zoom")
            IconButton("plus.magnifyingglass", "Zoom in (⌘+)", size: 12) { model.zoom *= 1.5 }
            IconButton("arrow.left.and.right.square", "Fit the whole timeline (⇧Z)") { model.fitRequest += 1 }
        }.padding(.horizontal, 10).frame(height: 38).background(Theme.panel)
    }
    private var gap: some View { Rectangle().fill(Theme.line).frame(width: 1, height: 18).padding(.horizontal, 6) }
}

struct Home: View {
    let model: AppModel
    private let shapes: [(String, String, Int?, Int?)] = [("Match first clip", "Uses your footage’s size", nil, nil), ("Landscape 16:9", "YouTube, TV", 1920, 1080), ("Vertical 9:16", "Reels, Shorts, TikTok", 1080, 1920), ("Square 1:1", "Feeds", 1080, 1080)]
    var body: some View {
        VStack(alignment: .leading, spacing: 26) {
            HStack { Text("Reverie").font(.system(size: 26, weight: .bold)); Spacer(); Button("Open…") { model.openPanel() }.buttonStyle(PillStyle()) }
            VStack(alignment: .leading, spacing: 10) {
                Text("New project").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.dim)
                HStack(spacing: 12) {
                    ForEach(shapes, id: \.0) { t, d, w, h in
                        Button { model.newProject(width: w, height: h) } label: {
                            VStack(spacing: 10) {
                                let a = Double(w ?? 16) / Double(h ?? 9)
                                ZStack { RoundedRectangle(cornerRadius: 4).stroke(Theme.accent, style: StrokeStyle(lineWidth: 1.5, dash: w == nil ? [4, 3] : [])).frame(width: a >= 1 ? 54 : 54 * a, height: a >= 1 ? 54 / a : 54); if w == nil { Image(systemName: "plus").foregroundStyle(Theme.accent) } }.frame(height: 58)
                                VStack(spacing: 2) { Text(t).font(.system(size: 12.5, weight: .semibold)); Text(d).font(.system(size: 11)).foregroundStyle(Theme.faint) }
                            }.frame(width: 168, height: 128).background(RoundedRectangle(cornerRadius: 10).fill(Theme.panel)).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }
            }
            VStack(alignment: .leading, spacing: 10) {
                Text("Recent").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.dim)
                if model.recents.isEmpty { Text("Projects you make will appear here.").font(.system(size: 12.5)).foregroundStyle(Theme.faint) }
                ScrollView { LazyVGrid(columns: [GridItem(.adaptive(minimum: 190), spacing: 14)], spacing: 16) { ForEach(model.recents, id: \.path) { Card(model: model, url: $0) } } }
            }
        }
        .padding(.horizontal, 48).padding(.top, 54).padding(.bottom, 24).frame(maxWidth: 1000, maxHeight: .infinity, alignment: .topLeading).frame(maxWidth: .infinity)
        .background(DragArea().frame(maxHeight: .infinity))
        .dropDestination(for: URL.self) { u, _ in if let p = u.first(where: { $0.pathExtension == "reverie" }) { model.open(p) } else { model.newProject(); model.importFiles(u) }; return true }
    }
    private struct Card: View {
        let model: AppModel, url: URL
        @UIState private var info: (name: String, duration: Double, image: CGImage?)?
        var body: some View {
            Button { model.open(url) } label: {
                VStack(alignment: .leading, spacing: 6) {
                    ZStack { RoundedRectangle(cornerRadius: 8).fill(Theme.panel); if let i = info?.image { Image(decorative: i, scale: 1).resizable().aspectRatio(contentMode: .fit) } else { Image(systemName: "film").font(.system(size: 20, weight: .light)).foregroundStyle(Theme.faint) } }.aspectRatio(16 / 9, contentMode: .fit).clipShape(RoundedRectangle(cornerRadius: 8))
                    Text(info?.name ?? url.deletingPathExtension().lastPathComponent).font(.system(size: 12.5, weight: .medium)).lineLimit(1)
                    Text(info.map { formatClock($0.duration) } ?? " ").font(.system(size: 11)).foregroundStyle(Theme.faint)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
            .contextMenu { Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }; Button("Move to Trash", role: .destructive) { try? FileManager.default.trashItem(at: url, resultingItemURL: nil); model.refreshRecents() } }
            .task(id: url) {
                guard let d = try? Data(contentsOf: url), let p = try? Project.load(d) else { return }
                info = (p.name, p.duration, nil)
                if p.duration > 0, let f = try? await FrameGrabber.frame(p, at: min(p.duration / 3, 3), maxDimension: 480) { info?.image = f }
            }
        }
    }
}

struct Shortcuts: View {
    let close: () -> Void
    private let rows: [(String, String)] = [("Space", "Play or pause"), ("J  K  L", "Shuttle back, pause, forward"), ("←  →", "Step one frame (⇧ for ten)"), ("↑  ↓", "Previous or next edit"), ("S", "Split at the playhead"), ("Q  W", "Trim start or end to the playhead"), ("⌫", "Delete (⇧ always closes the gap)"), ("V  B", "Select tool, blade tool"), ("N  R", "Snapping, magnetic main track"), ("M", "Add marker"), ("I  O  X", "Set in, set out, clear"), (",  .", "Nudge selected clips one frame"), ("⌘D", "Duplicate"), ("⌘L", "Link or unlink sound"), ("⌥-drag", "Copy a clip"), ("⌘-drag", "Ignore the magnetic track"), ("⌥⌘-drag", "Slip footage inside a clip"), ("⌃-drag", "Ignore snapping"), ("⌘+  ⌘−  ⇧Z", "Zoom in, out, fit"), ("F", "Large preview"), ("⌘/", "Assistant"), ("⌘E", "Export")]
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Keyboard shortcuts").font(.system(size: 16, weight: .semibold))
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], alignment: .leading, spacing: 9) { ForEach(rows, id: \.0) { k, t in HStack(spacing: 10) { Text(k).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(Theme.accent).frame(width: 84, alignment: .leading); Text(t).font(.system(size: 12)).foregroundStyle(Theme.dim); Spacer() } } }
            HStack { Spacer(); Button("Done", action: close).buttonStyle(PillStyle(primary: true)).keyboardShortcut(.defaultAction) }
        }.padding(22).frame(width: 640).background(Theme.panel).foregroundStyle(Theme.text)
    }
}
