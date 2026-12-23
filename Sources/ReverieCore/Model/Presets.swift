import Foundation

public struct Look: Sendable, Identifiable {
    public let id: String
    public let title: String
    public let grade: ColorGrade
    init(_ id: String, _ title: String, _ edit: (inout ColorGrade) -> Void) {
        self.id = id; self.title = title
        var g = ColorGrade(); edit(&g); grade = g
    }
}

public enum Looks {
    public static let all: [Look] = [
        Look("cinematic", "Cinematic") { $0.contrast = 0.18; $0.saturation = -0.08; $0.shadows = -0.08; $0.lift = RGBA(0.47, 0.505, 0.53); $0.gain = RGBA(0.535, 0.505, 0.465); $0.fade = 0.04 },
        Look("tealOrange", "Teal & Orange") { $0.contrast = 0.15; $0.vibrance = 0.25; $0.lift = RGBA(0.44, 0.51, 0.55); $0.gain = RGBA(0.56, 0.505, 0.44) },
        Look("vivid", "Vivid") { $0.contrast = 0.12; $0.vibrance = 0.45; $0.saturation = 0.1; $0.whites = 0.06 },
        Look("goldenHour", "Golden Hour") { $0.temperature = 0.42; $0.tint = 0.05; $0.exposure = 0.12; $0.highlights = -0.1; $0.vibrance = 0.2; $0.fade = 0.03 },
        Look("coolSteel", "Cool Steel") { $0.temperature = -0.35; $0.contrast = 0.14; $0.saturation = -0.2; $0.lift = RGBA(0.48, 0.5, 0.53) },
        Look("noir", "Noir") { $0.saturation = -1; $0.contrast = 0.35; $0.shadows = -0.15; $0.whites = 0.08 },
        Look("silver", "Silver") { $0.saturation = -1; $0.contrast = 0.05; $0.fade = 0.1 },
        Look("fadedFilm", "Faded Film") { $0.fade = 0.22; $0.contrast = -0.08; $0.saturation = -0.18; $0.temperature = 0.08; $0.lift = RGBA(0.51, 0.5, 0.525) },
        Look("vintage", "Vintage") { $0.fade = 0.14; $0.temperature = 0.28; $0.saturation = -0.22; $0.tint = 0.08; $0.gamma = RGBA(0.52, 0.5, 0.46) },
        Look("bleachBypass", "Bleach Bypass") { $0.saturation = -0.5; $0.contrast = 0.38; $0.highlights = 0.1 },
        Look("neonNight", "Neon Night") { $0.vibrance = 0.4; $0.contrast = 0.2; $0.lift = RGBA(0.52, 0.46, 0.57); $0.gain = RGBA(0.52, 0.49, 0.54); $0.shadows = -0.1 },
        Look("cleanBright", "Clean & Bright") { $0.exposure = 0.22; $0.shadows = 0.18; $0.contrast = 0.04; $0.vibrance = 0.12; $0.whites = 0.05 },
        Look("moody", "Moody") { $0.exposure = -0.22; $0.contrast = 0.16; $0.saturation = -0.24; $0.shadows = -0.12; $0.temperature = -0.1 },
        Look("pastel", "Pastel") { $0.contrast = -0.18; $0.saturation = -0.12; $0.exposure = 0.18; $0.fade = 0.12; $0.vibrance = 0.15 },
    ]
    public static func find(_ id: String) -> Look? { all.first { $0.id.lowercased() == id.lowercased() || $0.title.lowercased() == id.lowercased() } }
}

public struct CaptionPreset: Sendable, Identifiable {
    public let id: String
    public let title: String
    public let style: TextStyle
    public let animation: TextAnimation
    init(_ id: String, _ title: String, _ animation: TextAnimation = .none, _ edit: (inout TextStyle) -> Void) {
        self.id = id; self.title = title; self.animation = animation
        var s = TextStyle(); s.size = 58; edit(&s); style = s
    }
}

