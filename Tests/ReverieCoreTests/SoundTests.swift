import Testing
import Foundation
import AVFoundation
@testable import ReverieCore

/// The built-in sounds, voice levelling and the transcript tools that finished videos depend on.
@MainActor @Suite struct SoundTests {
    /// Fundamental frequency from the strongest autocorrelation near the expected pitch.
    func pitch(_ x: [Float], near f: Double) -> Double {
        let y = Array(x[4800..<min(x.count, 24_000)]), lo = Int(48_000 / f * 0.94), hi = Int(48_000 / f * 1.06) + 1
        func r(_ lag: Int) -> Double { var s = 0.0; for i in 0..<(y.count - lag) { s += Double(y[i] * y[i + lag]) }; return s / Double(y.count - lag) }
        let v = (lo...hi).map(r), k = v.indices.max { v[$0] < v[$1] }!
        guard k > 0, k < v.count - 1 else { return 48_000 / Double(lo + k) }
        return 48_000 / (Double(lo + k) + 0.5 * (v[k - 1] - v[k + 1]) / (v[k - 1] - 2 * v[k] + v[k + 1]))
    }

    @Test func instrumentsAreInTune() {
        for m in [43, 52, 60, 64, 67, 72, 76] {
            var g = SeededRandom(UInt64(m)); let f = Instrument.hz(m)
            for (name, x) in [("pluck", Instrument.pluck(m, 0.75, bright: 0.45, sustain: 1.1, &g)), ("mallet", Instrument.mallet(m)), ("keys", Instrument.keys(m, 0.5)), ("piano", Instrument.piano(m, 0.5)), ("bass", Instrument.bass(m, 0.5))] {
                let cents = 1200 * log2(pitch(x, near: f) / f)
                #expect(abs(cents) < 8, "\(name) \(m) is \(cents) cents off")
            }
        }
    }

