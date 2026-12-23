import Testing
import Foundation
import AVFoundation
@testable import ReverieCore

@MainActor @Suite(.serialized) struct PlayerTests {
    func pixels(_ pb: CVPixelBuffer) -> Pixels {
        CVPixelBufferLockBaseAddress(pb, .readOnly); defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let ctx = CGContext(data: CVPixelBufferGetBaseAddress(pb), width: CVPixelBufferGetWidth(pb), height: CVPixelBufferGetHeight(pb), bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pb), space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
        return Pixels(ctx.makeImage()!)
    }
    func next(_ e: PlayerEngine, within s: Double = 2) async -> Pixels? {
        let end = Date().addingTimeInterval(s)
        while Date() < end { if let f = e.newFrame() { return pixels(f) }; try? await Task.sleep(for: .milliseconds(4)) }
        return nil
    }
    func setup() async throws -> (EditorSession, PlayerEngine, String) {
        let s = EditorSession(); s.autosave = false
        let a = try await s.importMedia([Fixtures.url("a30.mp4")])[0]
        let ids = try s.edit("Add") { try $0.place(asset: a, at: 0) }
        let e = PlayerEngine(session: s); e.captureFrames(); await e.settle()
        return (s, e, ids[0])
    }

    @Test func seeksToTheExactFrame() async throws {
        let (_, e, _) = try await setup()
        _ = await next(e)
        for f in [1, 45, 200, 199, 359, 0] {
            e.seek(to: Double(f) / 30); await e.settle()
            #expect(await next(e)?.barcode() == f, "frame \(f)")
        }
        let t0 = Date(); for i in 0..<120 { e.seek(to: Double(i) * 0.05); try await Task.sleep(for: .milliseconds(4)) }
        await e.settle()
        #expect(await next(e)?.barcode() == 179, "a scrub ends on the last position")
        print("scrub of 120 positions settled in \(String(format: "%.2f", Date().timeIntervalSince(t0)))s")
    }

    @Test func pausedPictureFollowsEdits() async throws {
        let (s, e, id) = try await setup()
        e.seek(to: 2); await e.settle()
        let before = try #require(await next(e))
        s.edit("Darker") { $0.update([id]) { $0.grade.exposure = -3 } }; await e.settle()
        let dark = try #require(await next(e), "a slider change redraws without a rebuild")
        #expect(dark.luma(0.5, 0.6) < before.luma(0.5, 0.6) * 0.6 + 0.01)
        try s.edit("Cut") { p in p.cutRanges([TimeSpan(1, 2)]) }; await e.settle()
        #expect(await next(e)?.barcode() != nil)
        e.seek(to: 1); await e.settle()
        #expect(s.playhead == 1 && s.project.duration == 11)
        // Dragging a slider keeps producing pictures instead of cancelling each one.
        var shown = 0
        let end = Date().addingTimeInterval(1); var i = 0.0
        while Date() < end { i += 0.01; s.edit("Drag", coalesce: "x") { $0.update([id]) { $0.grade.exposure = -i.truncatingRemainder(dividingBy: 2) } }; if e.newFrame() != nil { shown += 1 }; try await Task.sleep(for: .milliseconds(8)) }
        print("live slider: \(shown) pictures per second")
        #expect(shown > 15)
    }

    @Test func playsAndSurvivesEditsWhilePlaying() async throws {
        let (s, e, id) = try await setup()
        e.volume = 0
        e.play(); try await Task.sleep(for: .milliseconds(700))
        #expect(e.isPlaying && s.playhead > 0.3)
        try s.edit("Split") { _ = try $0.split(id, at: 5) }
        let t = s.playhead; await e.settle(); try await Task.sleep(for: .milliseconds(500))
        #expect(e.isPlaying && s.playhead > t + 0.2 && s.playhead < t + 2, "\(t) → \(s.playhead)")
        e.shuttle(1); #expect(e.rate == 2); e.shuttle(-1); #expect(e.rate == -1)
        let p = s.playhead; try await Task.sleep(for: .milliseconds(500)); #expect(s.playhead < p, "J plays backwards")
        e.pause(); #expect(!e.isPlaying && s.playhead == s.project.snap(s.playhead))
        e.seek(to: 11.6); e.play(); try await Task.sleep(for: .milliseconds(1000))
        #expect(!e.isPlaying && abs(s.playhead - 12) < 0.05, "stops at the end")
    }

    @Test func dragToReorder() async throws {
        let a = try await Fixtures.asset("a30.mp4"), b = try await Fixtures.asset("b30.mp4")
        var p = Project(); p.assets = [a, b]
        let x = try p.place(asset: a, at: 0, duration: 2), y = try p.place(asset: b, at: 2, duration: 3), z = try p.place(asset: a, at: 5, sourceIn: 4, duration: 1)
        try p.rearrange([z[0]], to: 0.4)
        #expect(p.videoTracks[0].clips.map(\.id) == [z[0], x[0], y[0]] && p.duration == 6 && p.problems().isEmpty)
        #expect(p.clip(z[1])!.start == 0 && p.clip(x[1])!.start == 1, "linked sound travels too")
        try p.rearrange([z[0]], to: 5.9)
        #expect(p.videoTracks[0].clips.map(\.id) == [x[0], y[0], z[0]] && p.duration == 6 && p.clip(z[0])!.start == 5 && p.problems().isEmpty)
        try p.rearrange([y[0]], to: 2.5); #expect(p.clip(y[0])!.start == 2, "dropping on itself changes nothing")
        var c = p.clip(x[0])!; c.transform.scale = 0.5; c.transform.x = 0.25
        let box = p.box(of: c, at: 0)!
        #expect(box.size == CGSize(width: 960, height: 540) && box.center == CGPoint(x: 1440, y: 540) && box.contains(CGPoint(x: 1000, y: 300)) && !box.contains(CGPoint(x: 900, y: 300)))
    }
}

@MainActor @Suite(.serialized) struct PlayStartTests {
    /// Pressing play straight after an edit must start promptly.
    @Test func playRightAfterAnEdit() async throws {
        let (s, e, id) = try await PlayerTests().setup()
        e.volume = 0
        for (name, edit) in [("nothing", { }), ("slider", { s.edit("x") { $0.update([id]) { $0.transform.scale *= 0.9 } } }), ("structure", { s.edit("x") { p in _ = try? p.split(id, at: 9) } })] as [(String, () -> Void)] {
            e.seek(to: 2); await e.settle()
            edit()
            let t0 = Date(); e.play()
            while s.playhead < 2.05, Date().timeIntervalSince(t0) < 3 { try await Task.sleep(for: .milliseconds(5)) }
            let d = Date().timeIntervalSince(t0)
            print("play after \(name): moving after \(Int(d * 1000)) ms")
            #expect(d < 0.6, "\(name)")
            e.pause(); await e.settle()
        }
    }

    /// Two rebuilds in quick succession once left the preview without a picture.
    @Test func burstsOfEditsKeepThePicture() async throws {
        let (s, e, id) = try await PlayerTests().setup()
        for gap in [0, 15, 40, 70] {
            for i in 1...6 { s.edit("cut") { p in _ = try? p.splitAll(at: Double(i) + Double(gap) / 100 + 0.3) }; try await Task.sleep(for: .milliseconds(gap)) }
            await e.settle(); try await Task.sleep(for: .milliseconds(120))
            e.seek(to: 3); await e.settle(); e.seek(to: 4); await e.settle()
            #expect(await PlayerTests().next(e)?.barcode() == 120, "after edits \(gap) ms apart")
        }
        _ = id
    }
}
