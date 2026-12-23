import Foundation
import AVFoundation
import Accelerate

/// Music and sound effects made on this Mac from scratch, so they are free to use anywhere, YouTube included.
/// Music is composed to the length asked for, with a real ending.
public enum SoundLibrary {
    public struct Sound: Identifiable, Sendable, Hashable {
        public let id: String, title: String, detail: String, isMusic: Bool, symbol: String
    }
    public static let music: [Sound] = [
        Sound(id: "playful", title: "Playful", detail: "Bouncy plucked strings and mallets; fun, family videos", isMusic: true, symbol: "face.smiling"),
        Sound(id: "curious", title: "Curious", detail: "Light pizzicato; explaining, facts and how-to", isMusic: true, symbol: "lightbulb"),
        Sound(id: "vintage", title: "Vintage Swing", detail: "Walking bass and brushes; history and nostalgia", isMusic: true, symbol: "radio"),
        Sound(id: "uplifting", title: "Uplifting", detail: "Warm chords that build; achievements and travel", isMusic: true, symbol: "sun.max"),
        Sound(id: "lofi", title: "Lo-fi", detail: "Mellow electric piano and slow drums; vlogs and study", isMusic: true, symbol: "headphones"),
        Sound(id: "calm", title: "Calm", detail: "Soft pads and slow piano; reflective moments", isMusic: true, symbol: "leaf"),
    ]
    public static let effects: [Sound] = [
        Sound(id: "whoosh", title: "Whoosh", detail: "Air rushing past; transitions and moving titles", isMusic: false, symbol: "wind"),
        Sound(id: "swish", title: "Swish", detail: "Short and light; small text sliding in", isMusic: false, symbol: "hand.draw"),
        Sound(id: "pop", title: "Pop", detail: "Bubble pop; callouts and list items appearing", isMusic: false, symbol: "bubble.left"),
        Sound(id: "ding", title: "Ding", detail: "Clear bell; a correct or important point", isMusic: false, symbol: "bell"),
        Sound(id: "sparkle", title: "Sparkle", detail: "Rising chimes; something special", isMusic: false, symbol: "sparkles"),
        Sound(id: "success", title: "Success", detail: "Three happy notes; a win or a finished step", isMusic: false, symbol: "checkmark.seal"),
        Sound(id: "boing", title: "Boing", detail: "Springy; a funny moment", isMusic: false, symbol: "arrow.up.and.down.circle"),
        Sound(id: "click", title: "Click", detail: "Button press; subscribe buttons and menus", isMusic: false, symbol: "cursorarrow.click"),
        Sound(id: "stamp", title: "Stamp", detail: "Rubber stamp on paper", isMusic: false, symbol: "seal"),
        Sound(id: "typewriter", title: "Typewriter", detail: "Two seconds of typing; telegrams, letters and history", isMusic: false, symbol: "keyboard"),
        Sound(id: "page", title: "Page Turn", detail: "Paper moving; books and new sections", isMusic: false, symbol: "book"),
        Sound(id: "boom", title: "Boom", detail: "Soft deep hit; a dramatic word or title", isMusic: false, symbol: "burst"),
        Sound(id: "riser", title: "Riser", detail: "Two seconds of build-up before a reveal", isMusic: false, symbol: "chart.line.uptrend.xyaxis"),
    ]
    public static let all = music + effects
    public static func find(_ id: String) -> Sound? { all.first { $0.id == id } }

    /// Level each kind sits at under a voice before any ducking.
    public static func defaultVolume(_ s: Sound) -> Double { s.isMusic ? 0.5 : 0.45 }

    static let version = 1
    static let rate = 48_000.0

    /// The sound as a file, made the first time it's needed. These live with the app's own data, because projects keep using them.
    public static func file(_ s: Sound, duration: Double = 60) async throws -> URL {
        let folder = Paths.ensure(Paths.support.appendingPathComponent("Sounds")), length = duration.clamped(6, 3600)
        let name = s.isMusic ? "\(s.title) \(String(format: "%.1f", length))s v\(version).m4a" : "\(s.title) v\(version).wav"
        let out = folder.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: out.path) { return out }
        return try await Task.detached(priority: .userInitiated) {
            let mix = s.isMusic ? Composer.compose(s.id, length) : Foley.make(s.id)
            let tmp = folder.appendingPathComponent(".tmp-\(UUID().uuidString).\(out.pathExtension)")
            defer { try? FileManager.default.removeItem(at: tmp) }
            try write(mix, to: tmp, compressed: s.isMusic)
            // Another request may have finished the same sound first; either copy is identical.
            if !FileManager.default.fileExists(atPath: out.path) { try FileManager.default.moveItem(at: tmp, to: out) }
            return out
        }.value
    }

    private static func write(_ s: Stereo, to url: URL, compressed: Bool) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
        let settings: [String: Any] = compressed ? [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 256_000] : DerivedMedia.pcmSettings(format)
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let block = 65_536, buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(block))!
        for a in stride(from: 0, to: s.l.count, by: block) {
            let n = min(block, s.l.count - a)
            buf.frameLength = AVAudioFrameCount(n)
            s.l.withUnsafeBufferPointer { buf.floatChannelData![0].update(from: $0.baseAddress! + a, count: n) }
            s.r.withUnsafeBufferPointer { buf.floatChannelData![1].update(from: $0.baseAddress! + a, count: n) }
            try file.write(from: buf)
        }
    }
}

