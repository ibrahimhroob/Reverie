import Testing
import Foundation
import AVFoundation
@testable import ReverieCore

@Suite struct RenderTests {
    func one(_ name: String, _ edit: (inout Clip) -> Void = { _ in }) async throws -> Project {
        var p = Project(); let a = try await Fixtures.asset(name); p.assets = [a]
        try p.place(asset: a, at: 0, duration: a.kind == .image ? 3 : nil, withAudio: false)
        edit(&p.tracks[0].clips[0]); return p
    }
    func solid(_ c: RGBA, _ start: Double, _ d: Double) -> Clip { var s = SolidContent(); s.color = c; return Clip(.solid(s), start: start, duration: d) }

    @Test func speedChangesPickTheRightFrames() async throws {
        var p = try await one("a30.mp4")
        try p.setSpeed(p.tracks[0].clips[0].id, 2)
        #expect(abs(p.duration - 6) < 0.001)
        let f = try await FrameGrabber.frames(p, at: [1, 3], maxDimension: 1920).map { Pixels($0).barcode() }
        #expect(abs(f[0] - 60) <= 1 && abs(f[1] - 180) <= 1, "\(f)")
    }

    @Test func reversePlaysBackwards() async throws {
        var p = try await one("a30.mp4") { $0.duration = 3; $0.sourceIn = 2; $0.reversed = true }
        p.tracks[0].clips[0].start = 0
        _ = try await DerivedMedia.shared.reversed(Fixtures.url("a30.mp4"))
        let f = try await FrameGrabber.frames(p, at: [0, 1, 2.9], maxDimension: 1920).map { Pixels($0).barcode() }
        // Source 2–5s is frames 60–149, shown last to first.
        #expect(abs(f[0] - 149) <= 1 && abs(f[1] - 119) <= 1 && abs(f[2] - 62) <= 1, "\(f)")
    }

    @Test func freezeFrameHoldsAndRipples() async throws {
        var p = try await one("a30.mp4")
        _ = try p.freezeFrame(p.tracks[0].clips[0].id, at: 4, duration: 2)
        #expect(p.problems().isEmpty && abs(p.duration - 14) < 0.001)
        let f = try await FrameGrabber.frames(p, at: [3.9, 4.1, 5.9, 6.0], maxDimension: 1920).map { Pixels($0).barcode() }
        #expect(f == [117, 120, 120, 120], "\(f)")
    }

    @Test(arguments: TransitionKind.allCases) func transitionsStartAndEndClean(_ kind: TransitionKind) async throws {
        var p = Project()
        // Full-length clips have no spare media, so this also covers held edge frames.
        let g = try await Fixtures.asset("green.mp4"), a = try await Fixtures.asset("a30.mp4")
        p.assets = [g, a]
        try p.place(asset: g, at: 0, withAudio: false)
        try p.place(asset: a, at: g.duration, track: p.tracks[0].id, withAudio: false)
        p.tracks[0].clips[1].transitionIn = Transition(kind, 1)
        let cut = p.tracks[0].clips[1].start
        let f = try await FrameGrabber.frames(p, at: [cut - 0.6, cut - 0.2, cut + 0.2, cut + 0.6], maxDimension: 960).map(Pixels.init)
        let before = f[0].at(0.05, 0.5)
        #expect(before.y > 0.6 && before.x < 0.25, "outgoing clip is untouched before the transition")
        #expect(f[3].barcode() == 18, "incoming clip is untouched after it: \(f[3].barcode())")
        #expect(f[1].meanAbsDiff(f[2]) > 0.01, "the picture changes during the transition")
        #expect(f[1].meanAbsDiff(f[0]) > 0.002 || f[2].meanAbsDiff(f[3]) > 0.002)
    }

    @Test func chromaKeyRemovesGreenAndKeepsSubject() async throws {
        var p = try await one("green.mp4") { $0.effects.chromaKey = ChromaKey() }
        p.addTrack(.video)
        p.tracks[1].clips = p.tracks[0].clips
        p.tracks[0].clips = [solid(RGBA(0.1, 0.2, 0.9), 0, 4)]
        let px = Pixels(try await FrameGrabber.frame(p, at: 0.1, maxDimension: 1280))
        let bg = px.at(0.05, 0.5), subject = px.at(0.5, 0.5)
        #expect(bg.z > 0.8 && bg.y < 0.3, "background \(bg)")
        #expect(subject.x > 0.7 && subject.z < 0.35, "subject \(subject)")
    }

