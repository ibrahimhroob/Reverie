import Foundation
import AVFoundation
import Speech

public struct Transcript: Codable, Sendable, Hashable {
    /// Word times are in seconds of the media file.
    public var words: [WordTiming]
    public var locale: String
    public var text: String { words.map(\.text).joined(separator: " ") }

    public static let fillers: Set<String> = ["um", "umm", "uh", "uhh", "uhm", "er", "erm", "ah", "hmm", "mm", "mmm"]
    public static func normal(_ w: String) -> String { w.lowercased().trimmingCharacters(in: .punctuationCharacters.union(.whitespaces)) }

    /// Sentences, broken at punctuation, long pauses or length.
    public func sentences() -> [(range: Range<Int>, text: String, start: Double, end: Double)] {
        var out: [(Range<Int>, String, Double, Double)] = [], s = 0
        for i in words.indices {
            let last = i == words.count - 1
            let ends = ".!?".contains(words[i].text.last ?? " ") || last || words[i + 1].start - words[i].end > 0.9 || i - s >= 30
            if ends { out.append((s..<(i + 1), words[s...i].map(\.text).joined(separator: " "), words[s].start, words[i].end)); s = i + 1 }
        }
        return out
    }
}

/// On-device transcription with word timings. Audio never leaves the Mac.
public enum Transcriber {
    static func file(_ url: URL, _ locale: String) -> URL { Paths.cacheFile("transcripts", Paths.fingerprint(url, extra: "v3" + locale) + ".json") }

    /// Corrections are the user's work, so they are kept with the app's data rather than in the cache.
    static func correctedFile(_ url: URL) -> URL { Paths.ensure(Paths.support.appendingPathComponent("Transcripts")).appendingPathComponent(Paths.fingerprint(url) + ".json") }

    public static func cached(_ url: URL, locale: String = "en-US") -> Transcript? {
        for f in [correctedFile(url), file(url, locale)] { if let d = try? Data(contentsOf: f), let t = try? JSONDecoder().decode(Transcript.self, from: d) { return t } }
        return nil
    }
    public static func saveCorrected(_ t: Transcript, for url: URL) { try? JSONEncoder().encode(t).write(to: correctedFile(url), options: .atomic) }

    public static func locales() async -> [String] { await SpeechTranscriber.supportedLocales.map { $0.identifier(.bcp47) }.sorted() }

    public static func transcribe(_ url: URL, locale: String = "en-US", progress: (@Sendable (String) -> Void)? = nil) async throws -> Transcript {
        if let c = cached(url, locale: locale) { return c }
        guard let chosen = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: locale)) else { throw ReverieError("On-device transcription doesn't support '\(locale)'") }
        let transcriber = SpeechTranscriber(locale: chosen, transcriptionOptions: [], reportingOptions: [], attributeOptions: [.audioTimeRange])
        if let install = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            progress?("Downloading the \(chosen.identifier) speech model…")
            try await install.downloadAndInstall()
        }
        progress?("Transcribing…")
        let pcm = try await listenable(url)
        let audio = try AVAudioFile(forReading: pcm)
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let collect = Task {
            var words: [WordTiming] = []
            for try await result in transcriber.results {
                for run in result.text.runs {
                    guard let r = run.audioTimeRange else { continue }
                    let piece = String(result.text[run.range].characters)
                    let parts = piece.split(whereSeparator: \.isWhitespace).map(String.init)
                    guard !parts.isEmpty else { continue }
                    let step = r.duration.seconds / Double(parts.count)
                    for (i, w) in parts.enumerated() {
                        // Punctuation can arrive as its own run; attach it to the word before.
                        if w.allSatisfy(\.isPunctuation), !words.isEmpty { words[words.count - 1].text += w; continue }
                        words.append(WordTiming(w, r.start.seconds + step * Double(i), r.start.seconds + step * Double(i + 1)))
                    }
                }
            }
            return words
        }
        if let last = try await analyzer.analyzeSequence(from: audio) { try await analyzer.finalizeAndFinish(through: last) } else { await analyzer.cancelAndFinishNow() }
        let words = tighten(try await collect.value, try await AudioAnalysis.waveform(url))
        let t = Transcript(words: words, locale: chosen.identifier(.bcp47))
        try? JSONEncoder().encode(t).write(to: file(url, locale), options: .atomic)
        return t
    }
}

extension Transcriber {
    /// Quiet recordings are turned up before recognition, which catches words that are otherwise missed.
    private static func listenable(_ url: URL) async throws -> URL {
        let pcm = try await DerivedMedia.shared.pcm(url), level = try AudioAnalysis.loudness(of: pcm)
        guard level.isFinite, level < -26 else { return pcm }
        var fx = AudioFX(); fx.loudness = -18
        return try await DerivedMedia.shared.processed(url, fx)
    }

