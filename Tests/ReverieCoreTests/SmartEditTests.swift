import Testing
import Foundation
@testable import ReverieCore

/// Checks that the smart edits do what they promise, not only that they run.
@MainActor @Suite struct SmartEditTests {
    func session(_ f: [String]) async throws -> (EditorSession, [MediaAsset]) { let s = EditorSession(); s.autosave = false; return (s, try await s.importMedia(f.map(Fixtures.url))) }

    @Test func stabiliseReducesShake() async throws {
        let (s, a) = try await session(["shaky.mp4"])
        let id = try s.edit("add") { p in p.settings.width = 1280; p.settings.height = 720; return try p.place(asset: a[0], at: 0)[0] }
        func shake(_ n: String) async throws -> Double {
            let u = Fixtures.out("mp4"); _ = try await Exporter.export(s.project, to: u, settings: ExportSettings(format: .h264, quality: .max))
            let m = try await VideoAnalysis.stabilise(u, TimeSpan(0, 4)).path
            return (m.reduce(0) { $0 + $1.x * $1.x + $1.y * $1.y } / Double(m.count)).squareRoot() * 1280
        }
        let before = try await shake("before")
        let zoom = try await SmartEdits.stabilise(s, id)
        let after = try await shake("after")
        print("shake: \(String(format: "%.1f → %.1f px, zoom %.3f", before, after, zoom))")
        #expect(before > 5 && after < before * 0.35 && zoom < 1.15)
    }

    @Test func reframeFollowsTheSubject() async throws {
        let (s, a) = try await session(["mover.mp4"])
        let id = try s.edit("add") { p in p.settings.width = 608; p.settings.height = 1080; return try p.place(asset: a[0], at: 0)[0] }
        _ = try await SmartEdits.reframe(s, id)
        var seen = 0
        for f in try await FrameGrabber.frames(s.project, at: [0.5, 1.5, 2.5, 3.5, 4.5], maxDimension: 540) {
            let p = Pixels(f); if (0..<20).contains(where: { p.at((Double($0) + 0.5) / 20, 530.0 / 1080).x > 0.7 }) { seen += 1 }
        }
        #expect(seen == 5, "the moving disc stays in the narrow frame (\(seen)/5)")
    }

    @Test func musicDropsUnderSpeechAndLoudnessLands() async throws {
        let (s, a) = try await session(["voice.wav", "beat.m4a"])
        let music = try s.edit("add") { p -> String in try p.place(asset: a[0], at: 2); let t = p.addTrack(.audio); return try p.place(asset: a[1], at: 0, track: t)[0] }
        _ = try await SmartEdits.duck(s, music: [music])
        let c = s.project.clip(music)!
        #expect(TimelineBuilder.level(c, at: 0.5) == 1 && abs(TimelineBuilder.level(c, at: 2.6) - 0.2) < 0.01 && TimelineBuilder.level(c, at: 18) == 1, "full level, then −14 dB under the voice, then back")
        let r = try await SmartEdits.normaliseLoudness(s, target: -23)
        let m = try await AudioAnalysis.measureMix(s.project)
        #expect(!r.limited && abs(m.lufs + 23) < 0.5, "\(m.lufs) LUFS")
        #expect(m.peakDB < 0)
    }

    @Test func pausesAndFillersAreGone() async throws {
        let (s, a) = try await session(["voice.wav"])
        try s.edit("add") { try $0.place(asset: a[0], at: 0) }
        try await s.transcribeTimeline()
        #expect(!SmartEdits.fillerRanges(s).isEmpty)
        s.edit("fillers") { $0.cutRanges(SmartEdits.fillerRanges(s).map(\.0)) }
        let quiet = try await SmartEdits.silences(s.project, minimum: 0.6)
        s.edit("pauses") { $0.cutRanges(quiet) }
        let u = Fixtures.out("wav"); _ = try await Exporter.export(s.project, to: u, settings: ExportSettings(format: .audioWAV))
        let t = try await Transcriber.transcribe(u), said = t.text.lowercased()
        #expect(!said.contains(" um") && said.contains("welcome to the show") && said.contains("very fast"), "\(t.text)")
        #expect(try await AudioAnalysis.silences(u, minimum: 0.6).isEmpty)
        #expect(try SmartEdits.addCaptions(s) > 1 && s.project.problems().isEmpty)
    }

    @Test func unusualFormatsImport() async throws {
        let a30 = try await Fixtures.asset("a30.mp4")
        let (s, a) = try await session(["x.mkv", "vp9.webm", "tone.mp3"])
        #expect(a.count == 3 && a[0].width == 1920 && a[0].codec == a30.codec, "\(a.map(\.codec)) keeps the original picture")
        #expect(a[1].width == 640 && abs(a[1].duration - 2) < 0.1 && a[2].kind == .audio)
        #expect(a[0].path.contains("/Converted/") && !a[0].path.hasPrefix(Paths.cache.path), "a cleared cache must not remove project media")
        try s.edit("add") { p in try p.place(asset: a[0], at: 0); try p.place(asset: a[1], at: 2) }
        #expect(Pixels(try await FrameGrabber.frame(s.project, at: 1)).barcode() == 30, "the picture is untouched")
    }
}
