import Testing
import Foundation
import AVFoundation
@testable import ReverieCore

@Suite struct AnalysisTests {
    @Test func findsTempoOfA120BPMTrack() async throws {
        let b = try await AudioAnalysis.beats(Fixtures.url("beat.m4a"))
        #expect(abs(b.bpm - 120) < 2, "\(b.bpm)")
        let off = b.times.map { t in let m = t.truncatingRemainder(dividingBy: 0.5); return min(m, 0.5 - m) }.sorted()
        #expect(off[off.count / 2] < 0.05, "beats land on the kicks: \(off[off.count / 2])")
    }

    @Test func findsPausesInSpeech() async throws {
        let s = try await AudioAnalysis.silences(Fixtures.url("voice.wav"))
        let long = s.filter { $0.length > 0.9 }
        #expect(long.count == 2, "\(s)")
    }

    @Test func loudnessMatchesTheStandard() {
        // EBU Tech 3341 case 1: a stereo 1 kHz sine at -23 dBFS reads -23 LUFS.
        let a = Float(pow(10, -23.0 / 20)), x = (0..<480_000).map { a * sinf(2 * .pi * 1000 * Float($0) / 48_000) }
        #expect(abs(AudioAnalysis.loudness(samples: x, x) + 23) < 0.1)
    }

    @Test func transcribesOnDeviceWithWordTimes() async throws {
        let t = try await Transcriber.transcribe(Fixtures.url("voice.wav"))
        let text = t.text.lowercased()
        #expect(text.contains("welcome to the show") && text.contains("video editor"), "\(t.text)")
        #expect(zip(t.words, t.words.dropFirst()).allSatisfy { $0.start <= $1.start + 0.001 })
        let show = t.words.first { Transcript.normal($0.text) == "show" }!, today = t.words.first { Transcript.normal($0.text) == "today" }!
        #expect(today.start - show.end > 1, "the 1.5 s pause shows up in the timings")
    }

    @Test func voiceProcessingStaysInSync() async throws {
        var fx = AudioFX(); fx.voiceIsolation = 1; fx.eq = .voice; fx.compressor = true
        let src = try await DerivedMedia.shared.pcm(Fixtures.url("voice.wav")), out = try await DerivedMedia.shared.processed(Fixtures.url("voice.wav"), fx)
        func load(_ u: URL) throws -> [Float] { let f = try AVAudioFile(forReading: u), b = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: 192_000)!; try f.read(into: b); return Array(UnsafeBufferPointer(start: b.floatChannelData![0], count: Int(b.frameLength))) }
        let a = try load(src), b = try load(out)
        #expect(try AVAudioFile(forReading: src).length == AVAudioFile(forReading: out).length)
        func env(_ x: [Float]) -> [Float] { stride(from: 0, to: x.count - 48, by: 48).map { i in x[i..<(i + 48)].reduce(0) { $0 + abs($1) } } }
        let ea = env(a), eb = env(b)
        var best = (0, -Float.infinity)
        for lag in -120...120 { var s: Float = 0; for i in max(0, -lag)..<min(ea.count, eb.count - max(0, lag)) { s += ea[i] * eb[i + lag] }; if s > best.1 { best = (lag, s) } }
        #expect(abs(best.0) <= 15, "offset \(best.0) ms")
    }

    @Test func findsTheCutBetweenShots() async throws {
        var p = Project(); let g = try await Fixtures.asset("green.mp4"), a = try await Fixtures.asset("b30.mp4"); p.assets = [g, a]
        try p.place(asset: g, at: 0, duration: 2, withAudio: false); try p.place(asset: a, at: 2, track: p.tracks[0].id, duration: 2, withAudio: false)
        let url = Fixtures.out("mp4"); _ = try await Exporter.export(p, to: url, settings: ExportSettings(resolution: 360))
        let s = try await VideoAnalysis.scenes(url)
        #expect(s.count == 1 && abs((s.first ?? 0) - 2) < 0.05, "\(s)")
    }

    @Test func parsesSubtitles() {
        let c = Subtitles.parse("1\r\n00:00:01,500 --> 00:00:03,000\r\nHello <i>there</i>\r\n\r\n2\r\n00:01:00,000 --> 00:01:02,250\r\nTwo\r\nlines\r\n")
        #expect(c.count == 2 && c[0].0 == TimeSpan(1.5, 3) && c[0].1 == "Hello there" && c[1].1 == "Two\nlines" && c[1].0.end == 62.25)
    }
}
