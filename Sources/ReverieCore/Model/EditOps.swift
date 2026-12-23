import Foundation

public enum InsertMode: String, Sendable { case overwrite, insert }
public enum TrimEdge: String, Sendable { case start, end }

public struct TimeSpan: Hashable, Sendable, Codable {
    public var start, end: Double
    public init(_ start: Double, _ end: Double) { self.start = start; self.end = end }
    public var length: Double { end - start }
    public func contains(_ t: Double) -> Bool { t >= start && t < end }

    /// Sorted, non-overlapping union.
    public static func merged(_ spans: [TimeSpan], gap: Double = 0) -> [TimeSpan] {
        var out: [TimeSpan] = []
        for s in spans.filter({ $0.length > 0 }).sorted(by: { $0.start < $1.start }) {
            if let last = out.last, s.start <= last.end + gap { out[out.count - 1].end = max(last.end, s.end) } else { out.append(s) }
        }
        return out
    }
}

/// Every edit is a mutation of the value-type `Project`, so undo is a snapshot and edits are easy to test.
extension Project {
    static let eps = 1e-6

    public var frame: Double { settings.frameDuration.seconds }
    public func snap(_ t: Double) -> Double { (t / frame).rounded() * frame }

    // MARK: Tracks

    @discardableResult
    public mutating func addTrack(_ kind: TrackKind, name: String? = nil) -> String {
        let n = tracks.filter { $0.kind == kind }.count + 1
        let track = Track(kind, name ?? "\(kind == .video ? "Video" : "Audio") \(n)")
        if kind == .video { tracks.insert(track, at: tracks.lastIndex { $0.kind == .video }.map { $0 + 1 } ?? 0) } else { tracks.append(track) }
        return track.id
    }

    public mutating func removeTrack(_ id: String) throws {
        guard let i = trackIndex(id) else { throw ReverieError("No track '\(id)'") }
        guard tracks.filter({ $0.kind == tracks[i].kind }).count > 1 else { throw ReverieError("A project needs at least one \(tracks[i].kind.rawValue) track") }
        tracks.remove(at: i)
    }

    public mutating func moveTrack(_ id: String, by delta: Int) {
        guard let i = trackIndex(id) else { return }
        let j = i + delta
        guard tracks.indices.contains(j), tracks[j].kind == tracks[i].kind else { return }
        tracks.swapAt(i, j)
    }

    /// First track of `kind` whose span is free, creating one if every track is occupied.
    public mutating func freeTrack(_ kind: TrackKind, _ span: TimeSpan, above floor: Int = -1) -> String {
        for (i, t) in tracks.enumerated() where t.kind == kind && i > floor && !t.locked {
            if !t.clips.contains(where: { $0.start < span.end - Self.eps && $0.end > span.start + Self.eps }) { return t.id }
        }
        return addTrack(kind)
    }

    func requireTrack(_ id: String) throws -> Int {
        guard let i = trackIndex(id) else { throw ReverieError("No track '\(id)'") }
        guard !tracks[i].locked else { throw ReverieError("Track '\(tracks[i].name)' is locked") }
        return i
    }
    func requireClip(_ id: String) throws -> (track: Int, clip: Int) {
        guard let l = locate(id) else { throw ReverieError("No clip '\(id)'") }
        guard !tracks[l.track].locked else { throw ReverieError("Track '\(tracks[l.track].name)' is locked") }
        return l
    }

    // MARK: Insert & clear

    static func accepts(_ track: Track, _ clip: Clip, _ project: Project) -> Bool {
        if track.kind == .video { return project.asset(clip.assetID)?.kind != .audio }
        guard let a = project.asset(clip.assetID) else { return false }
        return a.kind == .audio || a.hasAudio
    }

    /// Removes everything on a track inside a span, trimming clips that straddle its edges.
    mutating func clear(track i: Int, _ span: TimeSpan) {
        guard span.length > Self.eps else { return }
        var out: [Clip] = []
        for c in tracks[i].clips {
            if c.end <= span.start + Self.eps || c.start >= span.end - Self.eps { out.append(c); continue }
            let hasHead = c.start < span.start - Self.eps
            if hasHead { out.append(c.piece(from: 0, to: span.start - c.start, newID: false)) }
            if c.end > span.end + Self.eps { out.append(c.piece(from: span.end - c.start, to: c.duration, newID: hasHead)) }
        }
        tracks[i].clips = out
    }