    /// The recogniser lets words stretch across pauses. Trims each one to where there is sound, so captions
    /// appear on time and a word next to a pause isn't lost when the pause is cut.
    static func tighten(_ words: [WordTiming], _ w: Waveform) -> [WordTiming] {
        guard !w.rms.isEmpty else { return words }
        let threshold = AudioAnalysis.speechThreshold(w), rate = Waveform.rate
        return words.map { word in
            let a = Int(word.start * rate).clamped(0, w.rms.count), b = Int((word.end * rate).rounded(.up)).clamped(a, w.rms.count)
            guard b - a > 25 else { return word }
            var islands: [(from: Int, to: Int)] = []
            for i in a..<b where AudioAnalysis.db(w.rms[i]) >= threshold {
                if let last = islands.last, i - last.to <= 16 { islands[islands.count - 1].to = i } else { islands.append((i, i)) }
            }
            guard let best = islands.max(by: { $0.to - $0.from < $1.to - $1.from }), best.to - best.from >= 4 else { return word }
            // Soft consonants at either end sit below the threshold, so leave a little room for them.
            return WordTiming(word.text, max(word.start, Double(best.from) / rate - 0.06), min(word.end, Double(best.to + 1) / rate + 0.08), color: word.color)
        }
    }

    /// The same speech heard by a different recogniser. Where the two disagree, one of them misheard.
    public static func secondOpinion(_ url: URL, locale: String = "en-US") async throws -> String {
        let store = Paths.cacheFile("transcripts", Paths.fingerprint(url, extra: "second" + locale) + ".txt")
        if let t = try? String(contentsOf: store, encoding: .utf8) { return t }
        guard let chosen = await DictationTranscriber.supportedLocale(equivalentTo: Locale(identifier: locale)) else { throw ReverieError("A second reading isn't available for '\(locale)'") }
        let d = DictationTranscriber(locale: chosen, contentHints: [], transcriptionOptions: [.punctuation], reportingOptions: [], attributeOptions: [])
        if let install = try await AssetInventory.assetInstallationRequest(supporting: [d]) { try await install.downloadAndInstall() }
        let audio = try AVAudioFile(forReading: try await listenable(url)), analyzer = SpeechAnalyzer(modules: [d])
        let collect = Task { var o = ""; for try await r in d.results { o += String(r.text.characters) }; return o }
        if let last = try await analyzer.analyzeSequence(from: audio) { try await analyzer.finalizeAndFinish(through: last) } else { await analyzer.cancelAndFinishNow() }
        let text = try await collect.value.trimmingCharacters(in: .whitespacesAndNewlines)
        try? text.write(to: store, atomically: true, encoding: .utf8)
        return text
    }
}

extension Transcript {
    /// Puts new words in place of a run of old ones, sharing out the time they took. An empty text removes them.
    public mutating func replace(_ r: Range<Int>, with text: String) {
        guard !r.isEmpty else { return }
        let parts = text.split(whereSeparator: \.isWhitespace).map(String.init), a = words[r.lowerBound].start, b = words[r.upperBound - 1].end
        if parts.count == r.count { for (i, p) in zip(r, parts) { words[i].text = p }; return }
        let total = Double(max(1, parts.reduce(0) { $0 + $1.count + 1 }))
        var t = a, new: [WordTiming] = []
        for p in parts { let e = t + (b - a) * Double(p.count + 1) / total; new.append(WordTiming(p, t, e)); t = e }
        words.replaceSubrange(r, with: new)
    }
    /// Every run of words that reads as `phrase`, ignoring case and punctuation. With `near`, only the closest one.
    public func matches(_ phrase: String, near: Double? = nil) -> [Range<Int>] {
        let want = phrase.split(whereSeparator: \.isWhitespace).map { Self.normal(String($0)) }.filter { !$0.isEmpty }
        guard !want.isEmpty, words.count >= want.count else { return [] }
        let said = words.map { Self.normal($0.text) }
        var out: [Range<Int>] = [], i = 0
        while i + want.count <= said.count { if Array(said[i..<(i + want.count)]) == want { out.append(i..<(i + want.count)); i += want.count } else { i += 1 } }
        guard let near else { return out }
        return out.min { abs(words[$0.lowerBound].start - near) < abs(words[$1.lowerBound].start - near) }.map { [$0] } ?? []
    }
}