public enum CaptionPresets {
    public static let standard = all[0]
    public static let all: [CaptionPreset] = [
        CaptionPreset("clean", "Clean") { $0.weight = 600; $0.shadow = 0.6 },
        CaptionPreset("bold", "Bold Pop", .pop) { $0.weight = 900; $0.size = 78; $0.uppercase = true; $0.strokeWidth = 7; $0.highlight = .color },
        CaptionPreset("karaoke", "Karaoke") { $0.weight = 800; $0.size = 66; $0.strokeWidth = 4; $0.highlight = .box; $0.highlightColor = RGBA(0.36, 0.33, 0.95) },
        CaptionPreset("reveal", "Word Reveal") { $0.weight = 800; $0.size = 68; $0.shadow = 0.7; $0.highlight = .reveal },
        CaptionPreset("broadcast", "Broadcast") { $0.weight = 500; $0.size = 48; $0.shadow = 0; $0.background = RGBA(0, 0, 0, 0.72); $0.backgroundRadius = 6 },
        CaptionPreset("minimal", "Minimal", .fade) { $0.weight = 400; $0.size = 46; $0.shadow = 0.5; $0.tracking = 0.4 },
        CaptionPreset("editorial", "Editorial", .fade) { $0.font = "New York"; $0.weight = 500; $0.italic = true; $0.size = 60; $0.shadow = 0.5 },
        CaptionPreset("neon", "Neon") { $0.weight = 800; $0.size = 64; $0.color = RGBA(0.75, 1, 0.3); $0.shadow = 0.8; $0.highlight = .color; $0.highlightColor = .white },
        CaptionPreset("wartime", "Wartime") { $0.font = "American Typewriter"; $0.weight = 700; $0.size = 54; $0.color = RGBA(0.13, 0.12, 0.1); $0.shadow = 0; $0.background = RGBA(0.93, 0.87, 0.72); $0.paper = true; $0.highlight = .box; $0.highlightColor = RGBA(0.87, 0.69, 0.35) },
    ]
    public static func find(_ id: String) -> CaptionPreset? { all.first { $0.id.lowercased() == id.lowercased() || $0.title.lowercased() == id.lowercased() } }
}

public struct TitlePreset: Sendable, Identifiable {
    public let id: String
    public let title: String
    public let content: TextContent
    public let x: Double, y: Double
    init(_ id: String, _ title: String, x: Double = 0, y: Double = 0, _ edit: (inout TextContent) -> Void) {
        self.id = id; self.title = title; self.x = x; self.y = y
        var c = TextContent(); c.text = title; edit(&c); content = c
    }
}

public enum TitlePresets {
    public static let all: [TitlePreset] = [
        TitlePreset("title", "Title") { $0.text = "Your Title"; $0.style.size = 130; $0.style.weight = 800; $0.animateIn = .fade; $0.animateOut = .fade },
        TitlePreset("bigImpact", "Big Impact") { $0.text = "BIG IMPACT"; $0.style.size = 200; $0.style.weight = 900; $0.style.uppercase = true; $0.style.tracking = -3; $0.animateIn = .pop },
        TitlePreset("subtitle", "Subtitle", y: 0.12) { $0.text = "A supporting line"; $0.style.size = 56; $0.style.weight = 400; $0.animateIn = .slideUp; $0.animateOut = .fade },
        TitlePreset("lowerThird", "Lower Third", x: -0.27, y: 0.34) { $0.text = "Full Name\nRole or place"; $0.style.size = 50; $0.style.weight = 700; $0.style.align = .left; $0.style.background = RGBA(0.05, 0.05, 0.07, 0.78); $0.style.backgroundPadding = 24; $0.style.shadow = 0; $0.style.maxWidth = 0.42; $0.animateIn = .slideRight; $0.animateOut = .fade },
        TitlePreset("quote", "Quote") { $0.text = "“Something worth\nremembering.”"; $0.style.font = "New York"; $0.style.italic = true; $0.style.weight = 500; $0.style.size = 88; $0.animateIn = .fade; $0.animationDuration = 0.7; $0.animateOut = .fade },
        TitlePreset("typewriter", "Typewriter") { $0.text = "It was a quiet night."; $0.style.font = "Menlo"; $0.style.size = 60; $0.style.weight = 400; $0.animateIn = .typewriter; $0.animationDuration = 1.6 },
        TitlePreset("callout", "Callout", y: -0.3) { $0.text = "Look here"; $0.style.size = 60; $0.style.weight = 700; $0.style.color = .black; $0.style.background = RGBA(1, 0.84, 0.04); $0.style.shadow = 0; $0.style.backgroundPadding = 22; $0.animateIn = .pop },
        TitlePreset("outline", "Outline") { $0.text = "OUTLINE"; $0.style.size = 170; $0.style.weight = 900; $0.style.color = RGBA(1, 1, 1, 0); $0.style.strokeColor = .white; $0.style.strokeWidth = 5; $0.style.shadow = 0; $0.animateIn = .zoomIn },
    ]
    public static func find(_ id: String) -> TitlePreset? { all.first { $0.id.lowercased() == id.lowercased() || $0.title.lowercased() == id.lowercased() } }
}