// MARK: Synthesis

/// Same seed, same sound: a project sounds identical if a file has to be made again.
struct SeededRandom: RandomNumberGenerator {
    var state: UInt64
    init(_ seed: UInt64) { state = seed &+ 0x9E37_79B9_7F4A_7C15 }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9; z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func noise() -> Float { Float(Int32(truncatingIfNeeded: next())) / Float(Int32.max) }
    mutating func unit() -> Double { Double(next() >> 11) / Double(1 << 53) }
}

struct Stereo: Sendable {
    var l: [Float], r: [Float]
    init(seconds: Double) { let n = max(1, Int(seconds * SoundLibrary.rate)); l = [Float](repeating: 0, count: n); r = l }

    /// Adds a mono sound at a time, placed left (-1) to right (1).
    mutating func add(_ x: [Float], at t: Double, gain: Double = 1, pan: Double = 0) {
        let s = Int(t * SoundLibrary.rate), from = max(0, -s), n = min(x.count, l.count - s)
        guard n > from else { return }
        let a = (pan + 1) * .pi / 4
        var gl = Float(gain * cos(a) * 1.4142), gr = Float(gain * sin(a) * 1.4142)
        x.withUnsafeBufferPointer { p in
            l.withUnsafeMutableBufferPointer { vDSP_vsma(p.baseAddress! + from, 1, &gl, $0.baseAddress! + s + from, 1, $0.baseAddress! + s + from, 1, vDSP_Length(n - from)) }
            r.withUnsafeMutableBufferPointer { vDSP_vsma(p.baseAddress! + from, 1, &gr, $0.baseAddress! + s + from, 1, $0.baseAddress! + s + from, 1, vDSP_Length(n - from)) }
        }
    }
    mutating func mix(_ o: Stereo, _ gain: Float) {
        let n = min(l.count, o.l.count); var g = gain
        l.withUnsafeMutableBufferPointer { p in vDSP_vsma(o.l, 1, &g, p.baseAddress!, 1, p.baseAddress!, 1, vDSP_Length(n)) }
        r.withUnsafeMutableBufferPointer { p in vDSP_vsma(o.r, 1, &g, p.baseAddress!, 1, p.baseAddress!, 1, vDSP_Length(n)) }
    }
    mutating func scale(_ g: Float) { vDSP.multiply(g, l, result: &l); vDSP.multiply(g, r, result: &r) }
    var peak: Float { max(vDSP.maximumMagnitude(l), vDSP.maximumMagnitude(r)) }

    /// Small, bright room reverb (Freeverb layout).
    func reverb(size: Float = 0.8, damp: Float = 0.35) -> Stereo {
        var out = self
        func run(_ x: [Float], _ y: inout [Float], _ spread: Int) {
            var sum = [Float](repeating: 0, count: x.count)
            for d in [1214, 1293, 1390, 1476, 1548, 1623, 1695, 1760] {
                let n = d + spread
                var line = [Float](repeating: 0, count: n), i = 0, low: Float = 0
                line.withUnsafeMutableBufferPointer { q in
                    for k in x.indices { let v = q[i]; low = v * (1 - damp) + low * damp; q[i] = x[k] * 0.03 + low * size; sum[k] += v; i += 1; if i == n { i = 0 } }
                }
            }
            for d in [605, 480, 371, 245] {
                let n = d + spread
                var line = [Float](repeating: 0, count: n), i = 0
                line.withUnsafeMutableBufferPointer { q in for k in sum.indices { let v = q[i]; q[i] = sum[k] + v * 0.5; sum[k] = v - sum[k]; i += 1; if i == n { i = 0 } } }
            }
            y = sum
        }
        run(l, &out.l, 0); run(r, &out.r, 25)
        return out
    }
}

@inline(__always) private func tone(_ w: Double, _ t: Double) -> Double { sin(w * t) }
@inline(__always) private func fall(_ t: Double, _ life: Double) -> Double { exp(-t / life) }
@inline(__always) private func rise(_ t: Double, _ speed: Double) -> Double { min(1, t * speed) }
/// 1 until `end`, then dying away over `life`.
@inline(__always) private func hold(_ t: Double, _ end: Double, _ life: Double) -> Double { t < end ? 1 : exp(-(t - end) / life) }