    @Test func blendModesMatchTheirFormulas() async throws {
        var p = Project()
        p.addTrack(.video)
        let b = 0.6, s = 0.4
        for (mode, want) in [(BlendMode.multiply, b * s), (.screen, 1 - (1 - b) * (1 - s)), (.add, 1.0), (.difference, 0.2), (.darken, 0.4), (.lighten, 0.6), (.normal, 0.4)] {
            p.tracks[0].clips = [solid(RGBA(b, b, b), 0, 1)]
            var top = solid(RGBA(s, s, s), 0, 1); top.blend = mode
            p.tracks[1].clips = [top]
            let got = Pixels(try await FrameGrabber.frame(p, at: 0.5, maxDimension: 320)).at(0.5, 0.5).x
            #expect(abs(got - want) < 0.02, "\(mode): got \(got), want \(want)")
        }
    }

    @Test func keyframesFadesCropAndPlacement() async throws {
        var p = Project()
        var c = solid(.white, 0, 2)
        c.keyframes["opacity"] = [Keyframe(0, 0, .linear), Keyframe(2, 1, .linear)]
        p.tracks[0].clips = [c]
        #expect(abs(Pixels(try await FrameGrabber.frame(p, at: 1, maxDimension: 320)).at(0.5, 0.5).x - 0.5) < 0.03)
        c.keyframes = [:]; c.transform.scale = 0.5; c.transform.x = 0.25; c.transform.y = -0.25
        p.tracks[0].clips = [c]
        let px = Pixels(try await FrameGrabber.frame(p, at: 1, maxDimension: 640))
        #expect(px.at(0.75, 0.25).x > 0.95 && px.at(0.25, 0.75).x < 0.05 && px.at(0.45, 0.25).x < 0.05 && px.at(0.98, 0.02).x > 0.95)
        c.transform = Transform(); c.crop.left = 0.5
        p.tracks[0].clips = [c]
        let crop = Pixels(try await FrameGrabber.frame(p, at: 1, maxDimension: 640))
        #expect(crop.at(0.25, 0.5).x < 0.05 && crop.at(0.75, 0.5).x > 0.95)
    }

    @Test func textAndGradesAndLUTs() async throws {
        var p = Project()
        var t = TextContent(); t.text = "HELLO"; t.style.size = 300; t.style.shadow = 0
        p.tracks[0].clips = [Clip(.text(t), start: 0, duration: 2)]
        let px = Pixels(try await FrameGrabber.frame(p, at: 1, maxDimension: 960))
        let lit = stride(from: 0, to: px.data.count, by: 4).filter { px.data[$0] > 200 }.count
        #expect(Double(lit) / Double(px.w * px.h) > 0.02, "text is visible without any footage")

        var c = solid(RGBA(0.5, 0.4, 0.3), 0, 1)
        c.grade.saturation = -1
        p.tracks[0].clips = [c]
        let grey = Pixels(try await FrameGrabber.frame(p, at: 0.5, maxDimension: 320)).at(0.5, 0.5)
        #expect(abs(grey.x - grey.y) < 0.02 && abs(grey.y - grey.z) < 0.02)

        // A LUT that swaps red and blue.
        var cube = "LUT_3D_SIZE 2\n"
        for b in 0...1 { for g in 0...1 { for r in 0...1 { cube += "\(b) \(g) \(r)\n" } } }
        let file = Fixtures.out("cube"); try cube.write(to: file, atomically: true, encoding: .utf8)
        c.grade = ColorGrade(); c.grade.lutPath = file.path
        p.tracks[0].clips = [c]
        let sw = Pixels(try await FrameGrabber.frame(p, at: 0.5, maxDimension: 320)).at(0.5, 0.5)
        #expect(abs(sw.x - 0.3) < 0.02 && abs(sw.z - 0.5) < 0.02, "\(sw)")
    }

