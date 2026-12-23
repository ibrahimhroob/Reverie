import Foundation
import CoreMedia
import CoreGraphics

// MARK: Primitives

public struct RGBA: Hashable, Sendable, Codable {
    public var r, g, b, a: Double
    public init(_ r: Double, _ g: Double, _ b: Double, _ a: Double = 1) { self.r = r; self.g = g; self.b = b; self.a = a }

    public init?(hex: String) {
        var s = hex.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("#") { s.removeFirst() }
        if s.count == 3 { s = s.map { "\($0)\($0)" }.joined() }
        guard s.count == 6 || s.count == 8, let v = UInt64(s, radix: 16) else { return nil }
        let full = s.count == 8 ? v : (v << 8) | 0xff
        self.init(Double((full >> 24) & 255) / 255, Double((full >> 16) & 255) / 255, Double((full >> 8) & 255) / 255, Double(full & 255) / 255)
    }
    public var hex: String {
        func b8(_ v: Double) -> Int { Int((v.clamped(0, 1) * 255).rounded()) }
        let base = String(format: "#%02X%02X%02X", b8(r), b8(g), b8(b))
        return a >= 0.999 ? base : base + String(format: "%02X", b8(a))
    }
    public init(from decoder: Decoder) throws {
        let box = try decoder.singleValueContainer()
        if let v = try? box.decode([Double].self), v.count == 4 { self.init(v[0], v[1], v[2], v[3]); return }
        let s = try box.decode(String.self)
        guard let c = RGBA(hex: s) else { throw ReverieError("Invalid colour '\(s)'. Use #RRGGBB or #RRGGBBAA.") }
        self = c
    }
    /// Hex when that is exact, otherwise full precision: rounding colour-wheel values would tint a reopened project.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        if RGBA(hex: hex) == self { try c.encode(hex) } else { try c.encode([r, g, b, a]) }
    }

    public static let white = RGBA(1, 1, 1), black = RGBA(0, 0, 0), clear = RGBA(0, 0, 0, 0)
    public var cgColor: CGColor { CGColor(srgbRed: r, green: g, blue: b, alpha: a) }
    public var simd: SIMD4<Float> { SIMD4(Float(r), Float(g), Float(b), Float(a)) }
}

// MARK: Media

public enum MediaKind: String, Codable, Sendable { case video, audio, image }

public struct MediaAsset: Codable, Hashable, Sendable, Identifiable {
    public var id: String = NewID.make("asset")
    public var name: String = ""
    public var path: String = ""
    public var kind: MediaKind = .video
    public var duration: Double = 0
    public var width: Int = 0
    public var height: Int = 0
    public var fps: Double = 0
    public var hasAudio: Bool = false
    public var codec: String = ""
    /// Set for sounds from the built-in library, which are never treated as speech.
    public var library: String?
    public init() {}
    public var url: URL { URL(fileURLWithPath: path) }
    public var exists: Bool { FileManager.default.fileExists(atPath: path) }
}

// MARK: Clip parts

public struct Transform: Codable, Hashable, Sendable {
    public enum Fit: String, Codable, CaseIterable, Sendable { case fit, fill, stretch }
    /// Offset from the canvas centre as a fraction of canvas width / height. Positive y is down.
    public var x: Double = 0
    public var y: Double = 0
    public var scale: Double = 1
    public var rotation: Double = 0
    public var flipH = false
    public var flipV = false
    public var fit: Fit = .fit
    /// Fills empty canvas behind a letterboxed clip with a blurred copy of itself.
    public var blurFill = false
    public init() {}
}

public struct Crop: Codable, Hashable, Sendable {
    public var left = 0.0, top = 0.0, right = 0.0, bottom = 0.0
    public init() {}
    public var isIdentity: Bool { left == 0 && top == 0 && right == 0 && bottom == 0 }
}

public enum BlendMode: String, Codable, CaseIterable, Sendable {
    case normal, multiply, screen, overlay, softLight, hardLight, darken, lighten, add, difference, exclusion, colorDodge, colorBurn
    var index: Float { Float(Self.allCases.firstIndex(of: self)!) }
}