    /// Splits clips crossing `t` and pushes everything after it later by `amount` on all sync-locked tracks.
    /// `only` limits the change to those tracks and leaves markers alone.
    mutating func openGap(at t: Double, _ amount: Double, primary: Int, only: Set<Int>? = nil) {
        for i in tracks.indices where !tracks[i].locked && (i == primary || (only?.contains(i) ?? tracks[i].syncLock)) {
            var out: [Clip] = []
            for c in tracks[i].clips {
                if c.end <= t + Self.eps { out.append(c) }
                else if c.start >= t - Self.eps { var m = c; m.start = snap(c.start + amount); out.append(m) }
                else {
                    out.append(c.piece(from: 0, to: t - c.start, newID: false))
                    var tail = c.piece(from: t - c.start, to: c.duration, newID: true)
                    tail.start = snap(tail.start + amount)
                    out.append(tail)
                }
            }
            tracks[i].clips = out
        }
        guard only == nil else { return }
        for m in markers.indices where markers[m].time >= t - Self.eps { markers[m].time += amount }
    }

    @discardableResult
    public mutating func insert(_ clip: Clip, track trackID: String, mode: InsertMode = .overwrite) throws -> String {
        let i = try requireTrack(trackID)
        guard Self.accepts(tracks[i], clip, self) else { throw ReverieError("That clip can't go on the \(tracks[i].kind.rawValue) track '\(tracks[i].name)'") }
        var c = clip
        c.start = max(0, snap(c.start))
        c.duration = max(frame, snap(c.duration))
        if mode == .insert { openGap(at: c.start, c.duration, primary: i) } else { clear(track: i, TimeSpan(c.start, c.end)) }
        tracks[i].clips.append(c)
        tidy(i)
        return c.id
    }

    mutating func tidy(_ i: Int) {
        let half = frame * 0.5
        tracks[i].clips.removeAll { $0.duration < half }
        tracks[i].clips.sort { $0.start < $1.start }
    }

    /// Places a media asset; footage with sound also gets a linked clip on an audio track.
    @discardableResult
    public mutating func place(asset: MediaAsset, at t: Double, track trackID: String? = nil, sourceIn: Double = 0, duration: Double? = nil,
                               mode: InsertMode = .overwrite, withAudio: Bool = true) throws -> [String] {
        let start = max(0, snap(t))
        let available = asset.kind == .image ? 86_400 : max(frame, asset.duration - sourceIn)
        guard asset.kind == .image || sourceIn < asset.duration else { throw ReverieError("source_in \(sourceIn)s is past the end of '\(asset.name)' (\(asset.duration)s)") }
        let length = max(frame, (min(duration ?? (asset.kind == .image ? 5 : available), available) / frame + 1e-4).rounded(.down) * frame)
        var clip = Clip(.media(asset.id), start: start, duration: length)
        clip.name = asset.name
        clip.sourceIn = max(0, sourceIn)
        let kind: TrackKind = asset.kind == .audio ? .audio : .video
        let span = TimeSpan(start, start + length)
        let target = try trackID.map { id in
            guard let i = trackIndex(id) else { throw ReverieError("No track '\(id)'") }
            guard tracks[i].kind == kind else { throw ReverieError("'\(asset.name)' needs \(kind == .video ? "a video" : "an audio") track, but '\(tracks[i].name)' is \(tracks[i].kind.rawValue)") }
            return id
        } ?? (mode == .insert ? tracks.first { $0.kind == kind && !$0.locked }?.id ?? addTrack(kind) : freeTrack(kind, span))
        guard kind == .video, asset.hasAudio, withAudio else { return [try insert(clip, track: target, mode: mode)] }
        clip.linkID = NewID.make("link")
        let videoID = try insert(clip, track: target, mode: mode)
        var audio = clip
        audio.id = NewID.make("clip")
        // The insert already opened the gap on every synced track, so the audio lands in free space.
        let audioID = try insert(audio, track: freeTrack(.audio, span), mode: .overwrite)
        return [videoID, audioID]
    }

