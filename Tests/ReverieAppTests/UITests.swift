import Testing
import AppKit
import SwiftUI
import AVFoundation
@testable import Reverie
@testable import ReverieCore

/// Runs the real interface in a window owned by the test process and drives it with real events.
@MainActor final class Stage {
    let model = AppModel(), window: NSWindow
    static let media = URL(fileURLWithPath: ProcessInfo.processInfo.environment["REVERIE_TEST_MEDIA"] ?? "/tmp/reverie-test-media")
    init(size: CGSize = CGSize(width: 1500, height: 920)) {
        NSApplication.shared.setActivationPolicy(.accessory)
        window = NSWindow(contentRect: CGRect(origin: CGPoint(x: 80, y: 60), size: size), styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true; window.titleVisibility = .hidden; window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = NSHostingView(rootView: Root(model: model).ignoresSafeArea())
        window.orderFrontRegardless()
        model.session.autosave = false; model.showHome = false; model.engine.volume = 0
    }
    func close() { model.engine.pause(); window.orderOut(nil); window.contentView = nil }
    func settle(_ ms: Int = 250) async { await model.engine.settle(); try? await Task.sleep(for: .milliseconds(ms)) }

    /// A process may always read its own windows, video layers included.
    func shot(_ name: String) { Self.shot(window.attachedSheet ?? window, name) }
    static func shot(_ window: NSWindow, _ name: String) {
        guard let dir = ProcessInfo.processInfo.environment["REVERIE_SHOTS"] else { return }
        // A locked screen gives blank windows, so draw the views instead; the video picture is missing from these.
        if (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool == true, let v = window.contentView, let r = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
            v.cacheDisplay(in: v.bounds, to: r)
            try? r.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name + ".png")); return
        }
        typealias F = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
        guard let f = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else { return }
        guard let i = unsafeBitCast(f, to: F.self)(.null, 1 << 3, UInt32(window.windowNumber), 1)?.takeRetainedValue() else { return print("no picture of the window") }
        try? ImageFile.write(i, to: URL(fileURLWithPath: dir).appendingPathComponent(name + ".png"), type: .png)
    }
    func add(_ files: [String]) async throws -> [MediaAsset] { try await model.session.importMedia(files.map { Self.media.appendingPathComponent($0) }) }

    var canvas: TimelineCanvas { model.canvas! }
    /// Timeline point for a time and track, in window coordinates.
    func at(_ t: Double, _ track: Int, dy: CGFloat = 0.5) -> CGPoint { canvas.convert(canvas.point(t, track, dy), to: nil) }
    func drag(_ a: CGPoint, _ b: CGPoint, mods: NSEvent.ModifierFlags = [], release: Bool = true, steps: Int = 8) {
        func e(_ t: NSEvent.EventType, _ p: CGPoint) -> NSEvent { NSEvent.mouseEvent(with: t, location: p, modifierFlags: mods, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)! }
        window.sendEvent(e(.leftMouseDown, a))
        for i in 1...steps { let k = CGFloat(i) / CGFloat(steps); window.sendEvent(e(.leftMouseDragged, CGPoint(x: a.x + (b.x - a.x) * k, y: a.y + (b.y - a.y) * k))) }
        if release { window.sendEvent(e(.leftMouseUp, b)) }
    }
    func click(_ p: CGPoint, mods: NSEvent.ModifierFlags = []) { drag(p, p, mods: mods, steps: 1) }
}

@MainActor @Suite(.serialized) struct UITests {
    @Test func looksRight() async throws {
        let s = Stage(); defer { s.close() }
        let m = s.model
        m.showHome = true; await s.settle(500); s.shot("home"); m.showHome = false
        await s.settle(); s.shot("empty")
        let a = try await s.add(["a30.mp4", "k4.mp4", "b30.mp4", "still.png", "voice.wav", "beat.m4a"])
        for x in a[0...3] { m.engine.seek(to: m.project.duration); m.add(x) }
        m.engine.seek(to: 0); m.add(a[4])
        m.addTransition(.crossfade, to: m.project.videoTracks[0].clips[1].id); m.engine.pause()
        m.engine.seek(to: 2); m.addTitle(TitlePresets.find("lowerThird")!)
        m.engine.seek(to: 4); m.fitRequest += 1
        try await Task.sleep(for: .seconds(1.2)); await s.settle(); s.shot("editor")
        m.session.selection = [m.project.videoTracks[0].clips[0].id]; m.apply(Looks.find("tealOrange")); m.inspectorTab = .color; m.leftTab = .effects
        try await Task.sleep(for: .seconds(1.2)); s.shot("colour")
        m.leftTab = .words; m.inspectorTab = .effects; try await m.session.transcribeTimeline(); _ = try SmartEdits.addCaptions(m.session, preset: CaptionPresets.find("bold"))
        m.engine.seek(to: 1.2); await s.settle(600); s.shot("captions")
        m.leftTab = .titles; m.session.selection = Set(m.project.audioTracks.flatMap(\.clips).prefix(1).map(\.id)); await s.settle(400); s.shot("audio")
        m.showExport = true; await s.settle(700); s.shot("export"); if let q = s.window.attachedSheet { s.window.endSheet(q) }; m.showExport = false
    }

