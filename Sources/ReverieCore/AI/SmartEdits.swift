import Foundation

/// Edits that combine analysis with timeline changes. Used by buttons in the app and by the AI tools.
@MainActor
public enum SmartEdits {
    /// Timeline ranges where no speech track makes a sound. Tracks with sync lock off (music beds) are ignored.
    public static func silences(_ p: Project, minimum: Double = 0.5, padding: Double = 0.12, thresholdDB: Double? = nil) async throws -> [TimeSpan] {
        var sound: [TimeSpan] = [], cache: [String: [TimeSpan]] = [:], any = false
        for t in p.audioTracks where !t.muted && t.syncLock {
            for c in t.clips where c.enabled && !c.muted && !c.reversed {
                guard let a = p.asset(c.assetID), a.library == nil else { continue }
                any = true
                if cache[a.id] == nil { cache[a.id] = try await AudioAnalysis.silences(a.url, thresholdDB: thresholdDB, minimum: minimum * min(1, c.speed), padding: padding) }
                var cursor = c.sourceIn
                let end = c.sourceIn + c.sourceDuration
                func add(_ x: Double, _ y: Double) { if y > x { sound.append(TimeSpan(c.start + (x - c.sourceIn) / c.speed, c.start + (y - c.sourceIn) / c.speed)) } }
                for s in cache[a.id]! where s.end > c.sourceIn && s.start < end { add(cursor, min(s.start, end)); cursor = max(cursor, s.end) }
                add(cursor, end)
            }
        }
        guard any else { throw ReverieError("There's no speech audio on the timeline") }
        var out: [TimeSpan] = [], t = 0.0
        for s in TimeSpan.merged(sound) { if s.start - t > 0.05 { out.append(TimeSpan(t, s.start)) }; t = max(t, s.end) }
        let end = p.audioTracks.filter { !$0.muted && $0.syncLock }.map(\.end).max() ?? 0
        if end - t > 0.05 { out.append(TimeSpan(t, end)) }
        return out.filter { $0.length >= minimum * 0.5 }
    }

    /// Timeline ranges covering spoken filler words, plus a sliver of the following gap so cuts sound natural.
    public static func fillerRanges(_ s: EditorSession, words: Set<String> = Transcript.fillers) -> [(TimeSpan, String)] {
        let all = CaptionBuilder.timelineWords(s.project) { s.transcripts[$0.id] }.map(\.word)
        return all.indices.compactMap { i in
            guard words.contains(Transcript.normal(all[i].text)) else { return nil }
            let next = i + 1 < all.count ? all[i + 1].start : all[i].end + 0.1
            return (TimeSpan(all[i].start, all[i].end + min(0.15, max(0, next - all[i].end) * 0.5)), all[i].text)
        }
    }

    /// Lowers music under speech with volume keyframes, which stay visible and editable.
    public static func duck(_ s: EditorSession, music: [String], amountDB: Double = -14, attack: Double = 0.25, release: Double = 0.6) async throws -> Int {
        let p = s.project, set = Set(music)
        var voice: [TimeSpan] = []
        for t in p.audioTracks where !t.muted {
            for c in t.clips where !set.contains(c.id) && !c.muted && c.enabled {
                guard let a = p.asset(c.assetID), a.library == nil else { continue }
                var cursor = c.sourceIn
                let end = c.sourceIn + c.sourceDuration
                func add(_ x: Double, _ y: Double) { if y - x > 0.08 { voice.append(TimeSpan(c.start + (x - c.sourceIn) / c.speed, c.start + (y - c.sourceIn) / c.speed)) } }
                for q in try await AudioAnalysis.silences(a.url, minimum: 0.4, padding: 0.05) where q.end > c.sourceIn && q.start < end { add(cursor, min(q.start, end)); cursor = max(cursor, q.end) }
                add(cursor, end)
            }
        }
        let spans = TimeSpan.merged(voice, gap: attack + release + 0.3)
        guard !spans.isEmpty else { throw ReverieError("No speech was found to duck under") }
        let k = pow(10, amountDB / 20)
        var changed = 0
        s.edit("Duck music") { p in
            p.update(music) { c in
                var keys = [Keyframe(0, c.volume, .linear)]
                for v in spans where v.end > c.start - release && v.start < c.end + attack {
                    let a = v.start - c.start, b = v.end - c.start
                    keys += [Keyframe(a - attack, c.volume, .easeInOut), Keyframe(a, c.volume * k, .linear), Keyframe(b, c.volume * k, .easeInOut), Keyframe(b + release, c.volume, .linear)]
                    changed += 1
                }
                // Speech already under way at the clip's edges still needs a correct starting level.
                func level(_ t: Double) -> Double { var q = c; q.keyframes["volume"] = keys.dropFirst().sorted { $0.time < $1.time }; return keys.count > 1 ? q.value(.volume, at: t, base: c.volume) : c.volume }
                let start = level(0), end = level(c.duration)
                keys = keys.dropFirst().filter { $0.time > 0 && $0.time < c.duration }.sorted { $0.time < $1.time }
                keys.insert(Keyframe(0, start, .linear), at: 0); keys.append(Keyframe(c.duration, end, .linear))
                c.keyframes["volume"] = keys
            }
        }
        return changed
    }