public enum CaptionBuilder {
    /// Groups words into caption-sized lines. Sentences and pauses always break; inside them, lines come out evenly
    /// filled and prefer to end at a comma, so no word is left on its own.
    public static func lines(_ words: [WordTiming], maxWords: Int = 6, maxCharacters: Int = 34, maxDuration: Double = 3.5) -> [[WordTiming]] {
        var out: [[WordTiming]] = [], run: [WordTiming] = []
        func flush() { if !run.isEmpty { out += split(run, maxWords, maxCharacters, maxDuration) }; run = [] }
        for w in words {
            if let last = run.last, w.start - last.end > 0.6 || ".!?".contains(last.text.last ?? " ") { flush() }
            run.append(w)
        }
        flush()
        return out
    }
    /// The cheapest way to divide one run of words, found by dynamic programming.
    private static func split(_ w: [WordTiming], _ maxWords: Int, _ maxCharacters: Int, _ maxDuration: Double) -> [[WordTiming]] {
        let total = w.reduce(-1) { $0 + $1.text.count + 1 }
        // The fewest lines that could hold this run sets how full each one should be.
        let need = max(1, (Double(total) / Double(maxCharacters)).rounded(.up), (Double(w.count) / Double(maxWords)).rounded(.up), ((w.last!.end - w[0].start) / maxDuration).rounded(.up)), ideal = Double(total) / need
        var best = [Double](repeating: .infinity, count: w.count + 1), from = [Int](repeating: 0, count: w.count + 1)
        best[0] = 0
        for end in 1...w.count {
            var chars = -1
            for start in stride(from: end - 1, through: max(0, end - maxWords), by: -1) {
                chars += w[start].text.count + 1
                let single = start == end - 1
                if !single, chars > maxCharacters || w[end - 1].end - w[start].start > maxDuration { break }
                let off = (Double(chars) - ideal) / ideal, comma = ",;:".contains(w[end - 1].text.last ?? " ")
                let cost = best[start] + off * off + 0.12 + (single && w.count > 1 ? 0.5 : 0) + (end == w.count || comma ? 0 : 0.18)
                if cost < best[end] { best[end] = cost; from[end] = start }
            }
        }
        var out: [[WordTiming]] = [], end = w.count
        while end > 0 { out.append(Array(w[from[end]..<end])); end = from[end] }
        return out.reversed()
    }

    /// Words heard on the timeline, in timeline time, from every audible clip that has a transcript.
    public static func timelineWords(_ p: Project, _ transcript: (MediaAsset) -> Transcript?) -> [(word: WordTiming, clipID: String, index: Int)] {
        var out: [(WordTiming, String, Int)] = []
        for t in p.audioTracks where !t.muted {
            for c in t.clips where c.enabled && !c.muted && !c.reversed && !c.freeze {
                guard let a = p.asset(c.assetID), let tr = transcript(a) else { continue }
                guard a.library == nil else { continue }
                for (i, w) in tr.words.enumerated() {
                    let mid = (w.start + w.end) / 2
                    guard mid >= c.sourceIn, mid < c.sourceIn + c.sourceDuration else { continue }
                    let s = c.start + (w.start - c.sourceIn) / c.speed, e = c.start + (w.end - c.sourceIn) / c.speed
                    out.append((WordTiming(w.text, max(c.start, s), min(c.end, e)), c.id, i))
                }
            }
        }
        return out.sorted { $0.0.start < $1.0.start }
    }
}

public enum Subtitles {
    static func stamp(_ t: Double, _ sep: String) -> String { let ms = Int((max(0, t) * 1000).rounded()); return String(format: "%02d:%02d:%02d%@%03d", ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, sep, ms % 1000) }
    public static func srt(_ p: Project) -> String {
        p.allClips.filter(\.isCaption).sorted { $0.start < $1.start }.enumerated().map { "\($0.offset + 1)\n\(stamp($0.element.start, ",")) --> \(stamp($0.element.end, ","))\n\($0.element.text!.text)\n" }.joined(separator: "\n")
    }
    /// Reads SubRip or WebVTT cues.
    public static func parse(_ text: String) -> [(TimeSpan, String)] {
        func time(_ s: Substring) -> Double? {
            let p = s.trimmingCharacters(in: .whitespaces).split(separator: " ")[0].replacingOccurrences(of: ",", with: ".").split(separator: ":").compactMap { Double($0) }
            return p.isEmpty ? nil : p.reduce(0) { $0 * 60 + $1 }
        }
        return text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n\n").compactMap { block in
            let lines = block.split(separator: "\n", omittingEmptySubsequences: true)
            guard let i = lines.firstIndex(where: { $0.contains("-->") }) else { return nil }
            let ends = lines[i].components(separatedBy: "-->")
            guard ends.count == 2, let a = time(Substring(ends[0])), let b = time(Substring(ends[1])), b > a, i + 1 < lines.count else { return nil }
            return (TimeSpan(a, b), lines[(i + 1)...].joined(separator: "\n").replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression))
        }
    }
}