    // MARK: Split, trim, move, delete

    public func linked(_ id: String) -> [String] {
        guard let link = clip(id)?.linkID else { return [id] }
        return allClips.filter { $0.linkID == link }.map(\.id)
    }
    public func withLinked(_ ids: some Sequence<String>) -> [String] {
        var seen = Set<String>(), out: [String] = []
        for id in ids { for l in linked(id) where seen.insert(l).inserted { out.append(l) } }
        return out
    }

    /// Splits a clip and anything linked to it. Returns the ids of the right-hand pieces.
    @discardableResult
    public mutating func split(_ id: String, at time: Double) throws -> [String] {
        let t = snap(time)
        let anchor = try requireClip(id), base = tracks[anchor.track].clips[anchor.clip]
        guard t > base.start + Self.eps, t < base.end - Self.eps else { throw ReverieError("\(time.r3.text())s is outside clip '\(id)' (\(base.start.r3.text())–\(base.end.r3.text())s)") }
        let newLink = base.linkID == nil ? nil : NewID.make("link")
        var made: [String] = []
        for cid in linked(id) {
            guard let l = locate(cid), !tracks[l.track].locked else { continue }
            let c = tracks[l.track].clips[l.clip]
            guard t > c.start + Self.eps, t < c.end - Self.eps else { continue }
            var right = c.piece(from: t - c.start, to: c.duration, newID: true)
            right.linkID = newLink
            tracks[l.track].clips[l.clip] = c.piece(from: 0, to: t - c.start, newID: false)
            tracks[l.track].clips.insert(right, at: l.clip + 1)
            if cid == id { made.insert(right.id, at: 0) } else { made.append(right.id) }
        }
        return made
    }

    @discardableResult
    public mutating func splitAll(at time: Double) -> [String] {
        let t = snap(time)
        var made: [String] = [], done = Set<String>()
        for id in tracks.filter({ !$0.locked }).flatMap(\.clips).filter({ $0.start < t - Self.eps && $0.end > t + Self.eps }).map(\.id) where !done.contains(id) {
            done.formUnion(linked(id))
            made += (try? split(id, at: t)) ?? []
        }
        return made
    }

    /// How far an edge may move given the media available and the neighbouring clips.
    public func trimLimits(_ id: String, _ edge: TrimEdge, ripple: Bool) -> ClosedRange<Double> {
        guard let l = locate(id) else { return 0...0 }
        let clips = tracks[l.track].clips, c = clips[l.clip]
        var before = Double.infinity, after = Double.infinity
        if let a = asset(c.assetID), a.kind != .image, !c.freeze {
            let head = c.sourceIn / c.speed, tail = max(0, a.duration - c.sourceIn - c.sourceDuration) / c.speed
            before = c.reversed ? tail : head
            after = c.reversed ? head : tail
        }
        if edge == .start {
            let wall = ripple ? -Double.infinity : (l.clip > 0 ? clips[l.clip - 1].end : 0)
            let top = c.end - frame
            return min(top, max(ripple ? -Double.infinity : 0, max(wall, c.start - before)))...top
        }
        let wall = ripple ? Double.infinity : (l.clip + 1 < clips.count ? clips[l.clip + 1].start : .infinity)
        return (c.start + frame)...max(c.start + frame, min(wall, c.end + after))
    }

