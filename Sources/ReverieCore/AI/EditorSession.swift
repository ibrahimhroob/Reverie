import Foundation
import Observation
import CoreGraphics

public enum ExportState: Equatable, Sendable {
    case idle
    case running(fraction: Double, fps: Double, name: String)
    case finished(URL, seconds: Double, fps: Double)
    case failed(String)
    public static func == (a: ExportState, b: ExportState) -> Bool {
        switch (a, b) {
        case (.idle, .idle): true
        case (.running(let x, _, _), .running(let y, _, _)): x == y
        case (.finished(let x, _, _), .finished(let y, _, _)): x == y
        case (.failed(let x), .failed(let y)): x == y
        default: false
        }
    }
}

/// The open project and everything that edits it. The app, the AI agents, the MCP server and the CLI all go through here.
@MainActor @Observable
public final class EditorSession {
    public private(set) var project: Project
    public var selection: Set<String> = []
    public var playhead: Double = 0
    /// In and out points; limits exports to part of the timeline.
    public var range: TimeSpan?
    public private(set) var fileURL: URL?
    public private(set) var transcripts: [String: Transcript] = [:]
    public private(set) var export: ExportState = .idle
    public private(set) var canUndo = false
    public private(set) var canRedo = false
    /// Shown in the UI while analysis runs.
    public var activity: String?

    @ObservationIgnored public var onChange: ((_ old: Project, _ new: Project) -> Void)?
    @ObservationIgnored private var undoStack: [(label: String, project: Project)] = []
    @ObservationIgnored private var redoStack: [(label: String, project: Project)] = []
    @ObservationIgnored private var coalescing: (key: String, at: Date)?
    @ObservationIgnored private var group: (label: String, before: Project)?
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var exportTask: Task<Void, Never>?
    @ObservationIgnored public var autosave = true

    public init(_ project: Project = Project(), fileURL: URL? = nil) {
        self.project = project
        self.fileURL = fileURL
        loadCachedTranscripts()
    }

    // MARK: Editing

    /// Applies an edit as one undo step. Throwing leaves the project untouched. Repeated edits with the same
    /// `coalesce` key (dragging a slider) merge into a single step.
    @discardableResult
    public func edit<T>(_ label: String, coalesce: String? = nil, _ body: (inout Project) throws -> T) rethrows -> T {
        var next = project
        let result = try body(&next)
        guard next != project else { return result }
        let old = project
        if group == nil {
            let merge = coalesce != nil && coalescing?.key == coalesce && Date().timeIntervalSince(coalescing!.at) < 1.2
            if !merge { undoStack.append((label, old)); if undoStack.count > 300 { undoStack.removeFirst() } }
            coalescing = coalesce.map { ($0, Date()) }
            redoStack.removeAll()
        }
        apply(next, from: old)
        return result
    }

    private func apply(_ next: Project, from old: Project) {
        project = next
        let ids = Set(next.allClips.map(\.id))
        if !selection.isSubset(of: ids) { selection.formIntersection(ids) }
        canUndo = !undoStack.isEmpty || group != nil; canRedo = !redoStack.isEmpty
        onChange?(old, next)
        scheduleSave()
    }

    /// Edits until `endGroup` become one undo step, so a whole AI request can be undone at once.
    public func beginGroup(_ label: String) { if group == nil { group = (label, project) } }
    public func endGroup() {
        guard let g = group else { return }
        group = nil
        if g.before != project { undoStack.append((g.label, g.before)); redoStack.removeAll() }
        coalescing = nil
        canUndo = !undoStack.isEmpty; canRedo = !redoStack.isEmpty
    }

    @discardableResult public func undo() -> String? {
        if group != nil { endGroup() }
        guard let last = undoStack.popLast() else { return nil }
        redoStack.append((last.label, project)); coalescing = nil
        apply(last.project, from: project)
        return last.label
    }
    @discardableResult public func redo() -> String? {
        guard let next = redoStack.popLast() else { return nil }
        undoStack.append((next.label, project)); coalescing = nil
        apply(next.project, from: project)
        return next.label
    }

    // MARK: Files