    public static func normaliseLoudness(_ s: EditorSession, target: Double) async throws -> (before: Double, after: Double, limited: Bool) {
        let m = try await AudioAnalysis.measureMix(s.project)
        guard m.lufs.isFinite else { throw ReverieError("The mix is silent") }
        let want = target - m.lufs, room = -1 - m.peakDB, gain = min(want, room)
        s.edit("Normalise loudness") { $0.settings.masterVolume = ($0.settings.masterVolume * pow(10, gain / 20)).clamped(0, 8) }
        return (m.lufs, m.lufs + gain, room < want - 0.05)
    }

    public static func addCaptions(_ s: EditorSession, preset: CaptionPreset? = nil, maxWords: Int = 6, y: Double? = nil, keyWords: [(String, RGBA)] = [], style edit: ((inout TextStyle) -> Void)? = nil) throws -> Int {
        var words = CaptionBuilder.timelineWords(s.project) { s.transcripts[$0.id] }.map(\.word)
        for (phrase, color) in keyWords { for r in Transcript(words: words, locale: "").matches(phrase) { for i in r { words[i].color = color } } }
        guard !words.isEmpty else { throw ReverieError("No transcript yet. Transcribe the timeline first.") }
        var style = preset?.style ?? s.project.captionStyle
        edit?(&style)
        let portrait = s.project.settings.aspect < 1
        // Portrait canvases are narrow, so the same point size needs shorter lines.
        let limit = portrait ? 20 : 38
        let lines = CaptionBuilder.lines(words, maxWords: portrait ? min(maxWords, 4) : maxWords, maxCharacters: limit)
        let place = y ?? (portrait ? 0.2 : s.project.captionY)
        s.edit("Add captions") { p in
            for i in p.tracks.indices { p.tracks[i].clips.removeAll(where: \.isCaption) }
            let track = p.tracks.first { $0.kind == .video && $0.name == "Captions" && !$0.locked }?.id ?? p.addTrack(.video, name: "Captions")
            let ti = p.trackIndex(track)!
            for (i, line) in lines.enumerated() {
                let start = p.snap(line[0].start), nextStart = i + 1 < lines.count ? p.snap(lines[i + 1][0].start) : .infinity
                let end = min(nextStart, p.snap(line.last!.end + 0.25))
                guard end - start >= p.frame else { continue }
                var t = TextContent()
                t.isCaption = true; t.style = style; t.animateIn = preset?.animation ?? .none; t.animationDuration = 0.18
                t.words = line.map { WordTiming($0.text, max(0, $0.start - start), max(0, $0.end - start), color: $0.color) }
                t.text = line.map(\.text).joined(separator: " ")
                var c = Clip(.text(t), start: start, duration: end - start)
                c.name = t.text; c.transform.y = place
                p.tracks[ti].clips.append(c)
            }
            p.captionStyle = style; p.captionY = place
            p.tidy(ti); p.resolveOverlaps(ti)
        }
        return lines.count
    }

    /// Rewrites existing captions from the corrected transcript, keeping their place, style and key-word colours.
    public static func refreshCaptions(_ s: EditorSession) -> Int {
        let words = CaptionBuilder.timelineWords(s.project) { s.transcripts[$0.id] }.map(\.word)
        var changed = 0
        s.edit("Update captions") { p in
            for c in p.allClips where c.isCaption && !(c.text?.words.isEmpty ?? true) {
                var t = c.text!
                let colors = Dictionary(t.words.compactMap { w in w.color.map { (Transcript.normal(w.text), $0) } }) { a, _ in a }
                let new = words.filter { let m = ($0.start + $0.end) / 2; return m >= c.start && m < c.end }.map { WordTiming($0.text, max(0, $0.start - c.start), min(c.duration, $0.end - c.start), color: colors[Transcript.normal($0.text)]) }
                guard !new.isEmpty, new.map(\.text) != t.words.map(\.text) else { continue }
                t.words = new; t.text = new.map(\.text).joined(separator: " ")
                p.update([c.id]) { $0.text = t; $0.name = t.text }
                changed += 1
            }
        }
        return changed
    }