    /// Moves one edge of a clip (and linked clips) to a timeline time, limited by the available media.
    public mutating func trim(_ id: String, _ edge: TrimEdge, to time: Double, ripple: Bool = false) throws {
        _ = try requireClip(id)
        let ids = linked(id).filter { locate($0).map { !tracks[$0.track].locked } ?? false }
        let original = clip(id)!
        let peers = ids.filter { cid in
            guard let c = clip(cid) else { return false }
            return cid == id || abs((edge == .start ? c.start - original.start : c.end - original.end)) < frame
        }
        var t = snap(time)
        for cid in peers { let r = trimLimits(cid, edge, ripple: ripple); t = t.clamped(r.lowerBound, r.upperBound) }
        // Round towards the clip so a limit that falls between frames never reads past the media.
        t = edge == .start ? (t / frame - 1e-4).rounded(.up) * frame : (t / frame + 1e-4).rounded(.down) * frame
        let delta = edge == .start ? t - original.start : t - original.end
        guard abs(delta) > Self.eps else { return }
        for cid in peers {
            let l = locate(cid)!
            var c = tracks[l.track].clips[l.clip]
            if edge == .start {
                c = c.extended(head: -delta, tail: 0)
                if ripple { c.start = original.start }
            } else {
                c = c.extended(head: 0, tail: delta)
            }
            tracks[l.track].clips[l.clip] = c
        }
        if ripple {
            let pivot = original.end - Self.eps, shift = edge == .start ? -delta : delta
            let touched = Set(peers)
            for i in tracks.indices where !tracks[i].locked && tracks[i].syncLock {
                for j in tracks[i].clips.indices where !touched.contains(tracks[i].clips[j].id) && tracks[i].clips[j].start >= pivot {
                    tracks[i].clips[j].start = max(0, snap(tracks[i].clips[j].start + shift))
                }
                resolveOverlaps(i)
            }
        }
        for i in tracks.indices { tidy(i) }
    }

    /// Pushes later clips right where an edit made neighbours collide.
    mutating func resolveOverlaps(_ i: Int) {
        tracks[i].clips.sort { $0.start < $1.start }
        for j in tracks[i].clips.indices.dropFirst() where tracks[i].clips[j].start < tracks[i].clips[j - 1].end - Self.eps {
            tracks[i].clips[j].start = snap(tracks[i].clips[j - 1].end)
        }
    }

    /// Slides the media inside a clip without moving the clip.
    public mutating func slip(_ id: String, by seconds: Double) throws {
        _ = try requireClip(id)
        for cid in linked(id) {
            let l = locate(cid)!, c = tracks[l.track].clips[l.clip]
            guard let a = asset(c.assetID), a.kind != .image else { continue }
            tracks[l.track].clips[l.clip].sourceIn = (c.sourceIn + seconds).clamped(0, max(0, a.duration - c.sourceDuration))
        }
    }

    /// Moves clips by a time offset; `trackDelta` shifts them between tracks of the same kind. Overwrites what they land on.
    public mutating func move(_ ids: [String], by delta: Double, trackDelta: Int = 0, toTrack: String? = nil) throws {
        let moving = withLinked(ids)
        var picked: [(clip: Clip, track: Int)] = []
        for id in moving { let l = try requireClip(id); picked.append((tracks[l.track].clips[l.clip], l.track)) }
        guard !picked.isEmpty else { return }
        let earliest = picked.map(\.clip.start).min() ?? 0
        let d = max(snap(delta), -earliest)
        // A track change applies to clips of the kind that was grabbed; the rest keep their tracks.
        let kind = tracks[picked[0].track].kind, primary = Set(ids.filter { tracks[locate($0)!.track].kind == kind }), set = Set(moving)
        for i in tracks.indices { tracks[i].clips.removeAll { set.contains($0.id) } }
        for var (c, origin) in picked {
            c.start = snap(c.start + d)
            var dest = origin
            if primary.contains(c.id) {
                if let toTrack, let i = trackIndex(toTrack), tracks[i].kind == tracks[origin].kind { dest = i }
                else if trackDelta != 0 {
                    let same = tracks.indices.filter { tracks[$0].kind == tracks[origin].kind }
                    dest = same[(same.firstIndex(of: origin)! + trackDelta).clamped(0, same.count - 1)]
                }
            }
            guard !tracks[dest].locked else { throw ReverieError("Track '\(tracks[dest].name)' is locked") }
            clear(track: dest, TimeSpan(c.start, c.end))
            tracks[dest].clips.append(c)
            tidy(dest)
        }
    }

