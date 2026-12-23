import Testing
import Foundation
@testable import ReverieCore

@Suite struct EditTests {
    func asset(_ kind: MediaKind = .video, _ d: Double = 60) -> MediaAsset { var a = MediaAsset(); a.kind = kind; a.duration = d; a.hasAudio = kind != .image; a.width = 1920; a.height = 1080; a.fps = 30; a.name = "m"; return a }

    @Test func placeSplitTrimDelete() throws {
        var p = Project(); let a = asset(); p.assets = [a]
        let ids = try p.place(asset: a, at: 0, duration: 10)
        #expect(ids.count == 2 && p.clip(ids[0])?.linkID == p.clip(ids[1])?.linkID)
        let right = try p.split(ids[0], at: 4)
        #expect(right.count == 2 && p.clip(right[0])!.sourceIn == 4 && p.clip(right[0])!.linkID == p.clip(right[1])!.linkID && p.clip(right[0])!.linkID != p.clip(ids[0])!.linkID)
        try p.trim(right[0], .start, to: 5)
        #expect(p.clip(right[1])!.start == 5 && p.clip(right[1])!.sourceIn == 5)
        try p.trim(right[0], .start, to: 3)
        #expect(p.clip(right[0])!.start == 4, "a trim stops at its neighbour")
        try p.delete([ids[0]], ripple: true)
        #expect(p.clip(right[0])!.start == 0 && p.allClips.count == 2 && p.problems().isEmpty)
    }

    @Test func trimStopsAtTheEndOfTheMedia() throws {
        var p = Project(); let a = asset(.video, 5.01); p.assets = [a]
        let id = try p.place(asset: a, at: 2, sourceIn: 1, duration: 2)[0]
        try p.trim(id, .end, to: 100); try p.trim(id, .start, to: 0)
        let c = p.clip(id)!
        #expect(abs(c.start - 1) < 0.04 && c.sourceIn >= 0 && c.sourceIn + c.sourceDuration <= 5.01 + 1e-6 && p.problems().isEmpty, "\(c.start) \(c.end)")
    }