/// One-shot instruments. Each returns a mono buffer.
enum Instrument {
    static let sr = SoundLibrary.rate
    static func hz(_ midi: Int) -> Double { 440 * pow(2, Double(midi - 69) / 12) }
    static func render(_ seconds: Double, _ f: (Double, Int) -> Double) -> [Float] {
        let n = max(1, Int(seconds * sr)), fade = min(n, 240)
        var o = [Float](repeating: 0, count: n)
        for i in 0..<n { o[i] = Float(f(Double(i) / sr, i)) }
        for i in 0..<fade { o[n - 1 - i] *= Float(i) / Float(fade) }   // never end on a click
        return o
    }

    /// Plucked string (Karplus-Strong). `bright` 0 is felt, 1 is steel; `sustain` is roughly seconds of ring.
    static func pluck(_ midi: Int, _ seconds: Double, bright: Double, sustain: Double, _ g: inout SeededRandom) -> [Float] {
        let f = hz(midi), period = sr / f, size = max(2, Int(period - 0.5)), frac = Float(period - 0.5 - Double(size))
        var line = [Float](repeating: 0, count: size + 1), low: Float = 0
        let soft = Float(0.15 + 0.8 * bright)
        for i in line.indices { low += (g.noise() - low) * soft; line[i] = low }
        let mean = vDSP.mean(line); vDSP.add(-mean, line, result: &line)
        let peak = max(0.01, vDSP.maximumMagnitude(line)); vDSP.divide(line, peak, result: &line)
        let loss = Float(pow(0.001, 1 / (f * sustain))), n = size + 1
        var i = 0, last: Float = 0
        return render(seconds) { t, _ in
            let old = line[i], new = line[(i + 1) % n], v = new + (old - new) * frac   // a delay between the two keeps it in tune
            line[i] = (v + last) * 0.5 * loss; last = v
            i = (i + 1) % n
            return Double(v) * min(1, t * 900)
        }
    }
    /// Wooden bar: a strong fundamental with a quick overtone two octaves up.
    static func mallet(_ midi: Int, _ seconds: Double = 0.9, hard: Double = 0.5) -> [Float] {
        let w = 2 * Double.pi * hz(midi), life = 0.42 * pow(2, Double(60 - midi) / 24)
        return render(seconds) { t, _ in
            let body = tone(w, t) * fall(t, life), over = tone(w * 3.98, t) * 0.35 * hard * fall(t, life * 0.22), knock = tone(w * 9.9, t) * 0.12 * hard * fall(t, 0.018)
            return (body + over + knock) * rise(t, 1500)
        }
    }
    /// Electric piano from two-operator FM.
    static func keys(_ midi: Int, _ seconds: Double, velocity: Double = 0.7) -> [Float] {
        let w = 2 * Double.pi * hz(midi), life = 1.5 * pow(2, Double(60 - midi) / 30)
        return render(seconds + 0.25) { t, _ in
            let e = fall(t, life), bend = velocity * 1.5 * e * tone(w, t), ping = 0.4 * velocity * fall(t, 0.12) * tone(14 * w, t)
            let body = sin(w * t + bend), tine = sin(w * t + ping)
            return (body * 0.65 + tine * 0.35) * e * hold(t, seconds, 0.07) * rise(t, 700)
        }
    }
    /// Felt piano: decaying harmonics, higher ones dying sooner.
    static func piano(_ midi: Int, _ seconds: Double, velocity: Double = 0.7) -> [Float] {
        let f = hz(midi), w = 2 * Double.pi * f, life = 2.2 * pow(2, Double(60 - midi) / 24)
        var parts: [(w: Double, level: Double, life: Double)] = []
        for k in 1...7 where f * Double(k) < 9000 {
            let n = Double(k), stretch = sqrt(1 + 0.0003 * n * n)
            parts.append((w * n * stretch, pow(0.36 + 0.25 * velocity, n - 1), life / (1 + 0.55 * (n - 1))))
        }
        return render(seconds + 0.35) { t, _ in
            var v = 0.0
            for q in parts { v += tone(q.w, t) * q.level * fall(t, q.life) }
            return v * 0.6 * hold(t, seconds, 0.11) * rise(t, 500)
        }
    }
    /// Slow warm chord tone from three slightly detuned voices.
    static func pad(_ midi: Int, _ seconds: Double, attack: Double = 0.7) -> [Float] {
        let f = hz(midi), voices = [-0.0032, 0, 0.0029].map { 2 * Double.pi * f * (1 + $0) }
        return render(seconds + 1) { t, _ in
            let release: Double = t < seconds ? 1 : max(0, 1 - (t - seconds)), e = min(1, t / attack) * release, glow = 0.75 + 0.25 * sin(t * 0.9)
            var v = 0.0
            for w in voices { v += tone(w, t); v += 0.42 * glow * tone(2 * w, t); v += 0.18 * glow * tone(3 * w, t); v += 0.07 * tone(4 * w, t) }
            return v * 0.22 * e * e
        }
    }
    static func bass(_ midi: Int, _ seconds: Double, bite: Double = 0.4) -> [Float] {
        let w = 2 * Double.pi * hz(midi)
        return render(seconds + 0.06) { t, _ in
            let gate: Double = t < seconds ? 1 : max(0, 1 - (t - seconds) / 0.06)
            let warm = 0.35 * tone(2 * w, t) * fall(t, 0.35), edge = bite * 0.35 * tone(3 * w, t) * fall(t, 0.08)
            return (tone(w, t) + warm + edge) * fall(t, 0.9) * gate * rise(t, 400)
        }
    }
    static func kick(_ soft: Double = 0.6) -> [Float] {
        var p = 0.0
        return render(0.32) { t, _ in p += 2 * .pi * (46 + 95 * fall(t, 0.028)) / sr; return sin(p) * fall(t, 0.11) + (1 - soft) * 0.3 * fall(t, 0.003) }
    }