    /// The cut nearest to `t` on a track, where dragged clips are inserted.
    public func insertionPoint(track id: String, near t: Double, excluding ids: Set<String> = []) -> Double {
        guard let i = trackIndex(id) else { return max(0, snap(t)) }
        let clips = tracks[i].clips.filter { !ids.contains($0.id) }
        guard let c = clips.first(where: { t > $0.start && t < $0.end }) else { return max(0, snap(t)) }
        return t < c.start + c.duration / 2 ? c.start : c.end
    }

    /// Lifts clips out, closes the hole they leave, and inserts them at `time`, pushing later clips along.
    /// Only the tracks involved and those linked to them change, so music and titles stay where they are.
    public mutating func rearrange(_ ids: [String], to time: Double, trackDelta: Int = 0) throws {
        let all = withLinked(ids), set = Set(all)
        var picked: [Clip] = []
        for id in all { let l = try requireClip(id); picked.append(tracks[l.track].clips[l.clip]) }
        guard let from = picked.map(\.start).min(), let to = picked.map(\.end).max() else { return }
        let homes = Dictionary(uniqueKeysWithValues: all.map { ($0, tracks[locate($0)!.track].id) })
        // Snap to a cut on the destination track before anything moves, so the result matches the indicator the user saw.
        let anchor = tracks.firstIndex { $0.id == homes[ids[0]] }!
        let same = tracks.indices.filter { tracks[$0].kind == tracks[anchor].kind }
        func shifted(_ i: Int, _ id: String) -> Int { ids.contains(id) ? same[(same.firstIndex(of: i).map { $0 + trackDelta } ?? 0).clamped(0, same.count - 1)] : i }
        var t = insertionPoint(track: tracks[shifted(anchor, ids[0])].id, near: time, excluding: set)
        if t > from, t < to { t = from }
        var affected = Set(all.map { locate($0)!.track }).union([shifted(anchor, ids[0])])
        let links = Set(affected.flatMap { tracks[$0].clips.compactMap(\.linkID) })
        affected.formUnion(tracks.indices.filter { tracks[$0].clips.contains { $0.linkID.map(links.contains) ?? false } })
        for i in affected { tracks[i].clips.removeAll { set.contains($0.id) } }
        closeGap(TimeSpan(from, to), only: affected)
        if t >= to - Self.eps { t = max(0, t - (to - from)) }
        openGap(at: snap(t), to - from, primary: shifted(anchor, ids[0]), only: affected)
        for c in picked {
            guard let home = trackIndex(homes[c.id]!) else { continue }
            let i = tracks[home].kind == tracks[anchor].kind ? shifted(home, c.id) : home
            guard !tracks[i].locked else { throw ReverieError("Track '\(tracks[i].name)' is locked") }
            var m = c
            m.start = snap(t + c.start - from)
            clear(track: i, TimeSpan(m.start, m.end))
            tracks[i].clips.append(m)
            tidy(i)
        }
    }

    public mutating func delete(_ ids: [String], ripple: Bool = false) throws {
        let all = withLinked(ids)
        var spans: [TimeSpan] = []
        for id in all { let l = try requireClip(id); let c = tracks[l.track].clips[l.clip]; spans.append(TimeSpan(c.start, c.end)) }
        let set = Set(all)
        for i in tracks.indices { tracks[i].clips.removeAll { set.contains($0.id) } }
        guard ripple else { return }
        // Only close time that is now empty on every synced track holding the main content.
        for span in TimeSpan.merged(spans).reversed() { closeGap(span) }
    }

    /// Closes a span on synced tracks. Clips on other tracks that overlap the span keep their length.
    mutating func closeGap(_ span: TimeSpan, only: Set<Int>? = nil) {
        for i in tracks.indices where !tracks[i].locked && (only?.contains(i) ?? tracks[i].syncLock) {
            for j in tracks[i].clips.indices where tracks[i].clips[j].start >= span.end - Self.eps {
                tracks[i].clips[j].start = max(0, snap(tracks[i].clips[j].start - span.length))
            }
            resolveOverlaps(i)
        }
        guard only == nil else { return }
        for m in markers.indices where markers[m].time >= span.end { markers[m].time -= span.length }
    }