    /// Adds library music or effects on their own tracks. Music ignores ripple edits; effects move with the picture.
    public static func addSounds(_ s: EditorSession, _ sounds: [(sound: SoundLibrary.Sound, start: Double, duration: Double?, volume: Double?)]) async throws -> [(id: String, start: Double, end: Double)] {
        let end = s.project.duration
        var ready: [(MediaAsset, SoundLibrary.Sound, Double, Double)] = []
        s.activity = "Making sounds…"; defer { s.activity = nil }
        for q in sounds {
            let length = q.sound.isMusic ? (q.duration ?? (end - q.start > 6 ? end - q.start : 60)) : 0
            ready.append((try await s.libraryAsset(q.sound, duration: length), q.sound, q.start, q.volume ?? SoundLibrary.defaultVolume(q.sound)))
        }
        return try s.edit("Add \(sounds.count == 1 ? sounds[0].sound.title.lowercased() : "sounds")") { p in
            try ready.map { asset, sound, start, volume in
                if !p.assets.contains(where: { $0.id == asset.id }) { p.assets.append(asset) }
                let name = sound.isMusic ? "Music" : "Sound effects", span = TimeSpan(p.snap(start), p.snap(start) + asset.duration)
                let free = p.audioTracks.first { t in t.name.hasPrefix(name) && !t.locked && !t.clips.contains { $0.start < span.end - 1e-3 && $0.end > span.start + 1e-3 } }?.id
                let track = free ?? { let n = p.audioTracks.filter { $0.name.hasPrefix(name) }.count, id = p.addTrack(.audio, name: n == 0 ? name : "\(name) \(n + 1)"); if sound.isMusic { p.tracks[p.trackIndex(id)!].syncLock = false }; return id }()
                let id = try p.place(asset: asset, at: start, track: track)[0]
                p.update([id]) { $0.volume = volume; $0.name = sound.title }
                let c = p.clip(id)!
                return (id, c.start, c.end)
            }
        }
    }

    /// Pans a wide clip to keep its subject inside a narrower canvas.
    public static func reframe(_ s: EditorSession, _ id: String) async throws -> Int {
        guard let c = s.project.clip(id), let a = s.project.asset(c.assetID), a.kind == .video else { throw ReverieError("Auto reframe needs a video clip") }
        let path = try await VideoAnalysis.subjectPath(a.url, TimeSpan(c.sourceIn, c.sourceIn + c.sourceDuration))
        guard !path.isEmpty else { throw ReverieError("No clear subject was found in '\(a.name)'") }
        let W = Double(s.project.settings.width), H = Double(s.project.settings.height), k = max(W / Double(a.width), H / Double(a.height))
        let overX = max(0, (Double(a.width) * k / W - 1) / 2), overY = max(0, (Double(a.height) * k / H - 1) / 2)
        func keys(_ v: KeyPath<(time: Double, x: Double, y: Double), Double>, _ over: Double, _ scaled: Double) -> [Keyframe] {
            var out: [Keyframe] = []
            for p in path {
                let local = c.reversed ? (c.sourceIn + c.sourceDuration - p.time) / c.speed : (p.time - c.sourceIn) / c.speed
                let val = ((0.5 - p[keyPath: v]) * scaled).clamped(-over, over)
                // Hold still for small movements, so the crop doesn't drift around a seated speaker.
                if let last = out.last, abs(last.value - val) < 0.035 { continue }
                if let last = out.last, local - last.time > 0.8 { out.append(Keyframe(local - 0.6, last.value, .easeInOut)) }
                out.append(Keyframe(local.clamped(0, c.duration), val, .easeInOut))
            }
            return out.sorted { $0.time < $1.time }
        }
        let kx = keys(\.x, overX, Double(a.width) * k / W), ky = keys(\.y, overY, Double(a.height) * k / H)
        s.edit("Auto reframe") { p in
            p.update([id]) { c in
                c.transform.fit = .fill; c.transform.scale = 1; c.transform.x = 0; c.transform.y = 0
                c.keyframes["x"] = overX > 0.001 ? kx : nil; c.keyframes["y"] = overY > 0.001 ? ky : nil; c.keyframes["scale"] = nil
            }
        }
        return max(kx.count, ky.count)
    }

    public static func stabilise(_ s: EditorSession, _ id: String, strength: Double = 1) async throws -> Double {
        guard let c = s.project.clip(id), let a = s.project.asset(c.assetID), a.kind == .video, !c.freeze else { throw ReverieError("Stabilise needs a video clip") }
        let r = try await VideoAnalysis.stabilise(a.url, TimeSpan(c.sourceIn, c.sourceIn + c.sourceDuration), strength: strength)
        let W = Double(s.project.settings.width), H = Double(s.project.settings.height)
        let k = (c.transform.fit == .fill ? max : min)(W / Double(a.width), H / Double(a.height)) * r.zoom
        s.edit("Stabilise") { p in
            p.update([id]) { c in
                func keys(_ v: (Double, Double) -> Double, _ base: Double) -> [Keyframe] {
                    r.path.map { q in Keyframe(((c.reversed ? c.sourceIn + c.sourceDuration - q.time : q.time - c.sourceIn) / c.speed).clamped(0, c.duration), base + v(q.x, q.y), .linear) }.sorted { $0.time < $1.time }
                }
                c.keyframes["x"] = keys({ x, _ in x * Double(a.width) * k / W }, c.transform.x)
                c.keyframes["y"] = keys({ _, y in y * Double(a.height) * k / H }, c.transform.y)
                c.transform.scale = max(c.transform.scale, r.zoom)
            }
        }
        return r.zoom
    }
}