public struct CurvePoint: Codable, Hashable, Sendable {
    public var x, y: Double
    public init(_ x: Double, _ y: Double) { self.x = x; self.y = y }
}

public struct ColorGrade: Codable, Hashable, Sendable {
    public var exposure = 0.0      // stops, -4...4
    public var contrast = 0.0      // -1...1
    public var saturation = 0.0    // -1...1
    public var vibrance = 0.0      // -1...1
    public var temperature = 0.0   // -1 cool ... 1 warm
    public var tint = 0.0          // -1 green ... 1 magenta
    public var highlights = 0.0
    public var shadows = 0.0
    public var whites = 0.0
    public var blacks = 0.0
    public var hue = 0.0           // degrees
    public var fade = 0.0          // 0...1 lifted matte blacks
    public var lift = RGBA(0.5, 0.5, 0.5)    // colour wheels, 0.5 is neutral
    public var gamma = RGBA(0.5, 0.5, 0.5)
    public var gain = RGBA(0.5, 0.5, 0.5)
    public var curve: [CurvePoint] = []
    public var curveR: [CurvePoint] = []
    public var curveG: [CurvePoint] = []
    public var curveB: [CurvePoint] = []
    public var lutPath: String?
    public var lutIntensity = 1.0
    public init() {}
    public var hasCurves: Bool { !(curve.isEmpty && curveR.isEmpty && curveG.isEmpty && curveB.isEmpty) }
    public var isIdentity: Bool { self == ColorGrade() }
}

public struct ChromaKey: Codable, Hashable, Sendable {
    public var color = RGBA(0, 0.85, 0.2)
    public var tolerance = 0.18
    public var softness = 0.1
    public var spill = 0.6
    public init() {}
}

public enum Cutout: String, Codable, CaseIterable, Sendable { case off, removeBackground, blurBackground }

public struct Effects: Codable, Hashable, Sendable {
    public var blur = 0.0            // 0...1
    public var sharpen = 0.0         // 0...1
    public var glow = 0.0            // 0...1
    public var vignette = 0.0        // 0...1
    public var grain = 0.0           // 0...1
    public var pixelate = 0.0        // 0...1
    public var chromaticAberration = 0.0 // 0...1
    public var glitch = 0.0          // 0...1
    public var chromaKey: ChromaKey?
    public var cutout: Cutout = .off
    public var cornerRadius = 0.0    // 0...1 of half the short side
    public var borderWidth = 0.0     // 0...1 of canvas height / 20
    public var borderColor = RGBA.white
    public var shadow = 0.0          // 0...1
    public init() {}
}

public struct AudioFX: Codable, Hashable, Sendable {
    public enum EQ: String, Codable, CaseIterable, Sendable { case none, voice, bassBoost, trebleBoost, telephone, warm }
    public var voiceIsolation = 0.0  // 0...1, neural voice isolation mix
    public var eq: EQ = .none
    public var compressor = false
    public var reverb = 0.0          // 0...1
    /// Brings the whole recording to this loudness in LUFS, with a limiter so nothing clips.
    public var loudness: Double?
    public init() {}
    public var isIdentity: Bool { self == AudioFX() }
}

public enum Easing: String, Codable, CaseIterable, Sendable {
    case linear, easeIn, easeOut, easeInOut, hold, overshoot
    public func apply(_ t: Double) -> Double {
        switch self {
        case .linear: return t
        case .easeIn: return t * t * t
        case .easeOut: let u = 1 - t; return 1 - u * u * u
        case .easeInOut: return t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2
        case .hold: return 0
        case .overshoot: let u = t - 1; return 1 + 2.4 * u * u * u + 1.4 * u * u   // runs about 7% past, then settles
        }
    }
}

public struct Keyframe: Codable, Hashable, Sendable {
    /// Seconds from the start of the clip on the timeline.
    public var time: Double
    public var value: Double
    /// Interpolation from this keyframe to the next one.
    public var easing: Easing
    public init(_ time: Double, _ value: Double, _ easing: Easing = .easeInOut) { self.time = time; self.value = value; self.easing = easing }
}

