import Testing
import Foundation
import AVFoundation
@testable import ReverieCore

@Suite struct EngineTests {
    /// Source clip straight through: right frames, right colours, right count.
    @Test func exportIsFrameAccurate() async throws {
        var p = Project(name: "t")
        let a = try await Fixtures.asset("a30.mp4"), b = try await Fixtures.asset("b30.mp4")
        #expect(a.width == 1920 && a.height == 1080 && a.hasAudio && abs(a.fps - 30) < 0.01 && a.codec == "HEVC")
        p.assets = [a, b]
        try p.place(asset: a, at: 0, sourceIn: 1, duration: 2)
        try p.place(asset: b, at: 2, track: p.tracks[0].id, sourceIn: 3, duration: 1)
        try p.place(asset: a, at: 3, track: p.tracks[0].id, sourceIn: 7, duration: 1.5)
        #expect(p.problems().isEmpty, "\(p.problems())")
        let url = Fixtures.out("mp4")
        let r = try await Exporter.export(p, to: url, settings: ExportSettings(format: .hevc))
        var wrong: [String] = []
        let n = try await decode(url) { i, px in
            let want = i < 60 ? 30 + i : i < 90 ? 90 + i - 60 : 210 + i - 90
            if px.barcode() != want { wrong.append("\(i): got \(px.barcode()) want \(want)") }
        }
        #expect(n == 135 && r.frames == 135)
        #expect(wrong.isEmpty, "\(wrong.prefix(5)) of \(wrong.count)")
    }

    @Test func untouchedClipKeepsItsColours() async throws {
        var p = Project()
        let a = try await Fixtures.asset("a30.mp4")
        p.assets = [a]
        try p.place(asset: a, at: 0)
        let ours = Pixels(try await FrameGrabber.frame(p, at: 2, maxDimension: 1920))
        let g = AVAssetImageGenerator(asset: AVURLAsset(url: a.url))
        g.requestedTimeToleranceBefore = .zero; g.requestedTimeToleranceAfter = .zero
        let ref = Pixels(try await g.image(at: CMTime(value: 2, timescale: 1)).image)
        #expect(ours.barcode() == 60)
        #expect(ours.meanAbsDiff(ref) < 0.012, "difference \(ours.meanAbsDiff(ref))")
    }

    /// HDR footage is converted from its very first frame, on every track it is on, next to ordinary footage.
    @Test func hdrFootageHasNoPaleFrames() async throws {
        var p = Project()
        let h = try await Fixtures.asset("hlg.mp4"), a = try await Fixtures.asset("a30.mp4")
        p.assets = [h, a]
        try p.place(asset: h, at: 0, sourceIn: 0.5, duration: 1)
        try p.place(asset: a, at: 1, track: p.tracks[0].id, sourceIn: 1, duration: 1)
        p.tracks.insert(Track(.video, "Top"), at: 1)
        try p.place(asset: h, at: 1.5, track: p.tracks[1].id, sourceIn: 1.2, duration: 1.5)
        #expect(p.problems().isEmpty, "\(p.problems())")
        let g = AVAssetImageGenerator(asset: AVURLAsset(url: h.url))
        g.requestedTimeToleranceBefore = .zero; g.requestedTimeToleranceAfter = .zero; g.dynamicRangePolicy = .forceSDR
        let want = Pixels(try await g.image(at: CMTime(value: 2, timescale: 1)).image).at(0.5, 0.5)
        let url = Fixtures.out("mp4")
        _ = try await Exporter.export(p, to: url, settings: ExportSettings(format: .hevc))
        var hdr: [Int: SIMD3<Double>] = [:], codes: [Int] = []
        let n = try await decode(url) { i, px in if (30..<45).contains(i) { codes.append(px.barcode()) } else { hdr[i] = px.at(0.5, 0.5) } }
        #expect(n == 90 && codes == Array(30..<45))
        let usual = hdr[20]!
        let odd = hdr.filter { abs($0.value - usual).max() > 0.012 }.keys.sorted()
        #expect(odd.isEmpty, "frames \(odd) \(odd.first.map { "\(hdr[$0]!)" } ?? "") usual \(usual)")
        #expect(abs(usual - want).max() < 0.06, "\(usual) want \(want)")
        // The preview and still frames show the same colour as the export.
        for (t, s) in zip([0.0, 1.5], try await FrameGrabber.frames(p, at: [0, 1.5])) { #expect(abs(Pixels(s).at(0.5, 0.5) - usual).max() < 0.02, "still at \(t): \(Pixels(s).at(0.5, 0.5))") }
    }
}

private func abs(_ v: SIMD3<Double>) -> SIMD3<Double> { v.replacing(with: -v, where: v .< 0) }
