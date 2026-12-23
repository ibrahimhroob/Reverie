import SwiftUI
import AVFoundation
import UniformTypeIdentifiers
import ReverieCore

struct Toast: Equatable { var text: String; var isError: Bool; var id = UUID() }

/// App-level state and every user action. Views call these; the project itself lives in `EditorSession`.
@MainActor @Observable
final class AppModel {
    enum Tool { case select, razor }
    enum LeftTab: String, CaseIterable { case media = "Media", titles = "Titles", sounds = "Sounds", effects = "Effects", words = "Words"
        var icon: String { switch self { case .media: "photo.on.rectangle"; case .titles: "textformat"; case .sounds: "music.note"; case .effects: "wand.and.stars"; case .words: "captions.bubble" } }
    }
    enum InspectorTab: String, CaseIterable { case video = "Video", color = "Colour", effects = "Effects", audio = "Audio", text = "Text" }

    let session = EditorSession()
    let engine: PlayerEngine
    let agent: Agent
    var showHome = true
    var leftTab = LeftTab.media
    var inspectorTab = InspectorTab.video
    var showAssistant = UserDefaults.standard.object(forKey: "assistant") as? Bool ?? true { didSet { UserDefaults.standard.set(showAssistant, forKey: "assistant") } }
    var showExport = false
    var showShortcuts = false
    var cinema = false
    var tool = Tool.select
    var snapping = true
    var ripple = true
    var toast: Toast?
    /// Points per second.
    var zoom = 60.0
    var fitRequest = 0
    var selectedMarker: String?
    var recording: AVAudioRecorder?
    var recordStart = 0.0
    var focusText = 0
    var server: MCPServer?
    var serverError: String?
    var recents: [URL] = []

    @ObservationIgnored private var clipboard: (clips: [(kind: TrackKind, track: Int, clip: Clip)], origin: Double) = ([], 0)
    @ObservationIgnored private var toastTask: Task<Void, Never>?
    @ObservationIgnored weak var canvas: TimelineCanvas?

    init() {
        engine = PlayerEngine(session: session)
        agent = Agent(session: session, accounts: Accounts { NSWorkspace.shared.open($0) })
        engine.maxHeight = UserDefaults.standard.object(forKey: "previewHeight") as? Int ?? 1080
        refreshRecents()
        if UserDefaults.standard.bool(forKey: "mcp") { setServer(true) }
    }

    var project: Project { session.project }
    var selected: [Clip] { let s = session.selection; return s.isEmpty ? [] : project.allClips.filter { s.contains($0.id) } }

    // MARK: Feedback

    func say(_ text: String, error: Bool = false) {
        toast = Toast(text: text, isError: error)
        toastTask?.cancel()
        toastTask = Task { try? await Task.sleep(for: .seconds(error ? 6 : 3)); if !Task.isCancelled { toast = nil } }
    }
    @discardableResult
    func attempt<T>(_ body: () throws -> T) -> T? { do { return try body() } catch { say(error.localizedDescription, error: true); return nil } }
    func job(_ body: @escaping @MainActor () async throws -> Void) {
        Task { do { try await body() } catch is CancellationError {} catch { session.activity = nil; say(error.localizedDescription, error: true) } }
    }

    // MARK: Projects