    /// Filtered noise; `low` and `high` bound the band in Hz and may move over time.
    static func air(_ seconds: Double, _ g: inout SeededRandom, low: (Double) -> Double, high: (Double) -> Double, level: (Double) -> Double) -> [Float] {
        var a = 0.0, b = 0.0, c = 0.0, d = 0.0
        return render(seconds) { t, _ in
            let x = Double(g.noise()), kh = 1 - exp(-2 * .pi * min(20_000, high(t)) / sr), kl = 1 - exp(-2 * .pi * low(t) / sr)
            a += (x - a) * kh; b += (a - b) * kh; c += (b - c) * kl; d += (c - d) * kl * 0.5
            return (b - c) * level(t)
        }
    }
    static func shaker(_ g: inout SeededRandom, accent: Double = 1) -> [Float] { air(0.09, &g, low: { _ in 5200 }, high: { _ in 13_000 }) { t in accent * min(1, t / 0.012) * exp(-max(0, t - 0.012) / 0.02) } }
    static func brush(_ g: inout SeededRandom, _ length: Double = 0.16) -> [Float] { air(length, &g, low: { _ in 1800 }, high: { _ in 9000 }) { t in min(1, t / 0.006) * exp(-t / (length * 0.33)) } }
    static func snap(_ g: inout SeededRandom) -> [Float] {
        var x = air(0.12, &g, low: { _ in 1500 }, high: { _ in 5200 }) { t in
            var v = 0.0
            for (at, life) in [(0.0, 0.004), (0.009, 0.004), (0.019, 0.024)] where t >= at { v += fall(t - at, life) }
            return v
        }
        let body = render(0.12) { t, _ in 0.18 * tone(2 * .pi * 1900, t) * fall(t, 0.01) }
        vDSP.add(x, body, result: &x); return x
    }
}

// MARK: Sound effects