    @Test func timelineGestures() async throws {
        let s = Stage(); defer { s.close() }
        let m = s.model, a = try await s.add(["a30.mp4", "b30.mp4"])
        m.add(a[0]); m.engine.seek(to: 12); m.add(a[1]); await s.settle()
        s.canvas.fit(); await s.settle(50)
        func main() -> [Clip] { m.project.videoTracks[0].clips }
        let first = main()[0].id, second = main()[1].id
        #expect(main().map(\.start) == [0, 12] && m.project.duration == 20)
        #expect(m.project.settings.width == 1920 && m.project.settings.fps == 30, "the canvas takes the first clip's format")

        s.click(s.at(6, 0)); #expect(m.session.selection == Set(m.project.linked(first)), "clicking picks picture and sound")
        s.drag(s.at(11.99, 0), s.at(8, 0)); await s.settle(30)
        #expect(abs(m.project.clip(first)!.end - 8) < 0.2 && m.project.clip(second)!.start == m.project.clip(first)!.end, "trimming on the magnetic track closes the gap")
        m.session.undo(); #expect(main().map(\.start) == [0, 12])
        s.drag(s.at(11.99, 0), s.at(8, 0), mods: .command); #expect(m.project.clip(second)!.start == 12, "Command keeps the gap"); m.session.undo()

        s.drag(s.at(15, 0), s.at(2, 0)); #expect(main().map(\.id) == [second, first] && m.project.duration == 20, "dragging reorders"); m.session.undo()
        s.drag(s.at(15, 0), s.at(15, 0, dy: -0.6)); #expect(m.project.videoTracks.count == 2 && m.project.videoTracks[1].clips.first?.id == second, "dragging above adds a track"); m.session.undo()
        s.drag(s.at(15, 0), s.at(19.9, 0), mods: .option); #expect(m.project.allClips.count == 4, "Option copies: \(m.project.allClips.count)"); m.session.undo(); #expect(main().map(\.start) == [0, 12])

        s.drag(s.at(14, 0), s.at(13, 0), mods: [.option, .command]); #expect(m.project.clip(second)!.sourceIn == 0, "a clip using all its footage can't slip")
        s.drag(s.at(19.99, 0), s.at(17, 0)); s.drag(s.at(14, 0), s.at(13, 0), mods: [.option, .command])
        let slipped = m.project.clip(second)!
        #expect(abs(slipped.sourceIn - 1) < 0.1 && slipped.start == 12 && abs(slipped.end - 17) < 0.2, "slipping changes the footage, not the clip's place: \(slipped.sourceIn) \(slipped.start) \(slipped.end)")
        m.session.undo(); m.session.undo(); #expect(main().map(\.start) == [0, 12] && m.project.duration == 20)
        m.tool = .razor; s.click(s.at(3, 0)); m.tool = .select
        #expect(main().count == 3 && abs(main()[1].start - 3) < 0.1 && m.project.audioTracks[0].clips.count == 2, "the blade cuts picture and sound")
        let bed = main()[1].id
        s.click(s.at(5, 0)); #expect(m.session.selection.contains(bed)); m.delete()
        #expect(main().count == 2 && abs(m.project.duration - 11) < 0.1, "delete closes the gap"); #expect(m.project.problems().isEmpty)

        let before = m.session.playhead
        s.drag(s.canvas.convert(CGPoint(x: s.canvas.point(4, 0, 0).x, y: 8), to: nil), s.canvas.convert(CGPoint(x: s.canvas.point(6, 0, 0).x, y: 8), to: nil)); await s.settle(30)
        #expect(m.session.playhead != before && abs(m.session.playhead - 6) < 0.15, "dragging the ruler scrubs: \(m.session.playhead)")
        s.drag(s.at(10.8, 0, dy: 1.15), s.at(0.2, 0, dy: 0.2)); #expect(m.session.selection.count == 3, "a marquee selects everything it touches")
        m.session.selection = []; s.click(s.at(10.9, 1, dy: 2.5)); #expect(m.session.selection.isEmpty)
    }

