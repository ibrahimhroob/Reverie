import Foundation
import AVFoundation
import Accelerate

/// Peak and RMS envelope at a fixed rate, cached on disk.
public struct Waveform: Codable, Sendable {
    public static let rate = 100.0
    public var peaks: [Float]
    public var rms: [Float]
}

public enum AudioAnalysis {
    /// Streams a file's audio as mono float samples.
    static func stream(_ url: URL, rate: Double, _ body: (UnsafeBufferPointer<Float>) throws -> Void) async throws {
        let src = try await MediaStore.shared.source(url)
        guard let track = src.audio else { throw ReverieError("'\(url.lastPathComponent)' has no audio") }
        let reader = try AVAssetReader(asset: src.asset)
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false])
        out.alwaysCopiesSampleData = false
        reader.add(out)
        guard reader.startReading() else { throw reader.error ?? ReverieError("Couldn't read audio") }
        var scratch: [Float] = []
        while let sb = out.copyNextSampleBuffer() {
            guard let bb = CMSampleBufferGetDataBuffer(sb) else { continue }
            let n = CMBlockBufferGetDataLength(bb) / 4
            if scratch.count < n { scratch = [Float](repeating: 0, count: n) }
            CMBlockBufferCopyDataBytes(bb, atOffset: 0, dataLength: n * 4, destination: &scratch)
            try scratch.withUnsafeBufferPointer { try body(UnsafeBufferPointer(rebasing: $0[0..<n])) }
        }
        if reader.status == .failed { throw reader.error ?? ReverieError("Couldn't read audio") }
    }

    public static func waveform(_ url: URL) async throws -> Waveform {
        let file = Paths.cacheFile("waveforms", Paths.fingerprint(url, extra: "v1") + ".plist")
        if let d = try? Data(contentsOf: file), let w = try? PropertyListDecoder().decode(Waveform.self, from: d) { return w }
        var w = Waveform(peaks: [], rms: []), carry: [Float] = []
        let hop = Int(16_000 / Waveform.rate)
        try await stream(url, rate: 16_000) { buf in
            carry.append(contentsOf: buf)
            let blocks = carry.count / hop
            carry.withUnsafeBufferPointer { p in
                for i in 0..<blocks {
                    var peak: Float = 0, rms: Float = 0
                    vDSP_maxmgv(p.baseAddress! + i * hop, 1, &peak, vDSP_Length(hop))
                    vDSP_rmsqv(p.baseAddress! + i * hop, 1, &rms, vDSP_Length(hop))
                    w.peaks.append(peak); w.rms.append(rms)
                }
            }
            carry.removeFirst(blocks * hop)
        }
        let e = PropertyListEncoder(); e.outputFormat = .binary
        try? e.encode(w).write(to: file, options: .atomic)
        return w
    }

    static func db(_ v: Float) -> Double { 20 * log10(max(Double(v), 1e-7)) }

    /// The level that separates speech from background, from the recording's own noise floor and speech level.
    static func speechThreshold(_ w: Waveform) -> Double {
        let levels = w.rms.map(db).sorted()
        let floor = max(-80, levels[levels.count / 20]), speech = levels[levels.count * 19 / 20]
        return min(max(floor + (speech - floor) * 0.35, -55), speech - 12)
    }

    /// Quiet stretches of a file. With no threshold, one is derived from the recording's own noise floor and speech level.
    public static func silences(_ url: URL, thresholdDB: Double? = nil, minimum: Double = 0.5, padding: Double = 0.12) async throws -> [TimeSpan] {
        let w = try await waveform(url)
        guard !w.rms.isEmpty else { return [] }
        let threshold = thresholdDB ?? speechThreshold(w)
        var out: [TimeSpan] = [], began: Int?
        func close(_ i: Int) {
            guard let b = began else { return }
            began = nil
            let s = TimeSpan(Double(b) / Waveform.rate + (b == 0 ? 0 : padding), Double(i) / Waveform.rate - (i >= w.rms.count ? 0 : padding))
            if Double(i - b) / Waveform.rate >= minimum, s.length > 0.05 { out.append(s) }
        }
        var loud = 0
        for (i, r) in w.rms.enumerated() {
            if db(r) < threshold { if began == nil { began = i }; loud = 0 }
            else if began != nil { loud += 1; if loud > 3 { close(i - 3) } }   // ignore clicks shorter than 40 ms
        }
        close(w.rms.count)
        return out
    }

    // MARK: Beats

    public struct Beats: Sendable { public var bpm: Double; public var times: [Double] }

    /// Spectral-flux onsets, autocorrelation for tempo, then dynamic programming to place each beat on an onset.
    public static func beats(_ url: URL) async throws -> Beats {
        let rate = 22_050.0, n = 1024, hop = 256
        var x: [Float] = []
        try await stream(url, rate: rate) { x.append(contentsOf: $0) }
        guard x.count > n * 8 else { throw ReverieError("The audio is too short to find a beat") }
        let frames = (x.count - n) / hop, log2n = vDSP_Length(10)
        guard let fft = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { throw ReverieError("FFT unavailable") }
        defer { vDSP_destroy_fftsetup(fft) }
        var window = [Float](repeating: 0, count: n); vDSP_hann_window(&window, vDSP_Length(n), Int32(vDSP_HANN_NORM))
        var prev = [Float](repeating: 0, count: n / 2), flux = [Float](repeating: 0, count: frames)
        var re = [Float](repeating: 0, count: n / 2), im = re, mag = re, buf = [Float](repeating: 0, count: n), diff = re
        for f in 0..<frames {
            x.withUnsafeBufferPointer { vDSP_vmul($0.baseAddress! + f * hop, 1, window, 1, &buf, 1, vDSP_Length(n)) }
            re.withUnsafeMutableBufferPointer { r in im.withUnsafeMutableBufferPointer { i in
                var split = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
                buf.withUnsafeBytes { vDSP_ctoz($0.bindMemory(to: DSPComplex.self).baseAddress!, 2, &split, 1, vDSP_Length(n / 2)) }
                vDSP_fft_zrip(fft, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                vDSP_zvabs(&split, 1, &mag, 1, vDSP_Length(n / 2))
            } }
            for k in 0..<(n / 2) { mag[k] = log1p(mag[k] * 10) }
            vDSP_vsub(prev, 1, mag, 1, &diff, 1, vDSP_Length(n / 2))
            var zero: Float = 0; vDSP_vthres(diff, 1, &zero, &diff, 1, vDSP_Length(n / 2))
            vDSP_sve(diff, 1, &flux[f], vDSP_Length(n / 2))
            swap(&prev, &mag)
        }
        var mean: Float = 0, sd: Float = 0
        vDSP_normalize(flux, 1, &flux, 1, &mean, &sd, vDSP_Length(frames))
        let fps = rate / Double(hop)
        var best = (score: -Double.infinity, lag: 0)
        for lag in Int(fps * 60 / 200)...Int(fps * 60 / 55) where lag < frames / 2 {
            var s: Float = 0
            flux.withUnsafeBufferPointer { vDSP_dotpr($0.baseAddress!, 1, $0.baseAddress! + lag, 1, &s, vDSP_Length(frames - lag)) }
            let bpm = 60 * fps / Double(lag), prior = exp(-0.5 * pow(log2(bpm / 120) / 0.9, 2))
            let v = Double(s) / Double(frames - lag) * prior
            if v > best.score { best = (v, lag) }
        }
        guard best.lag > 0 else { throw ReverieError("No steady beat found") }
        let period = Double(best.lag)
        var score = flux, from = [Int](repeating: -1, count: frames)
        for i in 0..<frames {
            var top: Float = 0, arg = -1
            for j in max(0, i - best.lag * 2)..<max(0, i - best.lag / 2) {
                let v = score[j] - Float(100 * pow(log(Double(i - j) / period), 2))
                if v > top { top = v; arg = j }
            }
            score[i] += top; from[i] = arg
        }
        var i = (max(0, frames - best.lag)..<frames).max { score[$0] < score[$1] } ?? frames - 1
        var times: [Double] = []
        while i >= 0 { times.append((Double(i * hop) + Double(n) / 2) / rate); i = from[i] }
        times.reverse()
        guard times.count > 2 else { throw ReverieError("No steady beat found") }
        let gaps = zip(times.dropFirst(), times).map { $0 - $1 }
        return Beats(bpm: 60 / (gaps.reduce(0, +) / Double(gaps.count)), times: times)
    }

    // MARK: Loudness

    /// Integrated loudness per ITU-R BS.1770-4, in LUFS.
    public static func loudness(samples l: [Float], _ r: [Float]) -> Double {
        // K-weighting at 48 kHz: high shelf, then high pass.
        let coeffs = [1.53512485958697, -2.69169618940638, 1.19839281085285, -1.69065929318241, 0.73248077421585,
                      1.0, -2.0, 1.0, -1.99004745483398, 0.99007225036621]
        guard l.count > 19_200, let setup = vDSP_biquad_CreateSetup(coeffs, 2) else { return -.infinity }
        defer { vDSP_biquad_DestroySetup(setup) }
        func weigh(_ x: [Float]) -> [Float] {
            var delay = [Float](repeating: 0, count: 6), y = [Float](repeating: 0, count: x.count)
            vDSP_biquad(setup, &delay, x, 1, &y, 1, vDSP_Length(x.count))
            return y
        }
        let a = weigh(l), b = weigh(r), block = 19_200, step = 4_800
        var power: [Double] = []
        for s in stride(from: 0, through: a.count - block, by: step) {
            var p: Float = 0, q: Float = 0
            a.withUnsafeBufferPointer { vDSP_measqv($0.baseAddress! + s, 1, &p, vDSP_Length(block)) }
            b.withUnsafeBufferPointer { vDSP_measqv($0.baseAddress! + s, 1, &q, vDSP_Length(block)) }
            power.append(Double(p) + Double(q))
        }
        func lufs(_ p: Double) -> Double { -0.691 + 10 * log10(max(p, 1e-12)) }
        let gated = power.filter { lufs($0) > -70 }
        guard !gated.isEmpty else { return -.infinity }
        let gate = lufs(gated.reduce(0, +) / Double(gated.count)) - 10
        let kept = gated.filter { lufs($0) > gate }
        return lufs(kept.reduce(0, +) / Double(max(1, kept.count)))
    }

    /// Integrated loudness of a file of any length, read a minute at a time.
    static func loudness(of url: URL) throws -> Double {
        let f = try AVAudioFile(forReading: url), minute = AVAudioFrameCount(60 * f.processingFormat.sampleRate)
        var parts: [(power: Double, weight: Double)] = []
        while f.framePosition < f.length {
            guard let b = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: minute) else { break }
            try f.read(into: b, frameCount: minute)
            guard b.frameLength > 0, let c = b.floatChannelData else { break }
            let n = Int(b.frameLength), l = Array(UnsafeBufferPointer(start: c[0], count: n)), r = b.format.channelCount > 1 ? Array(UnsafeBufferPointer(start: c[1], count: n)) : l
            let v = loudness(samples: l, r)
            if v.isFinite { parts.append((pow(10, v / 10), Double(n))) }
        }
        // Minutes far below the loudest are pauses, not programme.
        guard let top = parts.map(\.power).max() else { return -.infinity }
        let kept = parts.filter { $0.power > top * 0.1 }
        return 10 * log10(kept.reduce(0) { $0 + $1.power * $1.weight } / kept.reduce(0) { $0 + $1.weight })
    }

    public struct MixStats: Sendable { public var lufs: Double; public var peakDB: Double }

    /// Renders the timeline's audio mix and measures it.
    public static func measureMix(_ project: Project) async throws -> MixStats {
        var q = project
        for i in q.tracks.indices where q.tracks[i].kind == .video { q.tracks[i].clips = [] }
        let built = try await TimelineBuilder.build(q, purpose: .export(width: 64, height: 64, tenBit: false))
        let tracks = built.composition.tracks(withMediaType: .audio)
        guard !tracks.isEmpty else { throw ReverieError("The timeline has no audio") }
        let reader = try AVAssetReader(asset: built.composition)
        let out = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false])
        out.audioMix = built.audioMix
        reader.add(out); reader.startReading()
        var l: [Float] = [], r: [Float] = []
        while let sb = out.copyNextSampleBuffer() {
            guard let bb = CMSampleBufferGetDataBuffer(sb) else { continue }
            let n = CMBlockBufferGetDataLength(bb) / 4
            var d = [Float](repeating: 0, count: n)
            CMBlockBufferCopyDataBytes(bb, atOffset: 0, dataLength: n * 4, destination: &d)
            for i in stride(from: 0, to: n - 1, by: 2) { l.append(d[i]); r.append(d[i + 1]) }
        }
        let peak = max(vDSP.maximumMagnitude(l), vDSP.maximumMagnitude(r))
        return MixStats(lufs: loudness(samples: l, r), peakDB: db(peak))
    }
}