public enum AnimProperty: String, Codable, CaseIterable, Sendable {
    case x, y, scale, rotation, opacity, volume, blur, exposure, contrast, saturation, temperature
    public var range: ClosedRange<Double> {
        switch self {
        case .x, .y: return -4...4
        case .scale: return 0...20
        case .rotation: return -3600...3600
        case .opacity, .blur: return 0...1
        case .volume: return 0...4
        case .exposure: return -4...4
        case .contrast, .saturation, .temperature: return -1...1
        }
    }
}

public enum TransitionKind: String, Codable, CaseIterable, Sendable {
    case crossfade, dipToBlack, dipToWhite, wipeLeft, wipeRight, wipeUp, wipeDown, slideLeft, slideRight, slideUp, slideDown, zoom, iris, whipPan, glitch, blur
    var index: Float { Float(Self.allCases.firstIndex(of: self)!) }
    public var title: String {
        rawValue.replacingOccurrences(of: "([A-Z])", with: " $1", options: .regularExpression).capitalized
    }
}

public struct Transition: Codable, Hashable, Sendable {
    public var kind: TransitionKind
    public var duration: Double
    public init(_ kind: TransitionKind = .crossfade, _ duration: Double = 0.5) { self.kind = kind; self.duration = duration }
}

public struct WordTiming: Codable, Hashable, Sendable {
    public var text: String
    /// Seconds; relative to the clip for captions, to the media file for transcripts.
    public var start: Double
    public var end: Double
    /// Colour of a key word in a caption; it keeps this colour whether or not it is being spoken.
    public var color: RGBA?
    public init(_ text: String, _ start: Double, _ end: Double, color: RGBA? = nil) { self.text = text; self.start = start; self.end = end; self.color = color }
}

public enum TextAnimation: String, Codable, CaseIterable, Sendable { case none, fade, slideUp, slideDown, slideLeft, slideRight, pop, typewriter, zoomIn }
public enum TextAlign: String, Codable, CaseIterable, Sendable { case left, center, right }
public enum WordHighlight: String, Codable, CaseIterable, Sendable { case none, color, box, reveal }

public struct TextStyle: Codable, Hashable, Sendable {
    public var font = "SF Pro Display"
    public var size = 72.0           // points on a 1080-pixel-tall canvas
    public var weight = 700          // 100...900
    public var italic = false
    public var uppercase = false
    public var color = RGBA.white
    public var align: TextAlign = .center
    public var tracking = 0.0
    public var lineHeight = 1.1
    public var maxWidth = 0.86       // fraction of canvas width
    public var strokeColor = RGBA.black
    public var strokeWidth = 0.0     // points at the 1080 reference
    public var shadow = 0.35         // 0...1
    public var background: RGBA?
    public var backgroundRadius = 14.0
    public var backgroundPadding = 18.0
    public var highlight: WordHighlight = .none
    public var highlightColor = RGBA(1, 0.84, 0.04)
    public var stencil = false       // gaps through the letters, as painted on crates
    public var paper = false         // the background box becomes a torn strip of old paper
    public init() {}
}

public struct TextContent: Codable, Hashable, Sendable {
    public var text = "Text"
    public var style = TextStyle()
    public var animateIn: TextAnimation = .none
    public var animateOut: TextAnimation = .none
    public var animationDuration = 0.35
    /// Present on caption clips; drives per-word highlighting.
    public var words: [WordTiming] = []
    public var isCaption = false
    public init() {}
}

public struct SolidContent: Codable, Hashable, Sendable {
    public var color = RGBA(0.1, 0.1, 0.12)
    public var color2: RGBA?         // gradient end
    public var angle = 90.0
    public init() {}
}

public enum ClipContent: Codable, Hashable, Sendable {
    case media(String)
    case text(TextContent)
    case solid(SolidContent)
    case adjustment
}

// MARK: Clip

public struct Clip: Codable, Hashable, Sendable, Identifiable {
    public var id: String = NewID.make("clip")
    public var name: String = ""
    public var content: ClipContent = .adjustment
    public var start: Double = 0
    public var duration: Double = 1
    public var sourceIn: Double = 0
    public var speed: Double = 1
    public var reversed = false
    /// Holds the single source frame at `sourceIn` for the whole clip.
    public var freeze = false
    public var enabled = true
    public var linkID: String?