    /// Removes time ranges from every synced track and closes the gaps: the core of transcript and silence editing.
    public mutating func cutRanges(_ ranges: [TimeSpan]) {
        let cuts = TimeSpan.merged(ranges.map { TimeSpan(max(0, snap($0.start)), snap($0.end)) })
        guard !cuts.isEmpty else { return }
        func removedBefore(_ t: Double) -> Double { cuts.reduce(0) { $0 + max(0, min(t, $1.end) - $1.start) } }
        var relink: [String: [Int: String]] = [:]
        for i in tracks.indices where !tracks[i].locked && tracks[i].syncLock {
            var out: [Clip] = []
            for c in tracks[i].clips {
                var cursor = c.start, first = true, pieceIndex = 0
                let inside = cuts.filter { $0.end > c.start + Self.eps && $0.start < c.end - Self.eps }
                if inside.isEmpty { var m = c; m.start = snap(c.start - removedBefore(c.start)); out.append(m); continue }
                func emit(_ a: Double, _ b: Double) {
                    guard b - a > frame * 0.5 else { return }
                    var p = c.piece(from: a - c.start, to: b - c.start, newID: !first)
                    p.start = snap(a - removedBefore(a))
                    if let link = c.linkID {
                        // Video and audio pieces cut at the same place stay linked to each other.
                        let key = Int((a / frame).rounded())
                        let id = relink[link]?[key] ?? (first ? link : NewID.make("link"))
                        relink[link, default: [:]][key] = id
                        p.linkID = id
                    }
                    if p.text.map({ $0.isCaption && $0.words.isEmpty }) != true { out.append(p) }
                    first = false; pieceIndex += 1
                }
                for cut in inside { emit(cursor, min(cut.start, c.end)); cursor = max(cursor, cut.end) }
                emit(cursor, c.end)
            }
            tracks[i].clips = out
            tidy(i)
            resolveOverlaps(i)
        }
        for m in markers.indices { markers[m].time -= removedBefore(markers[m].time) }
    }

    public mutating func closeGaps(track id: String) throws {
        let i = try requireTrack(id)
        var t = 0.0
        for gap in gaps(track: i).reversed() { closeGap(gap); t += gap.length }
    }
    public func gaps(track i: Int) -> [TimeSpan] {
        var out: [TimeSpan] = [], t = 0.0
        for c in tracks[i].clips { if c.start > t + frame * 0.5 { out.append(TimeSpan(t, c.start)) }; t = max(t, c.end) }
        return out
    }

    // MARK: Speed, freeze, duplicate, link

    public mutating func setSpeed(_ id: String, _ speed: Double, ripple: Bool = true) throws {
        _ = try requireClip(id)
        guard (0.1...16).contains(speed) else { throw ReverieError("Speed must be between 0.1 and 16") }
        let original = clip(id)!
        for cid in linked(id) {
            guard let l = locate(cid), !tracks[l.track].locked else { continue }
            var c = tracks[l.track].clips[l.clip]
            guard c.assetID != nil, asset(c.assetID)?.kind != .image else { throw ReverieError("Speed applies to video and audio clips only") }
            let ratio = c.speed / speed
            c.duration = max(frame, ((c.duration * ratio) / frame + 1e-4).rounded(.down) * frame)
            c.speed = speed
            for (k, keys) in c.keyframes { c.keyframes[k] = keys.map { Keyframe($0.time * ratio, $0.value, $0.easing) } }
            tracks[l.track].clips[l.clip] = c
        }
        let delta = clip(id)!.end - original.end
        let ids = Set(linked(id))
        for i in tracks.indices where !tracks[i].locked && tracks[i].syncLock {
            for j in tracks[i].clips.indices where !ids.contains(tracks[i].clips[j].id) && tracks[i].clips[j].start >= original.end - Self.eps && (ripple || delta > 0) {
                tracks[i].clips[j].start = max(0, snap(tracks[i].clips[j].start + delta))
            }
            resolveOverlaps(i)
        }
    }

