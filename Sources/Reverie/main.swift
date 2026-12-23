import AppKit
import SwiftUI
import ReverieCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuItemValidation {
    let model = AppModel()
    var window: NSWindow!
    var settings: NSWindow?

    func applicationDidFinishLaunching(_ n: Notification) {
        buildMenu()
        window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1500, height: 920), styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.title = "Reverie"; window.titlebarAppearsTransparent = true; window.titleVisibility = .hidden
        window.appearance = NSAppearance(named: .darkAqua); window.backgroundColor = Theme.NS.window
        window.minSize = CGSize(width: 1080, height: 640); window.isReleasedWhenClosed = false; window.delegate = self
        window.contentView = NSHostingView(rootView: Root(model: model).ignoresSafeArea())
        window.center(); window.setFrameAutosaveName("main")
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        // Finder sends files as events; a project named on the command line arrives as a plain argument.
        if model.showHome, let p = CommandLine.arguments.dropFirst().first(where: { $0.hasSuffix(".reverie") && FileManager.default.fileExists(atPath: $0) }) { model.open(URL(fileURLWithPath: p)) }
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in MainActor.assumeIsolated { self?.key(e) ?? false } ? nil : e }
    }
    func application(_ a: NSApplication, open urls: [URL]) {
        if let p = urls.first(where: { $0.pathExtension == "reverie" }) { model.open(p) } else if !urls.isEmpty { if model.showHome { model.newProject() }; model.importFiles(urls) }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ a: NSApplication) -> Bool { true }
    func applicationShouldTerminate(_ a: NSApplication) -> NSApplication.TerminateReply {
        if case .running = model.session.export {
            let q = NSAlert(); q.messageText = "An export is still running"; q.informativeText = "Quitting now cancels it."; q.addButton(withTitle: "Keep exporting"); q.addButton(withTitle: "Quit")
            if q.runModal() == .alertFirstButtonReturn { return .terminateCancel }
        }
        model.session.saveNow()
        return .terminateNow
    }
    func applicationWillResignActive(_ n: Notification) { model.session.saveNow() }

    // MARK: Single-key shortcuts

    func key(_ e: NSEvent) -> Bool {
        guard e.window === window, window.attachedSheet == nil, !model.showHome, !(window.firstResponder is NSText) else { return false }
        let m = e.modifierFlags.intersection([.command, .option, .control, .shift])
        guard m.isEmpty || m == .shift else { return false }
        let shift = m == .shift, eng = model.engine
        switch e.keyCode {
        case 49: eng.toggle()
        case 123: eng.step(shift ? -10 : -1)
        case 124: eng.step(shift ? 10 : 1)
        case 126: model.jump(-1)
        case 125: model.jump(1)
        case 51, 117: model.delete(ripple: shift ? true : nil)
        case 115: eng.seek(to: 0)
        case 119: eng.seek(to: model.project.duration)
        case 53: if model.cinema { model.cinema = false } else { model.session.selection = []; model.tool = .select; model.selectedMarker = nil }
        default:
            switch e.charactersIgnoringModifiers?.lowercased() {
            case "j": eng.shuttle(-1)
            case "k": eng.pause()
            case "l": eng.shuttle(1)
            case "s": model.split()
            case "q": model.trimToPlayhead(.start)
            case "w": model.trimToPlayhead(.end)
            case "v": model.tool = .select
            case "b": model.tool = .razor
            case "n": model.snapping.toggle(); model.say(model.snapping ? "Snapping on" : "Snapping off")
            case "r": model.ripple.toggle(); model.say(model.ripple ? "Magnetic main track on" : "Magnetic main track off")
            case "m": model.addMarker()
            case "i": model.setIn()
            case "o": model.setOut()
            case "x": model.session.range = nil
            case "f": model.cinema.toggle()
            case "z" where shift: model.fitRequest += 1
            case ",", "<": model.nudge(shift ? -10 : -1)
            case ".", ">": model.nudge(shift ? 10 : 1)
            default: return false
            }
        }
        return true
    }

    // MARK: Menus

    private var editingText: Bool { (window?.firstResponder is NSText) || (NSApp.keyWindow !== window) }
    /// Text fields keep the standard editing commands; the timeline gets them otherwise.
    private func route(_ s: Selector, _ run: () -> Void) { if editingText { NSApp.sendAction(s, to: nil, from: nil) } else { run() } }

    private func buildMenu() {
        let main = NSMenu(), editor: () -> Bool = { [unowned self] in !model.showHome && window?.attachedSheet == nil }
        func menu(_ title: String, _ items: [NSMenuItem]) { let m = NSMenu(title: title); m.items = items; let i = NSMenuItem(); i.submenu = m; main.addItem(i) }
        func item(_ t: String, _ k: String = "", _ mods: NSEvent.ModifierFlags = .command, needsProject: Bool = true, _ run: @escaping () -> Void) -> NSMenuItem {
            MenuItem(t, k, mods, enabled: needsProject ? editor : { true }, run)
        }
        let sep = { NSMenuItem.separator() }
        menu("Reverie", [NSMenuItem(title: "About Reverie", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: ""), sep(), item("Settings…", ",", needsProject: false) { [unowned self] in showSettings() }, sep(),
                         NSMenuItem(title: "Hide Reverie", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h"), sep(), NSMenuItem(title: "Quit Reverie", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")])
        menu("File", [item("New project", "n", needsProject: false) { [unowned self] in model.newProject() }, item("Open…", "o", needsProject: false) { [unowned self] in model.openPanel() }, item("All projects", "0", [.command, .shift]) { [unowned self] in model.goHome() }, sep(),
                      item("Save", "s") { [unowned self] in model.session.saveNow(); model.say("Saved") }, item("Save as…", "s", [.command, .shift]) { [unowned self] in model.saveAs() }, sep(),
                      item("Import media…", "i") { [unowned self] in model.importPanel() }, item("Import subtitles…") { [unowned self] in model.importSRT() }, sep(),
                      item("Export…", "e") { [unowned self] in model.showExport = true }, item("Export subtitles…") { [unowned self] in model.exportSRT() }, item("Save frame as image") { [unowned self] in model.saveFrame() }, sep(),
                      NSMenuItem(title: "Close window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")])
        menu("Edit", [item("Undo", "z", needsProject: false) { [unowned self] in route(Selector(("undo:"))) { if let l = model.session.undo() { model.say("Undid: \(l)") } } }, item("Redo", "z", [.command, .shift], needsProject: false) { [unowned self] in route(Selector(("redo:"))) { if let l = model.session.redo() { model.say("Redid: \(l)") } } }, sep(),
                      item("Cut", "x", needsProject: false) { [unowned self] in route(#selector(NSText.cut(_:))) { model.cut() } }, item("Copy", "c", needsProject: false) { [unowned self] in route(#selector(NSText.copy(_:))) { model.copy() } }, item("Paste", "v", needsProject: false) { [unowned self] in route(#selector(NSText.paste(_:))) { model.paste() } }, item("Paste attributes", "v", [.command, .option]) { [unowned self] in model.pasteAttributes() },
                      item("Duplicate", "d") { [unowned self] in model.duplicate() }, item("Select all", "a", needsProject: false) { [unowned self] in route(#selector(NSText.selectAll(_:))) { model.selectAll() } }, sep(), item("Delete and close gap") { [unowned self] in model.delete(ripple: true) }, item("Delete and leave gap") { [unowned self] in model.delete(ripple: false) }])
        menu("Clip", [item("Split at playhead", "b") { [unowned self] in model.split() }, item("Freeze frame") { [unowned self] in model.freeze() }, item("Reverse") { [unowned self] in model.reverse() }, item("Enable or disable") { [unowned self] in model.toggleEnabled() }, item("Link or unlink sound", "l") { [unowned self] in model.linkToggle() }, sep(),
                      item("Add crossfade", "t") { [unowned self] in model.addTransition(.crossfade) }, item("Add title", "t", [.command, .shift]) { [unowned self] in model.addTitle(TitlePresets.all[0]) }, item("Add adjustment layer") { [unowned self] in model.addAdjustment() }, sep(),
                      item("Stabilise") { [unowned self] in model.stabilise() }, item("Follow subject") { [unowned self] in model.reframe() }, item("Split at scene changes") { [unowned self] in model.detectScenes() }])
        menu("Timeline", [item("Transcribe") { [unowned self] in model.leftTab = .words; model.transcribe() }, item("Remove pauses") { [unowned self] in model.removeSilences() }, item("Remove filler words") { [unowned self] in model.removeFillers() }, item("Add captions") { [unowned self] in model.captions(nil) }, sep(),
                          item("Lower music under speech") { [unowned self] in model.duck() }, item("Mark the beat") { [unowned self] in model.beatMarkers() }, item("Set mix to −14 LUFS") { [unowned self] in model.normalise() }, sep(),
                          item("Add video track") { [unowned self] in model.session.edit("Add track") { $0.addTrack(.video) } }, item("Add audio track") { [unowned self] in model.session.edit("Add track") { $0.addTrack(.audio) } }, item("Record voiceover") { [unowned self] in model.toggleRecording() }])
        menu("View", [item("Zoom in", "=") { [unowned self] in model.zoom *= 1.5 }, item("Zoom out", "-") { [unowned self] in model.zoom /= 1.5 }, item("Fit timeline") { [unowned self] in model.fitRequest += 1 }, sep(), item("Assistant", "/") { [unowned self] in model.showAssistant.toggle() }, item("Large preview") { [unowned self] in model.cinema.toggle() }, sep(), NSMenuItem(title: "Enter full screen", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f").with { $0.keyEquivalentModifierMask = [.command, .control] }])
        let win = NSMenu(title: "Window"); win.items = [NSMenuItem(title: "Minimise", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")]
        let wi = NSMenuItem(); wi.submenu = win; main.addItem(wi); NSApp.windowsMenu = win
        menu("Help", [item("Keyboard shortcuts", "?", [.command]) { [unowned self] in model.showShortcuts = true }])
        NSApp.mainMenu = main
    }
    func validateMenuItem(_ i: NSMenuItem) -> Bool { true }

    private func showSettings() {
        if settings == nil {
            let w = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 560, height: 430), styleMask: [.titled, .closable], backing: .buffered, defer: false)
            w.title = "Settings"; w.isReleasedWhenClosed = false; w.appearance = NSAppearance(named: .darkAqua); w.center(); settings = w
        }
        settings!.contentView = NSHostingView(rootView: SettingsView(model: model))
        settings!.makeKeyAndOrderFront(nil)
    }
}

final class MenuItem: NSMenuItem, NSMenuItemValidation {
    private let run: () -> Void, on: () -> Bool
    init(_ t: String, _ k: String, _ m: NSEvent.ModifierFlags, enabled: @escaping () -> Bool, _ run: @escaping () -> Void) { self.run = run; on = enabled; super.init(title: t, action: #selector(fire), keyEquivalent: k); keyEquivalentModifierMask = m; target = self }
    required init(coder: NSCoder) { fatalError() }
    @objc private func fire() { run() }
    func validateMenuItem(_ i: NSMenuItem) -> Bool { on() }
}
extension NSMenuItem { func with(_ f: (NSMenuItem) -> Void) -> NSMenuItem { f(self); return self } }

let app = NSApplication.shared
let delegate = MainActor.assumeIsolated { AppDelegate() }
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