    func refreshRecents() {
        let mine = (try? FileManager.default.contentsOfDirectory(at: Paths.projects, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let other = (UserDefaults.standard.stringArray(forKey: "recents") ?? []).map { URL(fileURLWithPath: $0) }
        var seen = Set<String>()
        func date(_ u: URL) -> Date { (try? FileManager.default.attributesOfItem(atPath: u.path))?[.modificationDate] as? Date ?? .distantPast }
        recents = (mine + other).filter { $0.pathExtension == "reverie" && FileManager.default.fileExists(atPath: $0.path) && seen.insert($0.standardizedFileURL.path).inserted }.sorted { date($0) > date($1) }
    }
    func newProject(width: Int? = nil, height: Int? = nil) {
        engine.pause()
        let f = DateFormatter(); f.dateFormat = "d MMM yyyy"
        let url = Paths.unused(Paths.projects.appendingPathComponent("Project \(f.string(from: Date())).reverie"))
        var p = Project(name: url.deletingPathExtension().lastPathComponent)
        if let width, let height { p.settings.width = width; p.settings.height = height }
        session.replace(p, url: url)
        attempt { try session.save(to: url) }
        matchFirstClip = width == nil
        opened()
    }
    func open(_ url: URL) {
        engine.pause()
        guard attempt({ try session.open(url) }) != nil else { return }
        matchFirstClip = false
        var r = UserDefaults.standard.stringArray(forKey: "recents") ?? []
        r.removeAll { $0 == url.path }; r.insert(url.path, at: 0)
        UserDefaults.standard.set(Array(r.prefix(20)), forKey: "recents")
        opened()
    }
    private func opened() { agent.reset(); showHome = false; selectedMarker = nil; fitRequest += 1; refreshRecents() }
    func openPanel() {
        let p = NSOpenPanel(); p.allowedContentTypes = [UTType(filenameExtension: "reverie") ?? .data]; p.directoryURL = Paths.projects
        if p.runModal() == .OK, let u = p.url { open(u) }
    }
    func saveAs() {
        let p = NSSavePanel(); p.nameFieldStringValue = project.name + ".reverie"
        guard p.runModal() == .OK, let u = p.url else { return }
        attempt { session.edit("Rename") { $0.name = u.deletingPathExtension().lastPathComponent }; try session.save(to: u); say("Saved") }
    }
    func goHome() { engine.pause(); session.saveNow(); refreshRecents(); showHome = true }

    /// Until the first clip lands, the canvas adopts that clip's shape and frame rate.
    @ObservationIgnored var matchFirstClip = true

    // MARK: Media

    func importPanel() {
        let p = NSOpenPanel(); p.allowsMultipleSelection = true; p.canChooseDirectories = true
        if p.runModal() == .OK { importFiles(p.urls) }
    }
    func importFiles(_ urls: [URL], then: (([MediaAsset]) -> Void)? = nil) {
        job { [self] in
            session.activity = "Importing…"; defer { session.activity = nil }
            let a = try await session.importMedia(urls)
            leftTab = .media
            then?(a)
        }
    }
    func adopt(_ a: MediaAsset, _ p: inout Project) {
        guard matchFirstClip, p.allClips.isEmpty, a.kind != .audio, a.width > 0, a.height > 0 else { return }
        let k = min(1, 2160 / Double(min(a.width, a.height)))
        p.settings.width = Int(Double(a.width) * k) / 2 * 2; p.settings.height = Int(Double(a.height) * k) / 2 * 2
        if a.kind == .video, a.fps >= 10 { p.settings.fps = a.fps > 61 ? a.fps / (a.fps / 60).rounded(.up) : a.fps }
        matchFirstClip = false
    }
    var mainTrack: String? { project.videoTracks.first?.id }

    /// Adds media at the playhead: footage goes into the main track at the nearest cut, sound goes on a free track.
    func add(_ a: MediaAsset, at time: Double? = nil, track: String? = nil) {
        let t = time ?? session.playhead, first = project.allClips.isEmpty
        let ids = attempt { try session.edit("Add \(a.name)") { p -> [String] in
            adopt(a, &p)
            if a.kind == .audio { return try p.place(asset: a, at: t, track: track) }
            guard let main = p.videoTracks.first?.id else { return [] }
            guard track == nil || track == main else { return try p.place(asset: a, at: t, track: track) }
            guard ripple else { return try p.place(asset: a, at: t, track: track ?? main) }
            let end = p.tracks.first { $0.id == main }!.end
            let at = t >= end - p.frame ? end : p.insertionPoint(track: main, near: t)
            return try p.place(asset: a, at: at, track: main, mode: at >= end - p.frame ? .overwrite : .insert)
        } }
        if let ids { session.selection = Set(ids); if first { fitRequest += 1 } }
    }
    func removeAsset(_ a: MediaAsset) { session.edit("Remove media") { $0.removeAsset(a.id) } }
    func relink(_ a: MediaAsset) {
        let p = NSOpenPanel(); p.message = "Choose the new location of “\(a.name)”"
        guard p.runModal() == .OK, let u = p.url else { return }
        job { [self] in
            let n = try await MediaStore.shared.probe(u)
            guard n.kind == a.kind, n.kind == .image || n.duration >= a.duration - 0.5 else { throw ReverieError("“\(u.lastPathComponent)” is a different kind of media or is shorter than the original.") }
            session.edit("Relink") { p in if let i = p.assets.firstIndex(where: { $0.id == a.id }) { var m = n; m.id = a.id; p.assets[i] = m } }
            engine.rebuild()
        }
    }

    // MARK: Timeline edits

    /// Edits on the main track close and open gaps; overlays and music move freely.
    func isMagnetic(_ id: String) -> Bool {
        guard ripple else { return false }
        let p = project, main = p.videoTracks.first.flatMap { $0.clips.isEmpty ? nil : $0 } ?? p.audioTracks.first
        guard let main else { return false }
        return p.linked(id).contains { l in main.clips.contains { $0.id == l } }
    }
    func split() {
        let t = session.playhead, ids = session.selection
        attempt { try session.edit("Split") { p in
            let under = ids.filter { id in p.clip(id).map { $0.start < t - 1e-6 && $0.end > t + 1e-6 } ?? false }
            var done = Set<String>(), made: [String] = []
            if under.isEmpty { made = p.splitAll(at: t) } else { for id in under where !done.contains(id) { done.formUnion(p.linked(id)); made += try p.split(id, at: t) } }
            if made.isEmpty { throw ReverieError("Move the playhead over a clip to split it") }
        } }
    }
    /// Trims the clip under the playhead so it starts or ends here.
    func trimToPlayhead(_ edge: TrimEdge) {
        let t = session.playhead
        let c = selected.first { $0.start < t && $0.end > t } ?? project.videoTracks.first?.clips.first { $0.start < t && $0.end > t } ?? project.allClips.first { $0.start < t && $0.end > t }
        guard let c else { return say("Move the playhead over a clip first") }
        let magnetic = isMagnetic(c.id)
        attempt { try session.edit("Trim") { try $0.trim(c.id, edge, to: t, ripple: magnetic) } }
        if edge == .start, magnetic { engine.seek(to: c.start) }
    }
    func delete(ripple force: Bool? = nil) {
        if let m = selectedMarker { session.edit("Delete marker") { $0.markers.removeAll { $0.id == m } }; selectedMarker = nil; return }
        let ids = Array(session.selection)
        guard !ids.isEmpty else { return }
        let magnetic = force ?? ids.contains(where: isMagnetic)
        attempt { try session.edit("Delete") { try $0.delete(ids, ripple: magnetic) } }
    }
    func duplicate() { let ids = Array(session.selection); guard !ids.isEmpty else { return }; if let n = attempt({ try session.edit("Duplicate") { try $0.duplicate(ids) } }) { session.selection = Set(n) } }
    func copy() {
        let p = project, ids = p.withLinked(session.selection)
        let found = ids.compactMap { id in p.locate(id).map { (p.tracks[$0.track].kind, $0.track, p.tracks[$0.track].clips[$0.clip]) } }
        guard !found.isEmpty else { return }
        clipboard = (found.map { (kind: $0.0, track: $0.1, clip: $0.2) }, found.map(\.2.start).min()!)
        say("Copied \(found.count) clip\(found.count == 1 ? "" : "s")")
    }
    func cut() { copy(); delete() }
    func paste() {
        guard !clipboard.clips.isEmpty else { return }
        let t = session.playhead, items = clipboard
        let made = attempt { try session.edit("Paste") { p -> [String] in
            var links: [String: String] = [:], out: [String] = []
            for i in items.clips {
                var c = i.clip
                c.id = NewID.make("clip"); c.start = t + c.start - items.origin
                if let l = c.linkID { links[l] = links[l] ?? NewID.make("link"); c.linkID = links[l] }
                guard c.assetID == nil || p.asset(c.assetID) != nil else { throw ReverieError("That clip's media isn't in this project") }
                let span = TimeSpan(c.start, c.end), home = p.tracks.indices.contains(i.track) && p.tracks[i.track].kind == i.kind && !p.tracks[i.track].locked && !p.tracks[i.track].clips.contains { $0.start < span.end - 1e-6 && $0.end > span.start + 1e-6 }
                out.append(try p.insert(c, track: home ? p.tracks[i.track].id : p.freeTrack(i.kind, span)))
            }
            return out
        } }
        if let made { session.selection = Set(made) }
    }
    /// Applies the copied clip's look, effects, layout and sound settings to the selection.
    func pasteAttributes() {
        guard let src = clipboard.clips.first(where: { $0.kind == .video })?.clip ?? clipboard.clips.first?.clip else { return say("Copy a clip first") }
        let snd = clipboard.clips.first { $0.kind == .audio }?.clip
        let ids = Array(session.selection)
        session.edit("Paste attributes") { p in
            for id in ids { guard let l = p.locate(id) else { continue }
                if p.tracks[l.track].kind == .video { p.update([id]) { c in c.grade = src.grade; c.look = src.look; c.effects = src.effects; c.transform = src.transform; c.crop = src.crop; c.opacity = src.opacity; c.blend = src.blend; if let s = src.text?.style, var t = c.text { t.style = s; c.text = t } } }
                else if let snd { p.update([id]) { c in c.volume = snd.volume; c.audioFX = snd.audioFX; c.fadeIn = min(snd.fadeIn, c.duration / 2); c.fadeOut = min(snd.fadeOut, c.duration / 2) } }
            }
        }
    }
    func nudge(_ frames: Int) {
        let ids = Array(session.selection), d = Double(frames) * project.frame
        guard !ids.isEmpty else { return engine.step(frames) }
        attempt { try session.edit("Nudge", coalesce: "nudge") { try $0.move(ids, by: d) } }
    }
    func toggleEnabled() { let ids = project.withLinked(session.selection), on = !(selected.first?.enabled ?? true); session.edit(on ? "Enable" : "Disable") { $0.update(ids) { $0.enabled = on } } }
    func linkToggle() {
        let ids = Array(session.selection)
        guard !ids.isEmpty else { return }
        if selected.contains(where: { $0.linkID != nil }) { session.edit("Unlink") { $0.unlink(ids) }; say("Sound and picture now move separately") } else if ids.count > 1 { session.edit("Link") { $0.link(ids) } }
    }
    func setSpeed(_ v: Double) {
        let ids = Array(session.selection)
        attempt { try session.edit("Speed", coalesce: "speed") { p in
            var done = Set<String>()
            for id in ids where !done.contains(id) { done.formUnion(p.linked(id)); try p.setSpeed(id, v, ripple: isMagnetic(id)) }
        } }
    }
    func reverse() { let ids = project.withLinked(session.selection); session.edit("Reverse") { $0.update(ids) { if $0.assetID != nil, !$0.freeze { $0.reversed.toggle() } } } }
    func freeze() {
        let t = session.playhead
        guard let c = selected.first(where: { c in c.start <= t && c.end > t && project.locate(c.id).map { project.tracks[$0.track].kind == .video } ?? false }) ?? project.videoTracks.first?.clips.first(where: { $0.start <= t && $0.end > t }) else { return say("Move the playhead over a video clip first") }
        attempt { try session.edit("Freeze frame") { _ = try $0.freezeFrame(c.id, at: t, duration: 2) } }
    }
    func addMarker() { let t = session.playhead; session.edit("Marker") { p in if !p.markers.contains(where: { abs($0.time - t) < p.frame / 2 }) { p.markers.append(Marker(t)); p.markers.sort { $0.time < $1.time } } } }
    func jump(_ direction: Int) {
        let t = session.playhead, f = project.frame / 2, pts = project.snapPoints(excluding: [])
        if let p = direction > 0 ? pts.first(where: { $0 > t + f }) : pts.last(where: { $0 < t - f }) { engine.seek(to: p) }
    }
    func setIn() { let t = session.playhead, e = session.range?.end ?? project.duration; session.range = TimeSpan(t, e > t ? e : project.duration) }
    func setOut() { let t = session.playhead, s = session.range?.start ?? 0; guard t > 0 else { return }; session.range = TimeSpan(s < t ? s : 0, t) }
    func selectAll() { session.selection = Set(project.tracks.filter { !$0.locked }.flatMap(\.clips).map(\.id)) }

    // MARK: Titles, effects

    private func overlay(_ c: Clip, _ label: String) {
        let id = attempt { try session.edit(label) { p in
            let top = p.tracks.indices.filter { p.tracks[$0].kind == .video && p.tracks[$0].clips.contains { $0.assetID != nil } }.last ?? -1
            return try p.insert(c, track: p.freeTrack(.video, TimeSpan(c.start, c.end), above: top))
        } }
        if let id { session.selection = [id] }
    }
    func addTitle(_ t: TitlePreset, at time: Double? = nil) {
        var c = Clip(.text(t.content), start: time ?? session.playhead, duration: 4)
        c.name = t.content.text; c.transform.x = t.x; c.transform.y = t.y
        if project.settings.aspect < 1, t.id == "lowerThird" { c.transform.x = -0.12; if var s = c.text { s.style.maxWidth = 0.7; c.text = s } }
        overlay(c, "Add title"); inspectorTab = .text
    }
    func addSolid(_ s: SolidContent) { var c = Clip(.solid(s), start: session.playhead, duration: 5); c.name = "Colour"; overlay(c, "Add colour") }
    func addAdjustment() { var c = Clip(.adjustment, start: session.playhead, duration: 5); c.name = "Adjustment"; overlay(c, "Add adjustment layer"); inspectorTab = .color }

    func cutClip(near t: Double, track: String? = nil) -> String? {
        let p = project
        guard let tr = p.tracks.first(where: { $0.id == track }) ?? p.videoTracks.first else { return nil }
        return zip(tr.clips, tr.clips.dropFirst()).filter { abs($1.start - $0.end) < p.frame / 2 }.min { abs($0.1.start - t) < abs($1.1.start - t) }?.1.id
    }
    func addTransition(_ k: TransitionKind, to clip: String? = nil) {
        let p = project
        func joined(_ id: String) -> Bool { p.locate(id).map { l in p.tracks[l.track].kind == .video && l.clip > 0 && abs(p.tracks[l.track].clips[l.clip].start - p.tracks[l.track].clips[l.clip - 1].end) < p.frame / 2 } ?? false }
        var ids = (clip.map { [$0] } ?? Array(session.selection)).filter(joined)
        if ids.isEmpty, let c = cutClip(near: session.playhead) { ids = [c] }
        guard !ids.isEmpty else { return say("Transitions go between two clips that touch. Split a clip or add another one first.") }
        session.edit("Transition") { p in p.update(ids) { c in c.transitionIn = Transition(k, min(c.transitionIn?.duration ?? 0.5, c.duration / 2)) } }
        if let c = project.clip(ids[0]) { engine.seek(to: max(0, c.start - 0.6)); engine.play() }
    }
    var gradable: [String] {
        let v = selected.filter { c in project.locate(c.id).map { project.tracks[$0.track].kind == .video } ?? false }.map(\.id)
        if !v.isEmpty { return v }
        let t = session.playhead
        return project.videoTracks.first?.clips.first { t >= $0.start && t < $0.end }.map { [$0.id] } ?? []
    }
    func apply(_ look: Look?) {
        let ids = gradable
        guard !ids.isEmpty else { return say("Select a clip first") }
        session.edit("Look") { $0.update(ids) { c in c.grade = look?.grade ?? ColorGrade(); c.look = look?.id } }
    }
    func apply(_ m: MotionPreset) { let ids = gradable; guard !ids.isEmpty else { return say("Select a clip first") }; session.edit("Motion") { $0.update(ids) { m.apply(to: &$0) } } }

    // MARK: Smart edits

    func removeSilences() {
        job { [self] in
            session.activity = "Finding pauses…"; defer { session.activity = nil }
            let r = try await SmartEdits.silences(project)
            guard !r.isEmpty else { return say("No pauses found. If music plays under the speech, turn off the link icon on its track first.") }
            session.edit("Remove pauses") { $0.cutRanges(r) }
            engine.seek(to: 0)
            say("Removed \(r.count) pause\(r.count == 1 ? "" : "s"), \(String(format: "%.1f", r.reduce(0) { $0 + $1.length })) seconds")
        }
    }
    func removeFillers() {
        job { [self] in
            try await session.transcribeTimeline()
            let r = SmartEdits.fillerRanges(session)
            guard !r.isEmpty else { return say("No filler words found") }
            session.edit("Remove filler words") { $0.cutRanges(r.map(\.0)) }
            say("Removed \(r.count) filler word\(r.count == 1 ? "" : "s")")
        }
    }
    func transcribe() { job { [self] in try await session.transcribeTimeline(); say("Transcript ready") } }
    func captions(_ preset: CaptionPreset?) {
        job { [self] in
            try await session.transcribeTimeline()
            let n = try SmartEdits.addCaptions(session, preset: preset)
            say("Added \(n) captions")
        }
    }
    func smart(_ activity: String, _ body: @escaping @MainActor (String) async throws -> String) {
        guard let id = gradable.first else { return say("Select a clip first") }
        job { [self] in session.activity = activity; defer { session.activity = nil }; say(try await body(id)) }
    }
    func stabilise() { smart("Stabilising…") { [self] in let z = try await SmartEdits.stabilise(session, $0); return "Stabilised, zoomed in \(Int(((z - 1) * 100).rounded()))%" } }
    func reframe() { smart("Following the subject…") { [self] in _ = try await SmartEdits.reframe(session, $0); return "Framed around the subject" } }
    func detectScenes() {
        smart("Finding scene changes…") { [self] id in
            guard let c = project.clip(id), let a = project.asset(c.assetID), a.kind == .video else { throw ReverieError("Scene detection needs a video clip") }
            let cuts = try await VideoAnalysis.scenes(a.url).map { c.start + ($0 - c.sourceIn) / c.speed }.filter { $0 > c.start + 0.1 && $0 < c.end - 0.1 }
            guard !cuts.isEmpty, !c.reversed else { return "No scene changes found" }
            session.edit("Split at scenes") { p in var cur = id; for t in cuts { if let r = try? p.split(cur, at: t).first { cur = r } } }
            return "Split into \(cuts.count + 1) scenes"
        }
    }
    func duck() {
        let ids = selected.filter { c in project.locate(c.id).map { project.tracks[$0.track].kind == .audio } ?? false }.map(\.id)
        guard !ids.isEmpty else { return say("Select the music clip first") }
        job { [self] in session.activity = "Listening for speech…"; defer { session.activity = nil }; _ = try await SmartEdits.duck(session, music: ids); say("The music now drops under speech") }
    }
    func normalise() {
        job { [self] in
            session.activity = "Measuring loudness…"; defer { session.activity = nil }
            let r = try await SmartEdits.normaliseLoudness(session, target: -14)
            say(String(format: "Loudness %.1f → %.1f LUFS%@", r.before, r.after, r.limited ? " (held back to avoid clipping)" : ""))
        }
    }
    /// The library sound being previewed.
    var previewing: String?
    @ObservationIgnored private var previewPlayer: AVAudioPlayer?
    func preview(_ s: SoundLibrary.Sound) {
        previewPlayer?.stop(); previewPlayer = nil
        guard previewing != s.id else { previewing = nil; return }
        previewing = s.id
        job { [self] in
            let u = try await SoundLibrary.file(s, duration: 20)
            guard previewing == s.id else { return }
            engine.pause()
            let p = try AVAudioPlayer(contentsOf: u)
            p.volume = 0.8; p.play(); previewPlayer = p
            try await Task.sleep(for: .seconds(p.duration))
            if previewPlayer === p { previewing = nil; previewPlayer = nil }
        }
    }
    func add(_ s: SoundLibrary.Sound, at time: Double? = nil) {
        if previewing != nil { previewPlayer?.stop(); previewPlayer = nil; previewing = nil }
        let t = time ?? session.playhead
        job { [self] in
            let made = try await SmartEdits.addSounds(session, [(s, s.isMusic ? (time ?? 0) : t, nil, nil)])
            session.selection = Set(made.map(\.id)); inspectorTab = .audio
        }
    }
    /// Replaces misheard words in the transcript and in any captions made from them.
    func fixWords(_ picked: [(clip: String, index: Int)], _ text: String) {
        guard let c = picked.first.flatMap({ project.clip($0.clip) }), let id = c.assetID, let lo = picked.map(\.index).min(), let hi = picked.map(\.index).max() else { return }
        guard picked.allSatisfy({ project.clip($0.clip)?.assetID == id }), hi - lo + 1 == picked.count else { return say("Select words that follow each other") }
        attempt { try session.correct(id) { $0.replace(lo..<(hi + 1), with: text) } }
        let n = SmartEdits.refreshCaptions(session)
        say(n > 0 ? "Fixed, and updated \(n) caption\(n == 1 ? "" : "s")" : "Transcript fixed")
    }
    func beatMarkers() {
        guard let c = selected.first(where: { project.asset($0.assetID)?.hasAudio ?? false || project.asset($0.assetID)?.kind == .audio }), let a = project.asset(c.assetID) else { return say("Select the music clip first") }
        job { [self] in
            session.activity = "Finding the beat…"; defer { session.activity = nil }
            let b = try await AudioAnalysis.beats(a.url)
            let times = b.times.map { c.start + ($0 - c.sourceIn) / c.speed }.filter { $0 >= c.start && $0 < c.end }
            session.edit("Beat markers") { p in for t in times.enumerated() where t.offset % 2 == 0 { p.markers.append(Marker(p.snap(t.element), "", RGBA(0.36, 0.76, 0.67))) }; p.markers.sort { $0.time < $1.time } }
            say("\(Int((b.bpm * c.speed).rounded())) BPM, marked every second beat")
        }
    }

    // MARK: Subtitles, stills, voiceover

    func importSRT() {
        let p = NSOpenPanel(); p.allowedContentTypes = ["srt", "vtt"].compactMap { UTType(filenameExtension: $0) }
        guard p.runModal() == .OK, let u = p.url else { return }
        attempt {
            let data = try Data(contentsOf: u), cues = Subtitles.parse(String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self))
            guard !cues.isEmpty else { throw ReverieError("No subtitles found in “\(u.lastPathComponent)”") }
            try session.edit("Import subtitles") { p in
                let t = p.addTrack(.video, name: "Captions")
                for (span, text) in cues {
                    var c = TextContent(); c.isCaption = true; c.text = text; c.style = p.captionStyle; c.style.highlight = .none
                    var clip = Clip(.text(c), start: span.start, duration: span.length); clip.name = text; clip.transform.y = p.captionY
                    try p.insert(clip, track: t)
                }
            }
            say("Added \(cues.count) subtitles")
        }
    }
    func exportSRT() {
        let text = Subtitles.srt(project)
        guard !text.isEmpty else { return say("There are no captions to export") }
        let p = NSSavePanel(); p.nameFieldStringValue = project.name + ".srt"
        if p.runModal() == .OK, let u = p.url { attempt { try text.write(to: u, atomically: true, encoding: .utf8); say("Subtitles saved") } }
    }
    func saveFrame() {
        let t = session.playhead
        job { [self] in
            let img = try await FrameGrabber.frame(project, at: min(t, max(0, project.duration - project.frame)), maxDimension: max(project.settings.width, project.settings.height))
            try FileManager.default.createDirectory(at: EditorSession.exportFolder, withIntermediateDirectories: true)
            let u = Paths.unused(EditorSession.exportFolder.appendingPathComponent("\(project.name) frame.png"))
            try ImageFile.write(img, to: u, type: .png)
            NSWorkspace.shared.activateFileViewerSelecting([u])
        }
    }
    func toggleRecording() {
        if let r = recording {
            r.stop(); recording = nil; engine.pause()
            let at = recordStart
            importFiles([r.url]) { [self] a in
                guard let a = a.first else { return }
                if let ids = attempt({ try session.edit("Voiceover") { try $0.place(asset: a, at: at) } }) { session.selection = Set(ids) }
            }
            return
        }
        job { [self] in
            guard await AVCaptureDevice.requestAccess(for: .audio) else { throw ReverieError("Allow microphone access for Reverie in System Settings > Privacy & Security to record a voiceover.") }
            let dir = Paths.support.appendingPathComponent("Voiceovers")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let u = Paths.unused(dir.appendingPathComponent("Voiceover.m4a"))
            let r = try AVAudioRecorder(url: u, settings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 128_000])
            guard r.record() else { throw ReverieError("Recording couldn't start") }
            recordStart = session.playhead; recording = r
            engine.play()
        }
    }

    // MARK: Local AI apps

    func setServer(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: "mcp")
        server?.stop(); server = nil; serverError = nil
        guard on else { return }
        let s = MCPServer(session: session)
        Task { do { try await s.start(); server = s } catch { serverError = error.localizedDescription } }
    }
}