    @Test func stencilLettersAndPaperStrips() async throws {
        func shot(_ edit: (inout TextContent) -> Void) async throws -> Pixels {
            var p = Project(), t = TextContent(); t.text = "OIO"; t.style.size = 500; t.style.weight = 900; t.style.shadow = 0; edit(&t)
            p.tracks[0].clips = [Clip(.text(t), start: 0, duration: 2)]
            return Pixels(try await FrameGrabber.frame(p, at: 1, maxDimension: 960))
        }
        func lit(_ x: Pixels) -> Int { stride(from: 0, to: x.data.count, by: 4).filter { x.data[$0] > 128 }.count }
        let plain = try await shot { _ in }, cut = try await shot { $0.style.stencil = true }
        #expect(lit(cut) < lit(plain) && Double(lit(cut)) > 0.85 * Double(lit(plain)), "round letters lose a narrow bridge, no more")
        #expect(plain.at(0.5, 0.5).x > 0.9 && cut.at(0.5, 0.5).x > 0.9, "a straight letter stays whole")

        // Paper covers the same box as a plain background, looks like paper, and doesn't change from frame to frame or word to word.
        let box = RGBA(0.93, 0.87, 0.72)
        func strip(_ paper: Bool, _ active: Int = 0) async throws -> Pixels {
            var p = Project(), t = TextContent(); t.text = "a b"; t.isCaption = true; t.words = [WordTiming("a", 0, 1), WordTiming("b", 1, 2)]
            t.style.size = 200; t.style.shadow = 0; t.style.color = .black; t.style.background = box; t.style.backgroundRadius = 0; t.style.backgroundPadding = 60; t.style.paper = paper; t.style.highlight = .color; t.style.highlightColor = .black
            p.tracks[0].clips = [Clip(.text(t), start: 0, duration: 2)]
            return Pixels(try await FrameGrabber.frame(p, at: active == 0 ? 0.5 : 1.5, maxDimension: 960))
        }
        let flat = try await strip(false), old = try await strip(true), later = try await strip(true, 1)
        #expect(abs(Double(lit(old)) / Double(lit(flat)) - 1) < 0.06, "\(lit(old)) \(lit(flat))")
        #expect(old.data != flat.data && old.data == later.data)
    }

    /// Transitions that don't last a whole number of frames still fade steadily, and keep the picture in step with the sound.
    @Test func oddLengthTransitionsHaveNoStrayFrames() async throws {
        let a = try await Fixtures.asset("a30.mp4")
        var p = Project(); p.assets = [a]
        var clips: [Clip] = [], cuts: [Double] = []
        for (i, d) in [0.1, 0.13, 0.17, 0.25, 0.37, 0.5].enumerated() {
            var c = solid(i % 2 == 0 ? .black : .white, Double(i + 1), 1); c.transitionIn = Transition(.crossfade, d)
            clips.append(c); cuts.append(c.start)
        }
        p.tracks[0].clips = [solid(.white, 0, 1)] + clips
        try p.place(asset: a, at: 7, track: p.tracks[0].id, sourceIn: 2, duration: 2)
        let last = p.tracks[0].clips.count - 1; p.tracks[0].clips[last].transitionIn = Transition(.crossfade, 0.17)
        let url = Fixtures.out("mp4"); _ = try await Exporter.export(p, to: url, settings: ExportSettings(format: .hevc))
        var level: [Double] = [], codes: [Int: Int] = [:]
        _ = try await decode(url) { i, x in level.append(x.luma(0.5, 0.5)); if i >= 213 { codes[i] = x.barcode() } }
        for (i, cut) in cuts.enumerated() {
            let f = Int((cut * 30).rounded()), part = Array(level[(f - 12)..<(f + 12)]), steps = zip(part, part.dropFirst()).map { i % 2 == 0 ? $0 - $1 : $1 - $0 }
            #expect(steps.allSatisfy { $0 > -0.02 }, "fade \(i) goes back on itself: \(part.map { ($0 * 100).rounded() / 100 })")
        }
        let wrong = codes.filter { $0.value != 60 + $0.key - 210 }
        #expect(wrong.isEmpty, "\(wrong.sorted { $0.key < $1.key }.prefix(4))")
    }

    /// Two clips that slide past each other stay edge to edge, so the track below never shows in between.
    @Test(arguments: [0.5, 0.3, 0.7]) func slidingTransitionsLeaveNoGap(_ length: Double) async throws {
        var p = Project(); p.settings.width = 640; p.settings.height = 360
        // Half of 15, 9 or 21 frames falls between two frames, at cuts whose times carry ordinary rounding noise.
        let clips = (0..<24).map { i in
            var c = solid(RGBA(0, 1, 0), Double(i) * 1.2, 1.2)
            if i > 0 { c.transitionIn = Transition(i % 2 == 0 ? .slideLeft : .whipPan, length) }
            return c
        }
        p.tracks[0].clips = [solid(RGBA(1, 0, 0), 0, clips.last!.end)]
        p.addTrack(.video); p.tracks[1].clips = clips
        let url = Fixtures.out("mp4"); _ = try await Exporter.export(p, to: url, settings: ExportSettings(format: .hevc))
        var gaps: [Int] = []
        let n = try await decode(url) { i, x in if (0..<64).contains(where: { x.at((Double($0) + 0.5) / 64, 0.5).x > 0.5 }) { gaps.append(i) } }
        #expect(n == 864 && gaps.isEmpty, "the track below shows in frames \(gaps)")
    }