enum Foley {
    static func make(_ id: String) -> Stereo {
        var g = SeededRandom(UInt64(id.utf8.reduce(7) { $0 &* 31 &+ Int($1) })), wet: Float = 0.6
        var s: Stereo
        func bell(_ midi: Int, _ life: Double, _ len: Double) -> [Float] {
            let w = 2 * Double.pi * Instrument.hz(midi)
            return Instrument.render(len) { t, _ in
                let a = tone(w, t) * fall(t, life), b = 0.5 * tone(w * 2.76, t) * fall(t, life * 0.45), c = 0.22 * tone(w * 5.4, t) * fall(t, life * 0.2)
                return (a + b + c) * rise(t, 2500)
            }
        }
        /// A sound that travels across the stereo picture.
        func sweep(_ x: [Float], from a: Double, to b: Double, _ out: inout Stereo) {
            for i in x.indices where i < out.l.count { let p = (a + (b - a) * Double(i) / Double(x.count) + 1) * .pi / 4; out.l[i] += x[i] * Float(cos(p)); out.r[i] += x[i] * Float(sin(p)) }
        }
        switch id {
        case "whoosh", "swish":
            let d = id == "whoosh" ? 0.75 : 0.32, top = id == "whoosh" ? 4200.0 : 7500.0, mid = d * 0.55
            s = Stereo(seconds: d + 0.4)
            func hump(_ t: Double) -> Double { let width: Double = d * (t < mid ? 0.24 : 0.17), x = (t - mid) / width; return exp(-x * x) }
            sweep(Instrument.air(d, &g, low: { 160 + 900 * hump($0) }, high: { 500 + top * hump($0) }, level: hump), from: -0.7, to: 0.7, &s); wet = 0.35
        case "pop":
            s = Stereo(seconds: 0.35); var p = 0.0
            s.add(Instrument.render(0.11) { t, _ in let f = 380 + 760 * min(1, t / 0.055); p += 2 * .pi * f / Instrument.sr; return sin(p) * fall(t, 0.032) * rise(t, 1500) }, at: 0); wet = 0.3
        case "ding": s = Stereo(seconds: 1.8); s.add(bell(88, 0.5, 1.6), at: 0); wet = 0.9
        case "sparkle":
            s = Stereo(seconds: 2)
            for (i, m) in [84, 88, 91, 96, 98, 100, 103, 108].enumerated() { s.add(bell(m, 0.28, 0.9), at: Double(i) * 0.062 + g.unit() * 0.01, gain: 0.5 + 0.05 * Double(i), pan: g.unit() * 1.4 - 0.7) }
            wet = 1.2
        case "success": s = Stereo(seconds: 1.8); for (i, m) in [72, 76, 79].enumerated() { s.add(Instrument.mallet(m, 1, hard: 0.7), at: Double(i) * 0.11, gain: 0.8); s.add(bell(m + 12, 0.35, 1), at: Double(i) * 0.11, gain: 0.35) }; wet = 0.8
        case "boing":
            s = Stereo(seconds: 1); var p = 0.0
            s.add(Instrument.render(0.7) { t, _ in
                let climb = 190 * (1 - fall(t, 0.2)), wobble = 42 * tone(2 * .pi * (15 - 5 * t), t) * fall(t, 0.4)
                p += 2 * .pi * (150 + climb + wobble) / Instrument.sr
                return (sin(p) + 0.45 * sin(2 * p) + 0.25 * sin(3 * p)) * fall(t, 0.24) * rise(t, 400)
            }, at: 0); wet = 0.25
        case "click":
            s = Stereo(seconds: 0.2)
            for (t, f) in [(0.0, 2400.0), (0.075, 3100.0)] { s.add(Instrument.render(0.03) { u, _ in tone(2 * .pi * f, u) * fall(u, 0.0035) }, at: t); s.add(Instrument.air(0.02, &g, low: { _ in 2000 }, high: { _ in 9000 }) { exp(-$0 / 0.003) }, at: t, gain: 0.7) }
            wet = 0.15
        case "stamp":
            s = Stereo(seconds: 0.6); s.add(Instrument.kick(0.4), at: 0.01, gain: 1); s.add(Instrument.air(0.12, &g, low: { _ in 250 }, high: { _ in 2600 }) { exp(-$0 / 0.022) }, at: 0.008, gain: 2.2); s.add(Instrument.brush(&g, 0.1), at: 0.16, gain: 0.25); wet = 0.5
        case "typewriter":
            s = Stereo(seconds: 2.2); var t = 0.01
            while t < 1.75 {   // each key: the lever, then the letter striking the roller
                let hard = 0.65 + 0.35 * g.unit(), pan = g.unit() * 0.5 - 0.25, f = 1500 + 700 * g.unit()
                s.add(Instrument.air(0.02, &g, low: { _ in 1800 }, high: { _ in 6500 }) { exp(-$0 / 0.003) }, at: t, gain: 0.35 * hard, pan: pan)
                s.add(Instrument.air(0.05, &g, low: { _ in 500 }, high: { _ in 4200 }) { exp(-$0 / 0.007) }, at: t + 0.022, gain: 1.5 * hard, pan: pan)
                s.add(Instrument.render(0.05) { u, _ in (tone(2 * .pi * f, u) * 0.3 + tone(2 * .pi * 210, u)) * fall(u, 0.009) }, at: t + 0.022, gain: 0.5 * hard, pan: pan)
                t += 0.085 + 0.045 * g.unit() + (g.unit() < 0.16 ? 0.09 : 0)
            }
            wet = 0.3
        case "page":
            s = Stereo(seconds: 0.8); var flutter = 0.0
            sweep(Instrument.air(0.55, &g, low: { _ in 1300 }, high: { 4200 + 6000 * $0 }) { t in
                flutter += 0.0081
                let a = (t - 0.24) / 0.15, b = (t - 0.46) / 0.02, rustle = 0.45 + 0.55 * abs(sin(flutter + 7 * sin(t * 19)))
                return rustle * exp(-a * a) + 0.6 * exp(-b * b)
            }, from: 0.6, to: -0.5, &s); wet = 0.3
        case "boom":
            s = Stereo(seconds: 2.2); var p = 0.0
            s.add(Instrument.render(1.6) { t, _ in p += 2 * .pi * (38 + 60 * fall(t, 0.06)) / Instrument.sr; return tanh(1.6 * sin(p)) * fall(t, 0.38) * rise(t, 700) }, at: 0)
            s.add(Instrument.air(0.8, &g, low: { _ in 60 }, high: { 900 * exp(-$0 / 0.15) + 120 }) { exp(-$0 / 0.18) }, at: 0, gain: 0.9); wet = 1.1
        default:   // riser
            s = Stereo(seconds: 2.4); var p = 0.0
            sweep(Instrument.air(2, &g, low: { 200 + 500 * $0 }, high: { 500 * exp($0 * 1.35) + 300 }) { pow($0 / 2, 2.2) }, from: 0, to: 0, &s)
            s.add(Instrument.render(2) { t, _ in let f = 180 * exp(t * 0.7), grow = t * t / 4; p += 2 * .pi * f / Instrument.sr; return (sin(p) + 0.4 * sin(2 * p)) * 0.22 * grow }, at: 0); wet = 0.8
        }
        s.mix(s.reverb(size: 0.72), wet)
        s.scale(0.7 / max(0.001, s.peak))
        return s
    }
}