    public var transform = Transform()
    public var crop = Crop()
    public var opacity = 1.0
    public var blend: BlendMode = .normal
    public var grade = ColorGrade()
    public var look: String?
    public var effects = Effects()
    public var videoFadeIn = 0.0
    public var videoFadeOut = 0.0
    public var transitionIn: Transition?
    public var keyframes: [String: [Keyframe]] = [:]

    public var volume = 1.0
    public var muted = false
    public var fadeIn = 0.0
    public var fadeOut = 0.0
    public var audioFX = AudioFX()

    public init() {}
    public init(_ content: ClipContent, start: Double, duration: Double) { self.content = content; self.start = start; self.duration = duration }

    public var end: Double { start + duration }
    public var sourceDuration: Double { freeze ? 0 : duration * speed }
    public var assetID: String? { if case .media(let id) = content { return id }; return nil }
    public var text: TextContent? {
        get { if case .text(let t) = content { return t }; return nil }
        set { if let newValue { content = .text(newValue) } }
    }
    public var isCaption: Bool { text?.isCaption ?? false }

    /// Media time shown at a timeline time.
    public func sourceTime(at t: Double) -> Double {
        if freeze { return sourceIn }
        let local = (t - start) * speed
        return reversed ? sourceIn + sourceDuration - local : sourceIn + local
    }

    public func value(_ p: AnimProperty, at local: Double, base: Double) -> Double {
        guard let k = keyframes[p.rawValue], let first = k.first else { return base }
        if local <= first.time { return first.value }
        for i in 1..<max(1, k.count) where local < k[i].time {
            let a = k[i - 1], b = k[i]
            return a.value + (b.value - a.value) * a.easing.apply((local - a.time) / max(1e-6, b.time - a.time))
        }
        return k[k.count - 1].value
    }

    /// The part of the clip between two clip-relative times, repositioned at the matching timeline time.
    public func piece(from a: Double, to b: Double, newID: Bool) -> Clip {
        var c = self
        if newID { c.id = NewID.make("clip") }
        c.start = start + a
        c.duration = b - a
        if !freeze { c.sourceIn = reversed ? sourceIn + (duration - b) * speed : sourceIn + a * speed }
        let atHead = a <= 1e-6, atTail = b >= duration - 1e-6
        if !atHead { c.fadeIn = 0; c.videoFadeIn = 0; c.transitionIn = nil }
        if !atTail { c.fadeOut = 0; c.videoFadeOut = 0 }
        for (name, keys) in keyframes {
            guard let p = AnimProperty(rawValue: name) else { continue }
            var kept = keys.filter { $0.time > a + 1e-6 && $0.time < b - 1e-6 }
            let easingIn = keys.last(where: { $0.time <= a + 1e-6 })?.easing ?? .linear
            // Boundary keys sample the original curve so a cut never changes the picture at the cut point.
            kept.insert(Keyframe(a, value(p, at: a, base: 0), kept.isEmpty || easingIn == .hold ? easingIn : .linear), at: 0)
            kept.append(Keyframe(b, value(p, at: b, base: 0), .linear))
            c.keyframes[name] = kept.map { Keyframe($0.time - a, $0.value, $0.easing) }
        }
        if case .text(var t) = content, !t.words.isEmpty, !(atHead && atTail) {
            t.words = t.words.filter { ($0.start + $0.end) / 2 >= a && ($0.start + $0.end) / 2 < b }
                .map { WordTiming($0.text, max(0, $0.start - a), min(b - a, $0.end - a), color: $0.color) }
            t.text = t.words.map(\.text).joined(separator: " ")
            c.content = .text(t)
        }
        return c
    }
}

// MARK: Track & project

public enum TrackKind: String, Codable, Sendable { case video, audio }

public struct Track: Codable, Hashable, Sendable, Identifiable {
    public var id: String = NewID.make("track")
    public var kind: TrackKind = .video
    public var name: String = ""
    public var clips: [Clip] = []
    public var muted = false
    public var solo = false
    public var hidden = false
    public var locked = false
    /// When false, ripple edits on other tracks leave this track alone (useful for music beds).
    public var syncLock = true
    public var volume = 1.0
    public init(_ kind: TrackKind = .video, _ name: String = "") { self.kind = kind; self.name = name }
    public var end: Double { clips.last?.end ?? 0 }
}