    /// One caption follows another without the strip blinking off in between.
    @Test func captionsDontBlinkWhenTheyChange() async throws {
        var p = Project()
        p.tracks[0].clips = (0..<3).map { i in
            var t = TextContent(); t.text = "word"; t.isCaption = true; t.animateIn = .pop; t.animationDuration = 0.12; t.style.size = 200; t.style.shadow = 0; t.style.color = .white; t.style.background = .white
            return Clip(.text(t), start: Double(i) * 0.5, duration: 0.5)
        }
        let url = Fixtures.out("mp4"); _ = try await Exporter.export(p, to: url, settings: ExportSettings(format: .hevc))
        var dark: [Int] = []
        let n = try await decode(url) { i, x in if x.luma(0.5, 0.5) < 0.9 { dark.append(i) } }
        #expect(n == 45 && dark.isEmpty, "blank frames \(dark)")
    }

    /// The highlight sits behind the first word of a second line, not at the end of the line above it.
    @Test func highlightFollowsAWordOntoTheNextLine() async throws {
        var p = Project(), t = TextContent(); t.text = "aaa\nbbb"; t.isCaption = true; t.words = [WordTiming("aaa", 0, 1), WordTiming("\nbbb", 1, 2)]
        t.style.size = 200; t.style.shadow = 0; t.style.strokeWidth = 0; t.style.color = .black; t.style.highlight = .box; t.style.highlightColor = RGBA(1, 0, 0)
        p.tracks[0].clips = [Clip(.text(t), start: 0, duration: 2)]
        for (time, lower) in [(0.5, false), (1.5, true)] {
            let x = Pixels(try await FrameGrabber.frame(p, at: time, maxDimension: 960))
            let rows = (0..<x.h).filter { y in (0..<x.w).contains { x.data[(y * x.w + $0) * 4] > 200 } }
            #expect(!rows.isEmpty && rows.allSatisfy { ($0 > x.h / 2) == lower }, "\(time): rows \(rows.first ?? -1)-\(rows.last ?? -1) of \(x.h)")
        }
    }

    @Test(arguments: [ExportSettings.Format.h264, .hevc10, .proRes422, .gif, .audioM4A, .audioWAV]) func everyFormatExports(_ f: ExportSettings.Format) async throws {
        var p = Project(); p.settings.width = 1080; p.settings.height = 1920
        let a = try await Fixtures.asset("a30.mp4"); p.assets = [a]
        try p.place(asset: a, at: 0, duration: 1)
        p.tracks[0].clips[0].transform.blurFill = true
        let folder = Fixtures.out("folder"), url = folder.appendingPathComponent("video.\(f.fileExtension)")
        let r = try await Exporter.export(p, to: url, settings: ExportSettings(format: f, resolution: 720))
        #expect(r.bytes > 1000)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == [url.lastPathComponent], "nothing else is left beside the video")
        guard f != .gif else { return }
        let asset = AVURLAsset(url: url), d = try await asset.load(.duration).seconds
        #expect(abs(d - 1) < 0.03, "\(f) lasts \(d)")
        #expect(try await asset.loadTracks(withMediaType: .audio).count == 1)
        if !f.isAudio {
            let s = try await asset.loadTracks(withMediaType: .video)[0].load(.naturalSize)
            #expect(s == CGSize(width: 720, height: 1280))
        }
    }

    @Test func audioLevelsFadesAndSync() async throws {
        var p = Project(); let a = try await Fixtures.asset("a30.mp4"); p.assets = [a]
        try p.place(asset: a, at: 1, duration: 4)
        let i = p.trackIndex(p.audioTracks[0].id)!
        p.tracks[i].clips[0].volume = 2; p.tracks[i].clips[0].fadeOut = 1
        let url = Fixtures.out("wav")
        _ = try await Exporter.export(p, to: url, settings: ExportSettings(format: .audioWAV))
        let f = try AVAudioFile(forReading: url), b = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length))!
        try f.read(into: b)
        func rms(_ t: Double) -> Double { let s = Int(t * 48000); return (s..<(s + 4800)).reduce(0.0) { $0 + pow(Double(b.floatChannelData![0][$1]), 2) }.squareRoot() / 4800.0.squareRoot() }
        let src = 0.125 / 2.0.squareRoot()   // ffmpeg's sine source peaks at 1/8
        #expect(rms(0.5) < 1e-4, "silence before the clip")
        #expect(abs(rms(2) / src - 2) < 0.1, "gain above 1 is honoured: \(rms(2) / src)")
        #expect(rms(4.9) < rms(4.2) * 0.35, "fade-out")
    }
}