    /// Inserts a still of the frame at `time` and pushes the rest of the timeline later.
    @discardableResult
    public mutating func freezeFrame(_ id: String, at time: Double, duration: Double) throws -> String {
        let l = try requireClip(id), c = tracks[l.track].clips[l.clip]
        guard tracks[l.track].kind == .video, c.assetID != nil else { throw ReverieError("Freeze frames need a video clip") }
        var f = c
        f.id = NewID.make("clip"); f.linkID = nil; f.freeze = true; f.speed = 1; f.reversed = false
        f.sourceIn = c.sourceTime(at: snap(time)); f.start = snap(time); f.duration = duration
        f.keyframes = [:]; f.transitionIn = nil; f.videoFadeIn = 0; f.videoFadeOut = 0
        return try insert(f, track: tracks[l.track].id, mode: .insert)
    }

    @discardableResult
    public mutating func duplicate(_ ids: [String]) throws -> [String] {
        let all = withLinked(ids).compactMap { id in locate(id).map { (tracks[$0.track].id, tracks[$0.track].clips[$0.clip]) } }
        guard let first = all.map(\.1.start).min(), let last = all.map(\.1.end).max() else { return [] }
        var links: [String: String] = [:], made: [String] = []
        for (track, var c) in all {
            c.id = NewID.make("clip")
            if let l = c.linkID { links[l] = links[l] ?? NewID.make("link"); c.linkID = links[l] }
            c.start += last - first
            made.append(try insert(c, track: track))
        }
        return made
    }

    public mutating func link(_ ids: [String]) { let l = NewID.make("link"); update(ids) { $0.linkID = l } }
    public mutating func unlink(_ ids: [String]) { update(withLinked(ids)) { $0.linkID = nil } }

    public mutating func update(_ ids: [String], _ body: (inout Clip) -> Void) {
        for id in ids { if let l = locate(id) { body(&tracks[l.track].clips[l.clip]) } }
    }

    public mutating func removeAsset(_ id: String) {
        assets.removeAll { $0.id == id }
        for i in tracks.indices { tracks[i].clips.removeAll { $0.assetID == id } }
    }

    // MARK: Lookup & validation

    public func snapPoints(excluding ids: Set<String>) -> [Double] {
        var pts: Set<Double> = [0]
        for c in allClips where !ids.contains(c.id) { pts.insert(c.start); pts.insert(c.end) }
        for m in markers { pts.insert(m.time) }
        return pts.sorted()
    }

    /// Structural invariants; used by the test suite and after AI edits.
    public func problems() -> [String] {
        var out: [String] = []
        var ids = Set<String>()
        for t in tracks {
            for (i, c) in t.clips.enumerated() {
                if !ids.insert(c.id).inserted { out.append("duplicate clip id \(c.id)") }
                if c.duration < frame * 0.5 { out.append("\(c.id) is shorter than a frame") }
                if c.start < -Self.eps { out.append("\(c.id) starts before 0") }
                if abs(c.start - snap(c.start)) > 1e-4 { out.append("\(c.id) start is off the frame grid") }
                if i > 0, c.start < t.clips[i - 1].end - 1e-4 { out.append("\(c.id) overlaps \(t.clips[i - 1].id) on \(t.name)") }
                if let id = c.assetID {
                    guard let a = asset(id) else { out.append("\(c.id) refers to missing media"); continue }
                    if a.kind != .image, !c.freeze, c.sourceIn < -1e-3 || c.sourceIn + c.sourceDuration > a.duration + frame * max(1, c.speed) { out.append("\(c.id) reads past its media") }
                }
            }
        }
        return out
    }
}

extension Clip {
    /// Grows (positive) or shrinks (negative) either end, keeping the picture under each remaining frame unchanged.
    func extended(head: Double, tail: Double) -> Clip {
        var c = self
        c.start = start - head
        c.duration = duration + head + tail
        if !freeze { c.sourceIn = max(0, sourceIn - (reversed ? tail : head) * speed) }
        if head != 0 {
            c.keyframes = keyframes.mapValues { $0.map { Keyframe($0.time + head, $0.value, $0.easing) } }
            if var t = text, !t.words.isEmpty {
                t.words = t.words.map { WordTiming($0.text, $0.start + head, $0.end + head, color: $0.color) }
                c.content = .text(t)
            }
        }
        return c
    }
}