    @Test func viewerHandles() async throws {
        let s = Stage(); defer { s.close() }
        let m = s.model, a = try await s.add(["a30.mp4"])
        m.add(a[0]); m.engine.seek(to: 2); await s.settle()
        func find(_ v: NSView) -> ViewerCanvas? { v as? ViewerCanvas ?? v.subviews.lazy.compactMap(find).first }
        let v = find(s.window.contentView!)!, id = m.project.videoTracks[0].clips[0].id, f = v.frameRect
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { v.convert(CGPoint(x: f.minX + f.width * x, y: f.minY + f.height * y), to: nil) }
        m.session.selection = []
        s.click(p(0.5, 0.5)); #expect(m.session.selection.contains(id), "clicking the picture selects its clip")
        s.drag(p(1, 1), p(0.75, 0.75)); #expect(abs(m.project.clip(id)!.transform.scale - 0.5) < 0.03, "corner handle scales: \(m.project.clip(id)!.transform.scale)")
        s.drag(p(0.5, 0.5), p(0.7, 0.4)); let t = m.project.clip(id)!.transform; #expect(abs(t.x - 0.2) < 0.02 && abs(t.y + 0.1) < 0.02, "dragging moves: \(t.x), \(t.y)")
        await s.settle(); s.shot("handles")
        m.session.undo(); m.session.undo(); #expect(m.project.clip(id)!.transform == ReverieCore.Transform(), "each drag is one undo step")
        m.engine.play(); try await Task.sleep(for: .milliseconds(800)); #expect(m.session.playhead > 2.2); s.shot("playing"); m.engine.pause()
    }

    @Test func staysFastOnBigTimelines() async throws {
        let s = Stage(); defer { s.close() }
        let m = s.model, a = try await s.add(["a30.mp4", "voice.wav"])
        try m.session.edit("Many") { p in
            for i in 0..<1500 { try p.place(asset: a[0], at: Double(i) * 2, track: p.videoTracks[0].id, sourceIn: Double(i % 9), duration: 2) }
            let t = p.addTrack(.video); for i in 0..<1000 { var x = TextContent(); x.text = "Caption \(i)"; x.isCaption = true; try p.insert(Clip(.text(x), start: Double(i) * 3, duration: 2.5), track: t) }
        }
        await s.settle(400)
        for pps in [1.0, 20, 200] { m.zoom = pps; s.canvas.setZoom(pps); try await Task.sleep(for: .milliseconds(500)); s.canvas.display(); var w = 0.0; for _ in 0..<10 { s.canvas.needsDisplay = true; s.canvas.display(); w = max(w, s.canvas.lastDraw) }; print("timeline draw at \(Int(pps)) pt/s with 4,000 clips: \(String(format: "%.1f", w * 1000)) ms"); #expect(w < 0.02) }
        let t0 = CACurrentMediaTime(); m.session.edit("x") { p in p.tracks[0].clips[3].grade.exposure = 0.5 }; let e = CACurrentMediaTime() - t0
        print("one edit with 4,000 clips: \(String(format: "%.1f", e * 1000)) ms"); #expect(e < 0.1)
        s.shot("big")
    }
}

/// Scripted model, so the chat can be exercised without an account.
private final class FakeModel: ChatProvider, @unchecked Sendable {
    var turns: [(text: String, calls: [(String, JSONValue)])]
    init(_ t: [(String, [(String, JSONValue)])]) { turns = t.map { (text: $0.0, calls: $0.1) } }
    func addUser(_ text: String) {}
    func addResults(_ results: [(call: ToolCall, output: ToolOutput)]) {}
    func turn(_ emit: @escaping @Sendable (StreamEvent) -> Void) async throws -> Turn {
        let t = turns.removeFirst(); emit(.text(t.text))
        return Turn(stop: t.calls.isEmpty ? .done : .tools, calls: t.calls.enumerated().map { ToolCall(id: "c\($0.offset)\(turns.count)", name: $0.element.0, arguments: $0.element.1, rawArguments: "") })
    }
}

private final class FakeDrag: NSObject, NSDraggingInfo {
    let draggingPasteboard = NSPasteboard(name: NSPasteboard.Name("reverie-test-\(UUID())")), draggingLocation: NSPoint, draggingDestinationWindow: NSWindow?
    init(_ at: NSPoint, _ w: NSWindow) { draggingLocation = at; draggingDestinationWindow = w; super.init(); draggingPasteboard.clearContents() }
    var draggingSourceOperationMask: NSDragOperation { .copy }
    var draggedImageLocation: NSPoint { .zero }
    var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 1 }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    var draggingFormation: NSDraggingFormation = .none
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions = [], for view: NSView?, classes: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:], using block: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    func resetSpringLoading() {}
}