public enum MotionPreset: String, CaseIterable, Sendable {
    case zoomIn, zoomOut, panLeft, panRight, panUp, panDown, pulse, shake, spinIn, dropIn
    public var title: String { rawValue.replacingOccurrences(of: "([A-Z])", with: " $1", options: .regularExpression).capitalized }

    /// Writes keyframes for the motion across the whole clip.
    public func apply(to c: inout Clip) {
        let s = c.transform.scale, x = c.transform.x, y = c.transform.y, d = c.duration
        for p in ["x", "y", "scale", "rotation"] { c.keyframes[p] = nil }
        func keys(_ p: AnimProperty, _ k: [Keyframe]) { c.keyframes[p.rawValue] = k }
        switch self {
        case .zoomIn: keys(.scale, [Keyframe(0, s, .linear), Keyframe(d, s * 1.18, .linear)])
        case .zoomOut: keys(.scale, [Keyframe(0, s * 1.18, .linear), Keyframe(d, s, .linear)])
        case .panLeft, .panRight, .panUp, .panDown:
            let horizontal = self == .panLeft || self == .panRight, sign: Double = self == .panLeft || self == .panUp ? 1 : -1
            keys(.scale, [Keyframe(0, s * 1.14, .linear)])
            keys(horizontal ? .x : .y, [Keyframe(0, (horizontal ? x : y) + 0.06 * sign, .linear), Keyframe(d, (horizontal ? x : y) - 0.06 * sign, .linear)])
        case .pulse:
            var k: [Keyframe] = [], t = 0.0
            while t < d { k.append(Keyframe(t, s, .easeOut)); k.append(Keyframe(min(d, t + 0.12), s * 1.06, .easeOut)); k.append(Keyframe(min(d, t + 0.45), s, .linear)); t += 1 }
            keys(.scale, k)
        case .shake:
            var kx: [Keyframe] = [], ky: [Keyframe] = [], t = 0.0, i = 0
            let wobble = [0.0, 1, -0.7, 0.4, -1, 0.8, -0.3, 0.6]
            while t < d { kx.append(Keyframe(t, x + wobble[i % 8] * 0.008, .linear)); ky.append(Keyframe(t, y + wobble[(i * 3 + 2) % 8] * 0.008, .linear)); t += 0.07; i += 1 }
            keys(.scale, [Keyframe(0, s * 1.03, .linear)]); keys(.x, kx); keys(.y, ky)
        case .spinIn:
            let e = min(0.6, d)
            keys(.rotation, [Keyframe(0, c.transform.rotation - 180, .easeOut), Keyframe(e, c.transform.rotation, .linear)])
            keys(.scale, [Keyframe(0, 0.01, .easeOut), Keyframe(e, s, .linear)])
        case .dropIn: keys(.y, [Keyframe(0, y - 1.1, .easeOut), Keyframe(min(0.5, d), y, .linear)])
        }
    }
}