    @Test func everySoundIsCleanAndTheRightLength() async throws {
        try await withThrowingTaskGroup(of: Void.self) { g in for s in SoundLibrary.all { g.addTask { _ = try await SoundLibrary.file(s, duration: 14) } }; try await g.waitForAll() }
        for s in SoundLibrary.all {
            let u = try await SoundLibrary.file(s, duration: 14), f = try AVAudioFile(forReading: u), b = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length))!
            try f.read(into: b)
            let n = Int(b.frameLength), l = Array(UnsafeBufferPointer(start: b.floatChannelData![0], count: n)), r = Array(UnsafeBufferPointer(start: b.floatChannelData![1], count: n))
            let peak = max(l.map(abs).max()!, r.map(abs).max()!), tail = l.suffix(480).map(abs).max()!
            #expect(peak > 0.1 && peak < 0.9 && l.allSatisfy(\.isFinite), "\(s.id) peak \(peak)")
            #expect(tail < 0.03, "\(s.id) ends without a click")
            if s.isMusic {
                #expect(abs(Double(n) / 48_000 - 14) < 0.05, "\(s.id) is \(Double(n) / 48_000) s")
                #expect(abs(AudioAnalysis.loudness(samples: l, r) + 20) < 1.5, "\(s.id) \(AudioAnalysis.loudness(samples: l, r)) LUFS")
            } else { #expect(n < 48_000 * 3) }
        }
    }

    @Test func quietVoiceIsRaisedWithoutClipping() async throws {
        let s = EditorSession(); s.autosave = false
        // The voice recording at -26 dB, with one loud clap that would otherwise hold everything down.
        let f = try AVAudioFile(forReading: Fixtures.url("voice.wav")), b = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length))!
        try f.read(into: b)
        for i in 0..<Int(b.frameLength) { b.floatChannelData![0][i] *= 0.05 }
        for i in 0..<300 { b.floatChannelData![0][60_000 + i] = 0.5 * sin(Float(i) * 0.4) }
        let quiet = Fixtures.out("wav")
        do { let o = try AVAudioFile(forWriting: quiet, settings: DerivedMedia.pcmSettings(f.processingFormat), commonFormat: .pcmFormatFloat32, interleaved: false); try o.write(from: b) }
        let a = try await s.importMedia([quiet]), id = try s.edit("add") { try $0.place(asset: a[0], at: 0)[0] }
        let before = try await AudioAnalysis.measureMix(s.project)
        let r = await EditorTools.run("set_audio", ["clip_ids": [.string(id)], "loudness": -16], in: s)
        let after = try await AudioAnalysis.measureMix(s.project)
        print("voice \(before.lufs) → \(after.lufs) LUFS, peak \(after.peakDB) dB")
        #expect(!r.isError && before.lufs < -30 && abs(after.lufs + 16) < 1 && after.peakDB < -1.3, "\(before) \(after)")
    }

    @Test func limiterHoldsTheCeilingAndTiming() {
        var x = [Float](repeating: 0, count: 48_000)
        for i in x.indices { x[i] = 0.2 * sin(Float(i) * 0.05) }
        for i in 20_000..<20_050 { x[i] = 0.9 }
        var lim = Limiter(channels: 1, gain: 2, ceiling: 0.84, rate: 48_000), y = x
        y.withUnsafeMutableBufferPointer { p in var q = [p.baseAddress!]; lim.process(&q, x.count) }
        #expect(y.map(abs).max()! <= 0.8401)
        #expect((1000..<19_000).allSatisfy { abs(y[$0 + lim.delay] - x[$0] * 2) < 1e-3 }, "quiet parts are only made louder")
        #expect(y[20_020 + lim.delay] > 0.8, "the peak arrives on time")
    }

    @Test func wordsShrinkToWhereThereIsSound() {
        // Sound from 1.0 to 1.4 s and 3.0 to 3.3 s; the recogniser stretched the first word over the pause.
        var w = Waveform(peaks: [], rms: [Float](repeating: 0.0005, count: 400))
        for i in 100..<140 { w.rms[i] = 0.1 }; for i in 300..<330 { w.rms[i] = 0.1 }
        let t = Transcriber.tighten([WordTiming("and", 0.95, 3.0), WordTiming("cheese", 3.0, 3.35)], w)
        #expect(abs(t[0].start - 0.95) < 0.05 && abs(t[0].end - 1.48) < 0.03, "\(t[0])")
        #expect(t[1].start == 3.0 && t[1].end > 3.3)
    }

    @Test func captionLinesAreBalanced() {
        func lines(_ t: String, words: Int = 6, chars: Int = 38) -> [String] {
            CaptionBuilder.lines(t.split(separator: " ").enumerated().map { WordTiming(String($0.element), Double($0.offset) * 0.3, Double($0.offset) * 0.3 + 0.28) }, maxWords: words, maxCharacters: chars).map { $0.map(\.text).joined(separator: " ") }
        }
        #expect(lines("So, for one week, they give you meat.") == ["So, for one week,", "they give you meat."])
        #expect(lines("but if you are vegetarian, they give you double cheese.") == ["but if you are vegetarian,", "they give you double cheese."])
        #expect(lines("Hello, everybody. It's me.") == ["Hello, everybody.", "It's me."], "sentences never share a caption")
        let long = "you go to the shop every week or the market or anything else you can name and they give you some of everything you need"
        let r = lines(long)
        #expect(r.joined(separator: " ") == long && r.allSatisfy { $0.count <= 38 && (3...6).contains($0.split(separator: " ").count) }, "\(r)")
        #expect(lines("Supercalifragilisticexpialidociousandmore yes", chars: 20).count == 2, "a word longer than a line still shows")
    }

    @Test func correctionsReachTheCaptions() async throws {
        let s = EditorSession(); s.autosave = false
        // A copy, because corrections are remembered for the file.
        let copy = Fixtures.out("wav"); try FileManager.default.copyItem(at: Fixtures.url("voice.wav"), to: copy)
        let a = try await s.importMedia([copy]); try s.edit("add") { try $0.place(asset: a[0], at: 0) }
        try await s.transcribeTimeline()
        var r = await EditorTools.run("add_captions", ["preset": "clean", "key_words": [["words": ["video editor", "submarine"], "color": "#FF8800"]]], in: s)
        #expect(!r.isError && r.text.contains("submarine"), "it says which key words are never spoken: \(r.text)")
        let colored = s.project.allClips.compactMap(\.text).flatMap(\.words).filter { $0.color != nil }.map { Transcript.normal($0.text) }
        #expect(colored == ["video", "editor"], "\(colored)")
        r = await EditorTools.run("correct_transcript", ["asset_id": .string(a[0].id), "corrections": [["find": "apple SILICON", "text": "an M4 Pro chip"], ["find": "zebra", "text": "x"]]], in: s)
        #expect(!r.isError && r.text.contains("Made 1 correction") && r.text.contains("zebra"), "\(r.text)")
        let shown = s.project.allClips.filter(\.isCaption).compactMap(\.text?.text).joined(separator: " ")
        #expect(shown.contains("an M4 Pro chip") && !shown.contains("Silicon"), "\(shown)")
        #expect(s.project.allClips.compactMap(\.text).flatMap(\.words).filter { $0.color != nil }.count == 2, "key words keep their colour")
        let again = EditorSession(); _ = try await again.importMedia([copy])
        #expect(again.transcripts.values.first?.text.contains("M4 Pro") == true, "corrections are remembered")
        let w = s.transcripts[a[0].id]!.words; #expect(zip(w, w.dropFirst()).allSatisfy { $0.start <= $1.start && $0.end <= $1.end + 0.2 })
        #expect(try await Transcriber.secondOpinion(copy).lowercased().contains("welcome to the show"))
    }

    @Test func librarySoundsStayOutOfSpeechEdits() async throws {
        let s = EditorSession(); s.autosave = false
        let a = try await s.importMedia([Fixtures.url("voice.wav")]); try s.edit("add") { try $0.place(asset: a[0], at: 1) }
        let r = await EditorTools.run("add_sounds", ["sounds": [["sound": "playful", "start": 0], ["sound": "pop", "start": 0.2], ["sound": "whoosh", "start": 0.3], ["sound": "ding", "start": 3.4]]], in: s)
        #expect(!r.isError, "\(r.text)")
        let music = s.project.audioTracks.first { $0.name == "Music" }!, fx = s.project.audioTracks.filter { $0.name.hasPrefix("Sound effects") }
        #expect(abs(music.end - s.project.duration) < 0.2 && !music.syncLock && fx.count == 2 && fx[0].syncLock, "overlapping effects get their own track")
        try await s.transcribeTimeline()
        #expect(s.transcripts.count == 1, "only the voice is transcribed")
        _ = try await SmartEdits.duck(s, music: [music.clips[0].id])
        let c = s.project.clip(music.clips[0].id)!
        #expect(TimelineBuilder.level(c, at: 0.3) > 0.45, "an effect before the speech doesn't lower the music")
        #expect(TimelineBuilder.level(c, at: 1.8) < 0.15, "speech does")
        #expect(!(try await SmartEdits.silences(s.project, minimum: 0.6)).isEmpty, "pauses are still found under effects")
        #expect(s.project.problems().isEmpty)
        let reopened = try Project.load(s.project.serialized()); #expect(reopened == s.project)
    }
}