    @Test func cutRangesKeepsAVInSyncAndMusicWhole() throws {
        var p = Project(); let a = asset(), m = asset(.audio); p.assets = [a, m]
        try p.place(asset: a, at: 0, duration: 20)
        let music = p.addTrack(.audio, name: "Music"); p.tracks[p.trackIndex(music)!].syncLock = false
        try p.place(asset: m, at: 0, track: music, duration: 20)
        p.cutRanges([TimeSpan(2, 3), TimeSpan(5, 7), TimeSpan(6, 8)])
        #expect(abs(p.videoTracks[0].end - 16) < 1e-6 && p.videoTracks[0].clips.count == 3 && p.tracks[p.trackIndex(music)!].clips.count == 1)
        for (v, s) in zip(p.videoTracks[0].clips, p.audioTracks[0].clips) { #expect(v.start == s.start && v.sourceIn == s.sourceIn && v.linkID == s.linkID && v.linkID != nil) }
        #expect(Set(p.videoTracks[0].clips.map(\.linkID)).count == 3 && p.problems().isEmpty)
    }

    @Test func keyframesSurviveASplit() throws {
        var c = Clip(.adjustment, start: 0, duration: 4); c.keyframes["x"] = [Keyframe(0, 0, .linear), Keyframe(4, 4, .linear)]
        let l = c.piece(from: 0, to: 1.5, newID: false), r = c.piece(from: 1.5, to: 4, newID: true)
        for t in stride(from: 0.1, to: 3.9, by: 0.3) { let got = t < 1.5 ? l.value(.x, at: t, base: 0) : r.value(.x, at: t - 1.5, base: 0); #expect(abs(got - t) < 1e-6) }
    }

    @Test func projectsRoundTripAndOldFilesOpen() throws {
        var p = Project(name: "Round trip"); let a = asset(); p.assets = [a]
        try p.place(asset: a, at: 0, duration: 3)
        var t = TextContent(); t.style.background = RGBA(1, 0, 0, 0.5); try p.insert(Clip(.text(t), start: 0, duration: 2), track: p.addTrack(.video))
        p.tracks[0].clips[0].transitionIn = Transition(.iris, 1); p.tracks[0].clips[0].effects.chromaKey = ChromaKey()
        #expect(try Project.load(p.serialized()) == p)
        let old = #"{"name":"Old","tracks":[{"id":"t","kind":"video","name":"V","clips":[{"id":"c","content":{"adjustment":{}},"start":1,"duration":2}]}]}"#
        let q = try Project.load(Data(old.utf8))
        #expect(q.tracks[0].clips[0].opacity == 1 && q.tracks[0].clips[0].start == 1 && q.settings.width == 1920)
    }

    /// Thousands of random edits must never break the timeline's invariants.
    @Test(arguments: 1...8) func randomEditsKeepTheTimelineValid(_ seed: Int) throws {
        struct RNG: RandomNumberGenerator { var s: UInt64; mutating func next() -> UInt64 { s ^= s << 13; s ^= s >> 7; s ^= s << 17; return s } }
        var g = RNG(s: UInt64(seed) &* 0x9E3779B97F4A7C15 | 1), p = Project()
        p.settings.fps = [24, 23.976, 30, 29.97, 60, 25][seed % 6]
        p.assets = [asset(.video, 30), asset(.audio, 45), asset(.image), asset(.video, 7.3)]
        for step in 0..<400 {
            let t = Double.random(in: 0...max(5, p.duration), using: &g), pick = p.allClips.randomElement(using: &g)?.id
            let before = p
            do {
                switch Int.random(in: 0..<13, using: &g) {
                case 0, 1: try p.place(asset: p.assets.randomElement(using: &g)!, at: t, sourceIn: Double.random(in: 0...6, using: &g), duration: Double.random(in: 0.1...8, using: &g), mode: Bool.random(using: &g) ? .insert : .overwrite)
                case 2, 3: if let pick { try p.split(pick, at: t) }
                case 4: if let pick { try p.trim(pick, Bool.random(using: &g) ? .start : .end, to: t, ripple: Bool.random(using: &g)) }
                case 5: if let pick { try p.move([pick], by: Double.random(in: -6...6, using: &g), trackDelta: Int.random(in: -1...1, using: &g)) }
                case 6: if let pick { try p.delete([pick], ripple: Bool.random(using: &g)) }
                case 7: p.cutRanges([TimeSpan(t, t + Double.random(in: 0...3, using: &g))])
                case 8: if let pick { try p.setSpeed(pick, Double.random(in: 0.3...4, using: &g), ripple: Bool.random(using: &g)) }
                case 9: if let pick { try p.duplicate([pick]) }
                case 10: p.splitAll(at: t)
                case 11: if let pick { try p.freezeFrame(pick, at: t, duration: 1) }
                default: if let pick { try p.slip(pick, by: Double.random(in: -3...3, using: &g)) }
                }
            } catch { p = before }
            let bad = p.problems()
            #expect(bad.isEmpty, "seed \(seed) step \(step): \(bad.prefix(3))")
            if !bad.isEmpty { return }
            if p.allClips.count > 60 { p.cutRanges([TimeSpan(0, p.duration * 0.7)]) }
        }
    }

    @Test func projectsFromBeforeStencilAndPaperStillOpen() throws {
        var p = Project(); p.tracks[0].clips = [Clip(.text(TextContent()), start: 0, duration: 2)]
        let new = String(decoding: try JSONEncoder().encode(p), as: UTF8.self)
        let old = new.replacingOccurrences(of: "\"stencil\":false,", with: "").replacingOccurrences(of: ",\"stencil\":false", with: "").replacingOccurrences(of: "\"paper\":false,", with: "").replacingOccurrences(of: ",\"paper\":false", with: "")
        #expect(new != old && !old.contains("stencil") && !old.contains("paper"))
        #expect(try Project.load(Data(old.utf8)) == p)
    }

    @Test func everyEaseStartsAndEndsWhereItShould() {
        for e in Easing.allCases where e != .hold { #expect(abs(e.apply(0)) < 1e-9 && abs(e.apply(1) - 1) < 1e-9, "\(e)") }
        // Overshoot runs a little past the target and settles; the others never do.
        let peaks = Dictionary(uniqueKeysWithValues: Easing.allCases.map { e in (e, stride(from: 0.0, through: 1, by: 0.01).map(e.apply).max()!) })
        #expect(peaks[.overshoot]! > 1.03 && peaks[.overshoot]! < 1.12)
        for e in Easing.allCases where e != .overshoot { #expect(peaks[e]! <= 1 + 1e-9, "\(e)") }
    }
}