@MainActor @Suite(.serialized) struct AppBehaviourTests {
    @Test func dropsLandWhereAimed() async throws {
        let s = Stage(); defer { s.close() }
        let m = s.model, a = try await s.add(["a30.mp4", "beat.m4a"])
        func drop(_ at: CGPoint, _ fill: (NSPasteboard) -> Void) -> Bool { let d = FakeDrag(at, s.window); fill(d.draggingPasteboard); _ = s.canvas.draggingUpdated(d); defer { d.draggingPasteboard.releaseGlobally() }; return s.canvas.performDragOperation(d) }
        #expect(drop(s.at(0, 0)) { $0.setString("reverie:asset:\(a[0].id)", forType: .string) }); await s.settle(); s.canvas.fit()
        #expect(m.project.videoTracks[0].clips.count == 1 && m.project.audioTracks[0].clips.count == 1)
        #expect(drop(s.at(5, 1, dy: 1.6)) { $0.setString("reverie:asset:\(a[1].id)", forType: .string) })
        #expect(m.project.audioTracks.count == 2 && abs(m.project.audioTracks[1].clips[0].start - 5) < 0.2, "sound lands at the drop point on a free track")
        #expect(drop(s.at(3, 0)) { $0.setString("reverie:look:noir", forType: .string) }); #expect(m.project.videoTracks[0].clips[0].look == "noir")
        #expect(drop(s.at(2, 0)) { $0.setString("reverie:title:callout", forType: .string) }); #expect(m.project.videoTracks.count == 2 && abs(m.project.videoTracks[1].clips[0].start - 2) < 0.2)
        m.engine.seek(to: 6); m.session.selection = []; m.split()
        #expect(drop(s.at(6.4, 0)) { $0.setString("reverie:transition:iris", forType: .string) }); #expect(m.project.videoTracks[0].clips[1].transitionIn?.kind == .iris)
        #expect(drop(s.at(11, 0, dy: -0.4)) { $0.writeObjects([Stage.media.appendingPathComponent("still.png") as NSURL]) })
        for _ in 0..<100 where !m.project.assets.contains(where: { $0.name == "still.png" }) || !m.project.allClips.contains(where: { $0.name == "still.png" }) { try await Task.sleep(for: .milliseconds(20)) }
        #expect(m.project.allClips.contains { $0.name == "still.png" }, "files dropped from Finder are imported and placed"); #expect(m.project.problems().isEmpty)
    }