// MARK: Music

enum Composer {
    private struct Piece { var bpm: Double, swing = 0.0, beats = 4, chords: [[Int]], scale: [Int], root: Int, seed: UInt64 }
    private static let pieces: [String: Piece] = [
        // Chords are MIDI notes, lowest first; the scale is for melodies.
        "playful": Piece(bpm: 112, chords: [[48, 64, 67, 72], [55, 62, 67, 71], [57, 60, 64, 69], [53, 60, 65, 69]], scale: [0, 2, 4, 7, 9], root: 72, seed: 11),
        "curious": Piece(bpm: 100, chords: [[45, 60, 64, 69], [53, 60, 65, 69], [48, 60, 64, 67], [55, 59, 62, 67]], scale: [0, 2, 3, 7, 10], root: 69, seed: 23),
        "vintage": Piece(bpm: 138, swing: 0.32, chords: [[48, 64, 69, 71], [45, 61, 67, 71], [50, 60, 65, 69], [43, 59, 65, 69]], scale: [0, 2, 3, 4, 7, 9], root: 72, seed: 37),
        "uplifting": Piece(bpm: 118, chords: [[45, 60, 64, 69], [41, 60, 65, 69], [48, 60, 64, 67], [43, 59, 62, 67]], scale: [0, 2, 4, 7, 9], root: 72, seed: 41),
        "lofi": Piece(bpm: 78, swing: 0.22, chords: [[50, 60, 65, 69, 72], [43, 59, 65, 69, 76], [48, 59, 64, 67, 71], [45, 60, 64, 67, 71]], scale: [0, 2, 4, 7, 9], root: 72, seed: 53),
        "calm": Piece(bpm: 70, chords: [[41, 60, 64, 69], [48, 59, 64, 67], [45, 60, 64, 71], [43, 59, 62, 69]], scale: [0, 2, 4, 7, 9], root: 72, seed: 67),
    ]