    public func open(_ url: URL) throws { replace(try Project.load(Data(contentsOf: url)), url: url) }
    public func replace(_ p: Project, url: URL?) {
        let old = project
        saveNow()
        undoStack = []; redoStack = []; group = nil; coalescing = nil; selection = []; playhead = 0; range = nil; fileURL = url; transcripts = [:]
        apply(p, from: old)
        loadCachedTranscripts()
    }
    public func save(to url: URL) throws { try project.serialized().write(to: url, options: .atomic); fileURL = url }
    public func saveNow() {
        saveTask?.cancel(); saveTask = nil
        guard autosave, let fileURL else { return }
        do { try project.serialized().write(to: fileURL, options: .atomic) } catch { Log.app.error("Autosave failed: \(error.localizedDescription, privacy: .public)") }
    }
    private func scheduleSave() {
        guard autosave, fileURL != nil else { return }
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            self?.saveNow()
        }
    }

    // MARK: Media

    @discardableResult
    public func importMedia(_ urls: [URL]) async throws -> [MediaAsset] {
        var files: [URL] = []
        for u in urls {
            var dir: ObjCBool = false
            if FileManager.default.fileExists(atPath: u.path, isDirectory: &dir), dir.boolValue {
                files += ((try? FileManager.default.contentsOfDirectory(at: u, includingPropertiesForKeys: nil)) ?? []).filter(MediaStore.isSupported).sorted { $0.path < $1.path }
            } else { files.append(u) }
        }
        var out: [MediaAsset] = [], failures: [String] = []
        for f in files {
            if let have = project.assets.first(where: { $0.path == f.standardizedFileURL.path }) { out.append(have); continue }
            guard MediaStore.isSupported(f) else { failures.append("'\(f.lastPathComponent)' isn't a supported media type"); continue }
            do { out.append(try await MediaStore.shared.probe(f)) } catch { failures.append(error.localizedDescription) }
        }
        let new = out.filter { a in !project.assets.contains { $0.id == a.id } }
        if !new.isEmpty { edit("Import") { $0.assets += new } }
        loadCachedTranscripts()
        if out.isEmpty, let f = failures.first { throw ReverieError(failures.count == 1 ? f : failures.joined(separator: "\n")) }
        return out
    }

    private func loadCachedTranscripts() {
        for a in project.assets where a.hasAudio && transcripts[a.id] == nil { if let t = Transcriber.cached(a.url) { transcripts[a.id] = t } }
    }

    @discardableResult
    public func transcribe(_ id: String, locale: String = "en-US") async throws -> Transcript {
        guard let a = project.asset(id) else { throw ReverieError("No media '\(id)'") }
        guard a.hasAudio else { throw ReverieError("'\(a.name)' has no audio") }
        activity = "Transcribing \(a.name)…"; defer { activity = nil }
        let t = try await Transcriber.transcribe(a.url, locale: locale)
        transcripts[id] = t
        return t
    }

    /// A sound from the built-in library as media, reusing the one already in the project.
    public func libraryAsset(_ s: SoundLibrary.Sound, duration: Double) async throws -> MediaAsset {
        let url = try await SoundLibrary.file(s, duration: duration)
        if let have = project.assets.first(where: { $0.path == url.path }) { return have }
        var a = try await MediaStore.shared.probe(url)
        a.name = s.title + (s.isMusic ? " music" : ""); a.library = s.id
        return a
    }

    /// Fixes misheard words in a file's transcript. Applies to every project that uses the file.
    public func correct(_ id: String, _ body: (inout Transcript) throws -> Void) throws {
        guard let a = project.asset(id) else { throw ReverieError("No media '\(id)'") }
        guard var t = transcripts[id] else { throw ReverieError("'\(a.name)' isn't transcribed yet. Transcribe it first.") }
        try body(&t)
        guard t != transcripts[id] else { return }
        transcripts[id] = t
        Transcriber.saveCorrected(t, for: a.url)
    }

    /// Transcribes every sound-bearing asset that is audible on the timeline and isn't marked as a music bed.
    public func transcribeTimeline(locale: String = "en-US") async throws {
        let ids = Set(project.audioTracks.filter { !$0.muted && $0.syncLock }.flatMap(\.clips).filter { !$0.muted }.compactMap(\.assetID)).filter { project.asset($0)?.library == nil }
        guard !ids.isEmpty else { throw ReverieError("The timeline has no audio to transcribe") }
        for id in ids.sorted() where transcripts[id] == nil { try await transcribe(id, locale: locale) }
    }

    // MARK: Export

    public static var exportFolder: URL { FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0].appendingPathComponent("Reverie") }

    /// Starts an export in the background and returns its destination.
    @discardableResult
    public func startExport(_ settings: ExportSettings, to url: URL? = nil) throws -> URL {
        if case .running = export { throw ReverieError("An export is already running") }
        guard project.duration > 0 else { throw ReverieError("The timeline is empty") }
        let safe = project.name.replacingOccurrences(of: "[/:]", with: "-", options: .regularExpression)
        let dest = Paths.unused(url ?? Self.exportFolder.appendingPathComponent(safe).appendingPathExtension(settings.format.fileExtension))
        let snapshot = project, name = dest.lastPathComponent
        export = .running(fraction: 0, fps: 0, name: name)
        exportTask = Task { [weak self] in
            do {
                let r = try await Exporter.export(snapshot, to: dest, settings: settings) { p in
                    Task { @MainActor in if case .running = self?.export { self?.export = .running(fraction: p.fraction, fps: p.fps, name: name) } }
                }
                self?.export = .finished(r.url, seconds: r.seconds, fps: r.fps)
            } catch is CancellationError { self?.export = .idle } catch { self?.export = .failed(error.localizedDescription) }
        }
        return dest
    }
    public func cancelExport() { exportTask?.cancel() }
    public func waitForExport() async { await exportTask?.value }
    public func dismissExport() { if case .running = export { return }; export = .idle }
}