public struct Marker: Codable, Hashable, Sendable, Identifiable {
    public var id: String = NewID.make("mark")
    public var time: Double
    public var label: String
    public var color: RGBA
    public init(_ time: Double, _ label: String = "", _ color: RGBA = RGBA(0.98, 0.45, 0.35)) { self.time = time; self.label = label; self.color = color }
}

public struct ProjectSettings: Codable, Hashable, Sendable {
    public var width = 1920
    public var height = 1080
    public var fps = 30.0
    public var background = RGBA.black
    public var masterVolume = 1.0
    public init() {}
    public var size: CGSize { CGSize(width: width, height: height) }
    public var aspect: Double { Double(width) / Double(max(1, height)) }
    /// Exact rational frame duration, including the 1001-based NTSC rates.
    public var frameDuration: CMTime {
        for base in [24, 30, 60, 120] where abs(fps - Double(base) * 1000 / 1001) < 0.005 {
            return CMTime(value: 1001, timescale: CMTimeScale(base * 1000))
        }
        if abs(fps - fps.rounded()) < 1e-6 { return CMTime(value: 1, timescale: CMTimeScale(fps.rounded())) }
        return CMTime(value: 1000, timescale: CMTimeScale((fps * 1000).rounded()))
    }
    public var exactFPS: Double { 1 / frameDuration.seconds }
}

public struct Project: Codable, Hashable, Sendable, Identifiable {
    public var version = 1
    public var id: String = NewID.make("proj")
    public var name = "Untitled"
    public var settings = ProjectSettings()
    public var assets: [MediaAsset] = []
    /// Video tracks run bottom to top, followed by audio tracks top to bottom.
    public var tracks: [Track] = [Track(.video, "Video 1"), Track(.audio, "Audio 1")]
    public var markers: [Marker] = []
    public var captionStyle = CaptionPresets.standard.style
    public var captionY = 0.33
    public init() {}
    public init(name: String) { self.name = name }

    public var duration: Double { tracks.map(\.end).max() ?? 0 }
    public var videoTracks: [Track] { tracks.filter { $0.kind == .video } }
    public var audioTracks: [Track] { tracks.filter { $0.kind == .audio } }
    public func asset(_ id: String?) -> MediaAsset? { id.flatMap { i in assets.first { $0.id == i } } }
    public func trackIndex(_ id: String) -> Int? { tracks.firstIndex { $0.id == id } }
    public func locate(_ clipID: String) -> (track: Int, clip: Int)? {
        for (t, track) in tracks.enumerated() { if let c = track.clips.firstIndex(where: { $0.id == clipID }) { return (t, c) } }
        return nil
    }
    public func clip(_ id: String) -> Clip? { locate(id).map { tracks[$0.track].clips[$0.clip] } }
    public var allClips: [Clip] { tracks.flatMap(\.clips) }
}

// MARK: Persistence

extension Project {
    /// Overlays stored JSON on current defaults, so projects saved by older versions keep opening.
    public static func load(_ data: Data) throws -> Project {
        let raw = try JSONValue.parse(data)
        let clipDefaults = try JSONValue.encode(Clip()), trackDefaults = try JSONValue.encode(Track()), assetDefaults = try JSONValue.encode(MediaAsset())
        let textDefaults = try JSONValue.encode(TextContent())
        var merged = try JSONValue.encode(Project()).merging(raw)
        merged["assets"] = .array((raw["assets"]?.array ?? []).map { assetDefaults.merging($0) })
        merged["tracks"] = .array((raw["tracks"]?.array ?? []).map { t in
            var track = trackDefaults.merging(t)
            track["clips"] = .array((t["clips"]?.array ?? []).map { c in
                var base = clipDefaults
                base["content"] = nil
                var clip = base.merging(c)
                if let text = c["content"]?["text"]?["_0"] { clip["content"] = ["text": ["_0": textDefaults.merging(text)]] }
                return clip
            })
            return track
        })
        return try merged.decode(Project.self)
    }
    public func serialized() throws -> Data { try JSONValue.encode(self).data(pretty: true) }
}