    /// Whole bars fill the length exactly by nudging the tempo, then a last chord rings out.
    static func compose(_ id: String, _ seconds: Double) -> Stereo {
        let p = pieces[id]!, tail = min(3.2, seconds * 0.3), ideal = 60 / p.bpm * Double(p.beats)
        let bars = max(1, Int(((seconds - tail) / ideal).rounded())), bar = (seconds - tail) / Double(bars), beat = bar / Double(p.beats)
        var g = SeededRandom(p.seed), dry = Stereo(seconds: seconds), wet = Stereo(seconds: seconds)
        func time(_ b: Int, _ pos: Double) -> Double {   // swing delays the off-beat eighths
            let whole = pos.rounded(.down), half = pos - whole
            return Double(b) * bar + (whole + (abs(half - 0.5) < 0.01 ? 0.5 + p.swing * 0.5 : half)) * beat
        }
        var cache: [String: [Float]] = [:]
        func note(_ key: String, _ make: () -> [Float]) -> [Float] { if let x = cache[key] { return x }; let x = make(); cache[key] = x; return x }
        func play(_ x: [Float], _ t: Double, _ gain: Double, _ pan: Double = 0, send: Double = 0.3) { dry.add(x, at: t, gain: gain, pan: pan); if send > 0 { wet.add(x, at: t, gain: gain * send, pan: pan) } }
        func melodyNote(_ degree: Int) -> Int { let n = p.scale.count, o = Int((Double(degree) / Double(n)).rounded(.down)); return p.root + 12 * o + p.scale[degree - o * n] }
        /// Two-bar phrases, shaped A A' B A' so the tune repeats enough to feel written.
        func motif() -> [(Double, Int)] {
            var out: [(Double, Int)] = [], d = Int(g.unit() * 4), t = 0.0
            let steps = [0.5, 1, 0.5, 1, 1.5, 1]
            while t < Double(p.beats) * 2 - 1 { out.append((t, d)); d = (d + [-2, -1, -1, 1, 1, 2][Int(g.unit() * 6)]).clamped(-1, 7); t += steps[Int(g.unit() * 6)] }
            return out
        }
        let a = motif(), b = motif(), shaker = Instrument.shaker(&g), soft = Instrument.shaker(&g, accent: 0.5), snap = Instrument.snap(&g), brush = Instrument.brush(&g), longBrush = Instrument.brush(&g, 0.3), kick = Instrument.kick(id == "uplifting" ? 0.35 : 0.7)

        func human() -> Double { g.unit() * 0.008 }   // nobody plays exactly on the grid
        for i in 0..<bars {
            let c = p.chords[i % p.chords.count], section = (i / 8) % 3, intro = i < 2 && bars > 6, last = i == bars - 1
            // Every third eight-bar block drops back so a long bed keeps breathing.
            let thin = section == 2 && !last, full = !intro && !thin
            let phrase = (i / 2) % 4 == 2 ? b : a, tune = phrase.filter { $0.0 >= Double(i % 2 * p.beats) && $0.0 < Double((i % 2 + 1) * p.beats) }.map { ($0.0 - Double(i % 2 * p.beats), $0.1) }
            switch id {
            case "playful":
                for (k, pos) in [0.0, 1, 1.5, 2.5, 3, 3.5].enumerated() where !(intro && k % 2 == 1) {
                    for (s, m) in c.dropFirst().enumerated() { var r = SeededRandom(UInt64(m)); play(note("u\(m)") { Instrument.pluck(m, 0.75, bright: 0.45, sustain: 1.1, &r) }, time(i, pos) + Double(s) * 0.009 + human(), k == 0 ? 0.3 : 0.2, -0.3) }
                }
                for pos in [0.0, 2] { play(note("b\(c[0])\(pos)") { Instrument.bass(c[0] - 12 + (pos == 2 ? 7 : 0), beat * 0.8) }, time(i, pos), 0.42, send: 0.05) }
                if !intro { for (pos, d) in tune { let m = melodyNote(d); play(note("m\(m)") { Instrument.mallet(m) }, time(i, pos) + human(), 0.3, 0.3, send: 0.5) } }
                if full { play(kick, time(i, 0), 0.4, send: 0); play(kick, time(i, 2), 0.4, send: 0); play(snap, time(i, 1), 0.3, 0.1); play(snap, time(i, 3), 0.3, 0.1); for q in 0..<8 { play(q % 2 == 0 ? soft : shaker, time(i, Double(q) / 2), 0.22, 0.45, send: 0.1) } }
            case "curious":
                for (k, pos) in stride(from: 0.0, to: 4, by: 0.5).enumerated() where !intro || k % 2 == 0 {
                    let m = c[1 + [0, 1, 2, 1, 0, 2, 1, 2][k]]; var r = SeededRandom(UInt64(m)); play(note("p\(m)") { Instrument.pluck(m, 0.4, bright: 0.18, sustain: 0.3, &r) }, time(i, pos) + human(), k % 4 == 0 ? 0.42 : 0.3, k % 2 == 0 ? -0.35 : 0.35)
                }
                var r = SeededRandom(UInt64(c[0])); let low = note("l\(c[0])") { Instrument.pluck(c[0], 0.8, bright: 0.25, sustain: 0.7, &r) }; play(low, time(i, 0), 0.5); play(low, time(i, 2.5), 0.32)
                if !intro { for (pos, d) in tune where thin == false || pos < 2 { let m = melodyNote(d); play(note("m\(m)") { Instrument.mallet(m, hard: 0.35) }, time(i, pos), 0.26, 0.2, send: 0.6) } }
                if full { play(snap, time(i, 3), 0.17, 0.2); for q in [0.5, 1.5, 2.5, 3.5] { play(soft, time(i, q), 0.22, -0.4, send: 0.1) } }
            case "vintage":
                let next = p.chords[(i + 1) % p.chords.count][0], walk = [c[0], c[0] + 4 - (i % 4 == 2 || i % 4 == 1 ? 1 : 0), c[0] + 7, next + (next > c[0] ? -1 : 1)]
                for (k, m) in walk.enumerated() { play(note("w\(m)") { Instrument.bass(m - 12 < 28 ? m : m - 12, beat * 0.85, bite: 0.8) }, time(i, Double(k)) + human(), 0.46, send: 0.12) }
                for pos in [1.0, 3] { for (s, m) in c.dropFirst().enumerated() { var r = SeededRandom(UInt64(m)); play(note("g\(m)") { Instrument.pluck(m, 0.22, bright: 0.4, sustain: 0.35, &r) }, time(i, pos) + Double(s) * 0.006, 0.24, -0.35) } }
                if !intro, !thin { for (pos, d) in tune { let m = melodyNote(d); play(note("k\(m)") { Instrument.keys(m, 0.32, velocity: 0.9) }, time(i, pos) + human(), 0.2, 0.3, send: 0.5) } }
                for (pos, v) in [(0.0, 0.18), (1, 0.3), (1.5, 0.16), (2, 0.18), (3, 0.3), (3.5, 0.16)] { play(pos == 1 || pos == 3 ? longBrush : brush, time(i, pos), v, 0.25, send: 0.2) }
            case "uplifting":
                for m in c.dropFirst() { play(note("pad\(m)") { Instrument.pad(m, bar, attack: 0.35) }, time(i, 0), 0.13, Double(m % 5) / 5 - 0.4, send: 0.5) }
                for (k, pos) in stride(from: 0.0, to: 4, by: 0.5).enumerated() { let m = c[1 + [0, 2, 1, 2, 0, 2, 1, 2][k]] + (k % 4 == 3 ? 12 : 0); play(note("n\(m)") { Instrument.piano(m, beat, velocity: 0.6) }, time(i, pos) + human(), k == 0 ? 0.26 : 0.18, 0.2, send: 0.5) }
                if !intro { for q in stride(from: 0.0, to: 4, by: thin ? 2 : 1) { play(note("b\(c[0])") { Instrument.bass(c[0] < 40 ? c[0] : c[0] - 12, beat * 0.9) }, time(i, q), 0.34, send: 0) } }
                if full { for q in 0..<4 { play(kick, time(i, Double(q)), 0.42, send: 0) }; play(snap, time(i, 1), 0.26); play(snap, time(i, 3), 0.26); for q in 0..<8 { play(soft, time(i, Double(q) / 2), 0.2, 0.4, send: 0) }; for (pos, d) in tune { let m = melodyNote(d); play(note("m\(m)") { Instrument.piano(m, beat * 1.2, velocity: 0.8) }, time(i, pos), 0.18, -0.2, send: 0.7) } }
            case "lofi":
                for (pos, len) in [(0.0, 2.2), (2.5, 1.3)] { for (s, m) in c.dropFirst().enumerated() { play(note("e\(m)\(len)") { Instrument.keys(m, beat * len, velocity: 0.5) }, time(i, pos) + Double(s) * 0.012 + human(), 0.17, Double(s) * 0.2 - 0.3, send: 0.4) } }
                for (pos, len) in [(0.0, 1.4), (2.5, 1.1)] { play(note("b\(c[0])\(len)") { Instrument.bass(c[0] - 12, beat * len, bite: 0.15) }, time(i, pos), 0.42, send: 0) }
                if !intro { play(kick, time(i, 0), 0.5, send: 0); play(kick, time(i, 2.5), 0.42, send: 0); play(snap, time(i, 1), 0.28, send: 0.3); play(snap, time(i, 3), 0.28, send: 0.3); for q in 0..<8 { play(soft, time(i, Double(q) / 2) + human(), q % 2 == 0 ? 0.16 : 0.24, 0.3, send: 0) } }
                if full, i % 4 != 3 { for (pos, d) in tune where pos >= 1 { let m = melodyNote(d); play(note("t\(m)") { Instrument.mallet(m, hard: 0.2) }, time(i, pos), 0.15, 0.35, send: 0.9) } }
            default:   // calm
                for m in c { play(note("pad\(m)") { Instrument.pad(m, bar, attack: 1.3) }, time(i, 0), m == c[0] ? 0.17 : 0.12, Double(m % 7) / 7 - 0.4, send: 0.6) }
                for (k, pos) in [0.0, 1, 2, 3].enumerated() where !(thin && k == 3) { let m = c[1 + [0, 2, 1, 2][k]] + (k == 3 ? 12 : 0); play(note("n\(m)") { Instrument.piano(m, beat * 2, velocity: 0.35) }, time(i, pos) + human(), 0.24, 0.15, send: 0.8) }
                if !intro, i % 2 == 0 { for (pos, d) in tune.prefix(2) { let m = melodyNote(d); play(note("h\(m)") { Instrument.mallet(m, 1.4, hard: 0.15) }, time(i, pos), 0.14, -0.3, send: 1) } }
            }
        }
        // The ending: home chord, spread low to high.
        let end = Double(bars) * bar, home = id == "curious" ? [45, 57, 60, 64, 69] : id == "calm" || id == "lofi" ? [41, 53, 60, 64, 69] : [36, 48, 60, 64, 67, 72]
        for (k, m) in home.enumerated() {
            var r = SeededRandom(UInt64(m)); let x: [Float]
            switch id { case "playful", "curious": x = Instrument.pluck(m, tail, bright: 0.4, sustain: 2.2, &r); case "vintage", "lofi": x = Instrument.keys(m, tail * 0.8, velocity: 0.6); default: x = Instrument.piano(m, tail * 0.8) }
            play(x, end + Double(k) * 0.035, 0.26, Double(k) * 0.12 - 0.3, send: 0.6)
        }
        if id == "playful" || id == "vintage" { play(kick, end, 0.45, send: 0.1); play(snap, end, 0.2) }

        dry.mix(wet.reverb(size: id == "calm" ? 0.9 : 0.82), 1)
        // A consistent bed level, with the last moments easing to silence.
        let fade = Int(min(1.4, tail * 0.5) * SoundLibrary.rate), n = dry.l.count
        for i in 0..<min(fade, n) { let k = Float(i) / Float(fade); dry.l[n - 1 - i] *= k; dry.r[n - 1 - i] *= k }
        let level = AudioAnalysis.loudness(samples: dry.l, dry.r)
        if level.isFinite { dry.scale(Float(pow(10, (-20 - level) / 20))) }
        for i in 0..<n { dry.l[i] = tanh(dry.l[i]); dry.r[i] = tanh(dry.r[i]) }   // rounds off stray peaks
        return dry
    }
}