    @Test func keyboardAndMenus() async throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let d = AppDelegate(); d.applicationDidFinishLaunching(Notification(name: .init("x"))); defer { d.model.engine.pause(); d.window.orderOut(nil) }
        let m = d.model; m.session.autosave = false; m.showHome = false; m.engine.volume = 0
        let a = try await m.session.importMedia([Stage.media.appendingPathComponent("a30.mp4")]); m.add(a[0]); await m.engine.settle(); d.window.makeFirstResponder(nil)
        func press(_ c: String, _ code: UInt16 = 0, _ mods: NSEvent.ModifierFlags = []) -> Bool { d.key(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods, timestamp: 0, windowNumber: d.window.windowNumber, context: nil, characters: c, charactersIgnoringModifiers: c, isARepeat: false, keyCode: code)!) }
        m.engine.seek(to: 4); m.session.selection = []
        #expect(press("s") && m.project.videoTracks[0].clips.count == 2)
        #expect(press("", 124) && abs(m.session.playhead - 4 - 1 / 30.0) < 1e-6); #expect(press("", 123, .shift) && m.session.playhead < 3.8)
        #expect(press("", 126) && m.session.playhead == 0); #expect(press("", 125) && m.session.playhead == 4)
        m.engine.seek(to: 5); #expect(press("q") && abs(m.project.duration - 11) < 1e-6 && m.session.playhead == 4, "Q trims up to the playhead and closes the gap")
        m.engine.seek(to: 6); #expect(press("w") && abs(m.project.duration - 6) < 1e-6)
        #expect(press("i")); m.engine.seek(to: 6); #expect(press("o")); #expect(press("x") && m.session.range == nil); #expect(press("m") && m.project.markers.count == 1)
        m.session.selection = [m.project.videoTracks[0].clips[0].id]; #expect(press("", 51) && abs(m.project.duration - 2) < 1e-6)
        #expect(press(" ", 49) && m.engine.isPlaying); #expect(press("k") && !m.engine.isPlaying); #expect(press("j")); #expect(press("k")); #expect(!press("s", 1, .command), "Command keys go to the menus")
        // Every menu shortcut is unique.
        func all(_ n: NSMenu) -> [NSMenuItem] { n.items.flatMap { [$0] + ($0.submenu.map(all) ?? []) } }
        let keys = all(NSApp.mainMenu!).filter { !$0.keyEquivalent.isEmpty }.map { "\($0.keyEquivalentModifierMask.rawValue)-\($0.keyEquivalent)" }
        #expect(Set(keys).count == keys.count, "\(keys)"); #expect(keys.count > 25)
        m.showHome = true; #expect(!press("s"), "no editing keys on the start screen")
    }

    @Test func projectsSaveAndReopen() async throws {
        let s = Stage(); defer { s.close() }
        let m = s.model
        m.newProject(width: 1080, height: 1920); m.session.autosave = true
        let url = m.session.fileURL!; defer { try? FileManager.default.removeItem(at: url) }
        let a = try await s.add(["a30.mp4"]); m.add(a[0]); m.apply(Looks.find("vivid")); m.addTitle(TitlePresets.all[0]); m.addMarker(); m.session.saveNow()
        let saved = m.project
        #expect(saved.settings.width == 1080, "a chosen shape isn't replaced by the first clip's")
        m.newProject(); let other = m.session.fileURL!; defer { try? FileManager.default.removeItem(at: other) }
        #expect(m.project.allClips.isEmpty && other != url)
        m.open(url); #expect(m.project == saved && !m.session.canUndo); #expect(m.recents.contains { $0.resolvingSymlinksInPath().path == url.resolvingSymlinksInPath().path }, "\(url.path) in \(m.recents.map(\.path))")
    }

    @Test func chatShowsItsWork() async throws {
        let s = Stage(); defer { s.close() }
        let m = s.model, a = try await s.add(["a30.mp4", "b30.mp4"])
        m.agent.makeProvider = { FakeModel([("I’ll build the sequence first.", [("add_clips", ["clips": [["asset_id": .string(a[0].id), "source_out": 4], ["asset_id": .string(a[1].id), "source_out": 3]]]), ("set_transition", ["all_cuts": true, "kind": "crossfade"])]), ("", [("add_text", ["text": "Hello", "start": 0.5, "preset": "title"]), ("split", ["times": [99]]), ("view_timeline", ["times": [1]])]), ("Done. Two clips with a **crossfade** and an opening title.", [])]) }
        m.showAssistant = true
        m.agent.send("Make a short opener with a title"); await m.agent.wait(); m.session.selection = []; m.canvas?.fit(); m.engine.seek(to: 1.5); await s.settle(500)
        #expect(m.agent.entries.count == 2 && m.agent.entries[1].error == nil && m.agent.entries[1].parts.count == 7, "\(m.agent.entries[1].parts.count)")
        #expect(m.project.allClips.count >= 4 && m.project.duration == 7); s.shot("chat")
        #expect(m.session.undo()?.hasPrefix("AI:") == true && m.project.allClips.isEmpty)
    }

    /// The connect card in each state, and Settings. The accounts shown are made up.
    @Test func soundsKeyWordsAndFixes() async throws {
        let s = Stage(); defer { s.close() }
        let m = s.model, copy = FileManager.default.temporaryDirectory.appendingPathComponent("voice-\(UUID().uuidString).wav")
        try FileManager.default.copyItem(at: Stage.media.appendingPathComponent("voice.wav"), to: copy); defer { try? FileManager.default.removeItem(at: copy) }
        m.add(try await m.session.importMedia([copy])[0])
        m.leftTab = .sounds; await s.settle(); s.shot("sounds")
        m.engine.seek(to: 1.5); m.add(SoundLibrary.find("pop")!); m.add(SoundLibrary.find("curious")!)
        for _ in 0..<100 where m.project.audioTracks.count < 3 { try await Task.sleep(for: .milliseconds(100)) }
        let fx = m.project.audioTracks.first { $0.name == "Sound effects" }, music = m.project.audioTracks.first { $0.name == "Music" }
        #expect(abs((fx?.clips.first?.start ?? 0) - 1.5) < 0.05 && music?.clips.first?.start == 0, "effects land at the playhead, music at the start")
        try await m.session.transcribeTimeline(); _ = try SmartEdits.addCaptions(m.session, preset: CaptionPresets.find("bold"))
        let words = CaptionBuilder.timelineWords(m.project) { m.session.transcripts[$0.id] }, i = words.firstIndex { $0.word.text.contains("Apple") }!
        m.fixWords([(words[i].clipID, words[i].index), (words[i + 1].clipID, words[i + 1].index)], "Metal")
        let shown = m.project.allClips.filter(\.isCaption).compactMap(\.text?.text).joined(separator: " ")
        #expect(shown.contains("on Metal") && !shown.contains("Apple"), "\(shown)")
        let c = m.project.allClips.first { $0.isCaption }!
        m.session.edit("color") { p in p.update([c.id]) { q in if var t = q.text { t.words[0].color = RGBA(0.3, 0.9, 1); q.text = t } } }
        m.session.selection = [c.id]; m.inspectorTab = .text; m.leftTab = .words; m.engine.seek(to: c.start + c.duration * 0.7); await s.settle(500); s.shot("keywords")
    }
    @Test func signInLooksRight() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ui-\(UUID().uuidString)"); try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true); defer { try? FileManager.default.removeItem(at: dir) }
        func program(_ n: String, _ body: String) -> URL { let u = dir.appendingPathComponent(n); FileManager.default.createFile(atPath: u.path, contents: Data(body.utf8), attributes: [.posixPermissions: 0o755]); return u }
        let signedIn = program("in", "#!/bin/sh\necho '{\"loggedIn\":true,\"email\":\"you@example.com\",\"subscriptionType\":\"pro\"}'\n")
        let signedOut = program("out", "#!/bin/sh\nif [ \"$2\" = login ]; then sleep 20; fi\necho '{\"loggedIn\":false}'\n")
        func card(_ name: String, _ programs: [AIProviderKind: URL], signIn: Bool = false) async {
            let agent = Agent(session: EditorSession(), accounts: Accounts(programs: programs) { _ in })
            let w = NSWindow(contentRect: CGRect(x: 80, y: 80, width: 330, height: 330), styleMask: [.titled], backing: .buffered, defer: false); w.isReleasedWhenClosed = false
            w.appearance = NSAppearance(named: .darkAqua); w.contentView = NSHostingView(rootView: ConnectCard(agent: agent, provider: .claude).frame(width: 330, height: 330, alignment: .top).background(Theme.panel)); w.orderFront(nil)
            for _ in 0..<100 where agent.accounts.status[.claude] == nil { try? await Task.sleep(for: .milliseconds(20)) }
            if signIn { agent.accounts.signIn(.claude) {} }
            try? await Task.sleep(for: .milliseconds(400)); Stage.shot(w, name); agent.accounts.cancelSignIn(); w.close()
        }
        await card("connect-signed-in", [.claude: signedIn]); await card("connect-signed-out", [.claude: signedOut]); await card("connect-missing", [:]); await card("connect-waiting", [.claude: signedOut], signIn: true)
        let s = Stage(); defer { s.close() }
        let w = NSWindow(contentRect: CGRect(x: 80, y: 80, width: 560, height: 680), styleMask: [.titled], backing: .buffered, defer: false); w.isReleasedWhenClosed = false
        w.appearance = NSAppearance(named: .darkAqua); w.contentView = NSHostingView(rootView: SettingsView(model: s.model)); w.orderFront(nil)
        for _ in 0..<200 where s.model.agent.accounts.status.count < 2 { try? await Task.sleep(for: .milliseconds(20)) }
        await s.settle(300); if ProcessInfo.processInfo.environment["REVERIE_SHOW_ACCOUNT"] == "1" { Stage.shot(w, "settings") }; w.close()
        #expect(s.model.agent.accounts.status.count == 2)
    }
}
