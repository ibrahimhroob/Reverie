import Foundation
import AVFoundation
import CoreVideo
import Vision
import VideoToolbox
import simd

/// Clip parameters read at render time. Changing a slider updates this box and redraws the current frame,
/// without rebuilding the composition.
public final class RenderStore: @unchecked Sendable {
    struct State {
        var clips: [String: Clip] = [:]
        var settings = ProjectSettings()
        var images: [String: URL] = [:]
        var highQuality = false
    }
    let state: Locked<State>
    init(_ project: Project, images: [String: URL], highQuality: Bool) {
        state = Locked(State(images: images, highQuality: highQuality))
        update(project)
    }
    func update(_ project: Project) {
        let clips = Dictionary(project.videoTracks.flatMap(\.clips).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        state.with { $0.clips = clips; $0.settings = project.settings }
    }
}

struct RenderLayer: Sendable {
    var clipID: String
    var trackID: CMPersistentTrackID?
    var imageKey: String?
    var span: TimeSpan
    var naturalSize: CGSize = .zero
    var preferred: CGAffineTransform = .identity
    var transitionIn: (kind: TransitionKind, span: TimeSpan)?
    var transitionOut: (kind: TransitionKind, span: TimeSpan)?
}

final class TimelineInstruction: NSObject, AVVideoCompositionInstructionProtocol, @unchecked Sendable {
    let timeRange: CMTimeRange
    let enablePostProcessing = false
    let containsTweening = true
    let requiredSourceTrackIDs: [NSValue]?
    let passthroughTrackID = kCMPersistentTrackID_Invalid
    let layers: [RenderLayer]
    let store: RenderStore

    init(range: CMTimeRange, layers: [RenderLayer], store: RenderStore) {
        timeRange = range
        self.layers = layers
        self.store = store
        requiredSourceTrackIDs = Array(Set(layers.compactMap(\.trackID))).sorted().map { NSNumber(value: $0) }
    }
}

public class TimelineCompositor: NSObject, AVVideoCompositing, @unchecked Sendable {
    private let queue = DispatchQueue(label: "app.reverie.compositor", qos: .userInteractive)
    private let segmenter = PersonSegmenter()

    /// Formats the media engine decodes to natively, so source frames arrive without conversion.
    public var sourcePixelBufferAttributes: [String: any Sendable]? {
        [kCVPixelBufferPixelFormatTypeKey as String: [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange],
         kCVPixelBufferMetalCompatibilityKey as String: true,
         kCVPixelBufferIOSurfacePropertiesKey as String: [String: String]()]
    }
    var outputFormat: OSType { kCVPixelFormatType_32BGRA }
    public var requiredPixelBufferAttributesForRenderContext: [String: any Sendable] {
        [kCVPixelBufferPixelFormatTypeKey as String: outputFormat, kCVPixelBufferMetalCompatibilityKey as String: true, kCVPixelBufferIOSurfacePropertiesKey as String: [String: String]()]
    }
    public func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {}

    // Reverie converts HDR and wide-colour footage itself. When AVFoundation does it, the first frame of
    // every HDR track comes out unconverted: a pale flash at the start and at each cut to a new track.
    public var supportsWideColorSourceFrames: Bool { true }
    public var supportsHDRSourceFrames: Bool { true }
    public var canConformColorOfSourceFrames: Bool { true }
    private let colour = ColourConformer()

    public func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
        queue.async { [self] in
            autoreleasepool {
                guard let instruction = request.videoCompositionInstruction as? TimelineInstruction, let out = request.renderContext.newPixelBuffer() else {
                    return request.finish(with: ReverieError("No render target"))
                }
                CVBufferSetAttachment(out, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
                CVBufferSetAttachment(out, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
                CVBufferSetAttachment(out, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
                let planner = FramePlanner(store: instruction.store.state.current, size: SIMD2(CVPixelBufferGetWidth(out), CVPixelBufferGetHeight(out)),
                                           time: request.compositionTime.seconds, segmenter: segmenter)
                let plan = planner.plan(instruction.layers) { request.sourceFrame(byTrackID: $0).map(colour.conform) }
                let box = UncheckedBox((request, out))
                MetalRenderer.shared.render(plan, to: out) { error in
                    if let error { box.value.0.finish(with: error) } else { box.value.0.finish(withComposedVideoFrame: box.value.1) }
                }
            }
        }
    }
    public func cancelAllPendingVideoCompositionRequests() {}
}

/// Writes 8-bit YUV directly, the encoder's native input.
public final class ExportCompositor8: TimelineCompositor, @unchecked Sendable { override var outputFormat: OSType { kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange } }
/// Writes 10-bit YUV for HEVC Main10 and ProRes.
public final class ExportCompositor10: TimelineCompositor, @unchecked Sendable { override var outputFormat: OSType { kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange } }

/// Brings footage recorded in another colour space (iPhone HDR, Display P3, SD video) to the timeline's BT.709.
final class ColourConformer: @unchecked Sendable {
    private var session: VTPixelTransferSession?
    private var pool: CVPixelBufferPool?
    private var poolSize = (0, 0)
    private var last: [(source: CVPixelBuffer, result: CVPixelBuffer)] = []

    static func needed(_ pb: CVPixelBuffer) -> Bool {
        func differs(_ key: CFString, _ plain: [CFString]) -> Bool {
            guard let tag = CVBufferCopyAttachment(pb, key, nil) as? String else { return false }
            return !plain.contains { $0 as String == tag }
        }
        return differs(kCVImageBufferColorPrimariesKey, [kCVImageBufferColorPrimaries_ITU_R_709_2])
            || differs(kCVImageBufferTransferFunctionKey, [kCVImageBufferTransferFunction_ITU_R_709_2])
    }

    func conform(_ pb: CVPixelBuffer) -> CVPixelBuffer {
        guard Self.needed(pb) else { return pb }
        // A held frame arrives as the same buffer again and again.
        if let hit = last.first(where: { $0.source === pb }) { return hit.result }
        guard let session = session ?? make(), let out = buffer(CVPixelBufferGetWidth(pb), CVPixelBufferGetHeight(pb)),
              VTPixelTransferSessionTransferImage(session, from: pb, to: out) == noErr else { return pb }
        last.append((pb, out))
        if last.count > 4 { last.removeFirst() }
        return out
    }

    private func make() -> VTPixelTransferSession? {
        var s: VTPixelTransferSession?
        VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &s)
        guard let s else { return nil }
        VTSessionSetProperty(s, key: kVTPixelTransferPropertyKey_DestinationColorPrimaries, value: kCVImageBufferColorPrimaries_ITU_R_709_2)
        VTSessionSetProperty(s, key: kVTPixelTransferPropertyKey_DestinationTransferFunction, value: kCVImageBufferTransferFunction_ITU_R_709_2)
        VTSessionSetProperty(s, key: kVTPixelTransferPropertyKey_DestinationYCbCrMatrix, value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        session = s
        return s
    }

    private func buffer(_ w: Int, _ h: Int) -> CVPixelBuffer? {
        if pool == nil || poolSize != (w, h) {
            pool = nil
            CVPixelBufferPoolCreate(nil, nil, [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelBufferWidthKey: w, kCVPixelBufferHeightKey: h,
                                               kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [String: String]()] as CFDictionary, &pool)
            poolSize = (w, h)
        }
        guard let pool else { return nil }
        var out: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out)
        guard let out else { return nil }
        CVBufferSetAttachment(out, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(out, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(out, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        return out
    }
}

final class UncheckedBox<T>: @unchecked Sendable { let value: T; init(_ v: T) { value = v } }

/// Person mattes from Vision, which runs this model on the Neural Engine.
final class PersonSegmenter: @unchecked Sendable {
    private let handler = VNSequenceRequestHandler()
    private var cache: [(CVPixelBuffer, Bool, CVPixelBuffer)] = []
    func matte(_ pb: CVPixelBuffer, accurate: Bool) -> CVPixelBuffer? {
        if let hit = cache.first(where: { $0.0 === pb && $0.1 == accurate }) { return hit.2 }
        let r = VNGeneratePersonSegmentationRequest()
        r.qualityLevel = accurate ? .accurate : .balanced
        r.outputPixelFormat = kCVPixelFormatType_OneComponent8
        try? VNImageRequestHandler(cvPixelBuffer: pb).perform([r])
        guard let m = r.results?.first?.pixelBuffer else { return nil }
        cache.append((pb, accurate, m))
        if cache.count > 3 { cache.removeFirst() }
        return m
    }
}

/// Turns the clips visible at one instant into GPU draw descriptions.
struct FramePlanner {
    let store: RenderStore.State
    let size: SIMD2<Int>
    let time: Double
    let segmenter: PersonSegmenter

    private var W: Double { Double(size.x) }
    private var H: Double { Double(size.y) }

    func plan(_ layers: [RenderLayer], frame: (CMPersistentTrackID) -> CVPixelBuffer?) -> FramePlan {
        var draws: [LayerDraw] = []
        for l in layers {
            guard let clip = store.clips[l.clipID], time >= l.span.start - 1e-6, time < l.span.end - 1e-6 || l.span.length < 1e-6 else { continue }
            draws += draw(l, clip, frame)
        }
        return FramePlan(canvas: size, background: store.settings.background.simd, layers: draws)
    }

    private func draw(_ l: RenderLayer, _ clip: Clip, _ frame: (CMPersistentTrackID) -> CVPixelBuffer?) -> [LayerDraw] {
        let local = (time - clip.start).clamped(0, clip.duration)
        func v(_ p: AnimProperty, _ base: Double) -> Double { clip.keyframes.isEmpty ? base : clip.value(p, at: local, base: base) }

        var t = clip.transform
        t.x = v(.x, t.x); t.y = v(.y, t.y); t.scale = v(.scale, t.scale); t.rotation = v(.rotation, t.rotation)
        var opacity = v(.opacity, clip.opacity)
        if clip.videoFadeIn > 0 { opacity *= (local / clip.videoFadeIn).clamped(0, 1) }
        if clip.videoFadeOut > 0 { opacity *= ((clip.duration - local) / clip.videoFadeOut).clamped(0, 1) }

        var layer = LayerDraw(source: .adjustment)
        layer.u.misc.z = Float(time)
        layer.u.size = SIMD4(Float(W), Float(H), Float(W), Float(H))
        var base = SIMD2(W, H), uv = CGAffineTransform.identity
        var pb: CVPixelBuffer?

        switch clip.content {
        case .media:
            var display = CGSize.zero
            if let id = l.trackID {
                guard let f = frame(id) else { return [] }
                pb = f
                layer.source = .pixelBuffer(f)
                (uv, display) = Self.orientation(l.naturalSize, l.preferred)
            } else if let key = l.imageKey, let url = store.images[key], let img = MediaStore.shared.image(url) {
                layer.source = .texture(img.texture)
                display = CGSize(width: img.width, height: img.height)
            } else { return [] }
            guard display.width > 0, display.height > 0 else { return [] }
            let sx = W / display.width, sy = H / display.height
            switch t.fit {
            case .fit: let k = min(sx, sy); base = SIMD2(display.width * k, display.height * k)
            case .fill: let k = max(sx, sy); base = SIMD2(display.width * k, display.height * k)
            case .stretch: base = SIMD2(W, H)
            }
            let minify = display.width / max(1, base.x * t.scale)
            if case .pixelBuffer = layer.source { layer.supersample = minify > 1.6 }
        case .text(let content):
            guard let r = text(content, clip, local, &t, &opacity) else { return [] }
            layer.source = .texture(r.texture)
            base = SIMD2(r.width, r.height)
        case .solid(let s):
            layer.source = .solid
            layer.u.solidA = s.color.simd
            layer.u.solidB = (s.color2 ?? s.color).simd
            let a = s.angle * .pi / 180
            layer.u.solidDir = SIMD4(Float(cos(a)), Float(sin(a)), 0, 0)
        case .adjustment:
            layer.source = .adjustment
        }

        // Transitions combine CPU-side motion with shader-side masking.
        var blur = v(.blur, clip.effects.blur) * 0.05 * H
        var push = SIMD2<Double>(0, 0)
        let covers = clip.assetID != nil && t.scale >= 0.999 && clip.blend == .normal
        for (tr, incoming) in [(l.transitionIn, true), (l.transitionOut, false)] {
            guard let tr, time >= tr.span.start, time < tr.span.end else { continue }
            let p = ((time - tr.span.start) / max(1e-6, tr.span.length)).clamped(0, 1), e = Easing.easeInOut.apply(p)
            layer.trans = true
            layer.u.trans = SIMD4(tr.kind.index, Float(p), incoming ? 2 : 1, 0)
            switch tr.kind {
            case .crossfade: opacity *= incoming ? p : (covers ? 1 : 1 - p)
            case .slideLeft: push.x = incoming ? 1 - e : -e
            case .slideRight: push.x = incoming ? e - 1 : e
            case .slideUp: push.y = incoming ? 1 - e : -e
            case .slideDown: push.y = incoming ? e - 1 : e
            case .whipPan:
                push.x = incoming ? 1 - e : -e
                layer.u.mblur = SIMD4(Float(sin(p * .pi) * 0.22), 0, 0, 0)
            case .zoom:
                if incoming { opacity *= ((p - 0.3) / 0.5).clamped(0, 1); t.scale *= 0.72 + 0.28 * Easing.easeOut.apply(p) } else { t.scale *= 1 + 0.6 * Easing.easeIn.apply(p) }
            case .blur:
                blur += sin(p * .pi) * 0.035 * H
                opacity *= incoming ? ((p - 0.25) / 0.5).clamped(0, 1) : 1
            case .glitch: layer.fx = true
            default: break
            }
        }
        guard opacity > 0.0005 else { return [] }

        // Geometry: unit square -> cropped, scaled, rotated layer -> clip space.
        let c = clip.crop
        let full = base * t.scale
        let cw = max(0.001, 1 - c.left - c.right), ch = max(0.001, 1 - c.top - c.bottom)
        let w = max(0.5, full.x * cw), h = max(0.5, full.y * ch)
        let a = t.rotation * .pi / 180, cosA = cos(a), sinA = sin(a)
        let ox = (c.left - c.right) / 2 * full.x, oy = (c.top - c.bottom) / 2 * full.y
        let cx = W / 2 + (t.x + push.x) * W + ox * cosA - oy * sinA, cy = H / 2 + (t.y + push.y) * H + ox * sinA + oy * cosA
        // px = cx + (u-0.5)*w*cos - (v-0.5)*h*sin ; py = cy + (u-0.5)*w*sin + (v-0.5)*h*cos
        let ax = w * cosA, bx = -h * sinA, ay = w * sinA, by = h * cosA
        layer.u.pos0 = SIMD4(Float(ax * 2 / W), Float(bx * 2 / W), Float((cx - ax / 2 - bx / 2) * 2 / W - 1), 0)
        layer.u.pos1 = SIMD4(Float(-ay * 2 / H), Float(-by * 2 / H), Float(1 - (cy - ay / 2 - by / 2) * 2 / H), 0)
        layer.u.size = SIMD4(Float(w), Float(h), Float(W), Float(H))

        var m = CGAffineTransform(a: cw, b: 0, c: 0, d: ch, tx: c.left, ty: c.top)
        if t.flipH { m = m.concatenating(CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: 1, ty: 0)) }
        if t.flipV { m = m.concatenating(CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: 1)) }
        m = m.concatenating(uv)
        layer.u.uv0 = SIMD4(Float(m.a), Float(m.c), Float(m.tx), 0)
        layer.u.uv1 = SIMD4(Float(m.b), Float(m.d), Float(m.ty), 0)

        layer.u.misc.x = Float(opacity)
        layer.u.misc.y = clip.blend.index
        layer.blend = clip.blend != .normal
        layer.blurSigma = Float(blur)
        grade(&layer, clip, v)
        effects(&layer, clip, w, h, rotated: abs(sinA) > 1e-4, pb)

        var out: [LayerDraw] = []
        if t.blurFill, clip.assetID != nil, base.x < W * 0.995 || base.y < H * 0.995 { out.append(backdrop(layer, uv, base, opacity)) }
        out.append(layer)
        return out
    }

    /// Blurred, canvas-filling copy of the clip that sits behind a letterboxed picture.
    private func backdrop(_ layer: LayerDraw, _ uv: CGAffineTransform, _ base: SIMD2<Double>, _ opacity: Double) -> LayerDraw {
        var b = layer
        let k = max(W / base.x, H / base.y), cw = W / (base.x * k), ch = H / (base.y * k)
        let m = CGAffineTransform(a: cw, b: 0, c: 0, d: ch, tx: (1 - cw) / 2, ty: (1 - ch) / 2).concatenating(uv)
        b.u.uv0 = SIMD4(Float(m.a), Float(m.c), Float(m.tx), 0); b.u.uv1 = SIMD4(Float(m.b), Float(m.d), Float(m.ty), 0)
        b.u.pos0 = SIMD4(2, 0, -1, 0); b.u.pos1 = SIMD4(0, -2, 1, 0)
        b.u.size = SIMD4(Float(W), Float(H), Float(W), Float(H))
        b.u.mask = .zero; b.mask = false; b.fx = false; b.key = false; b.matte = nil; b.aux = 0; b.trans = false; b.blend = false; b.supersample = false
        b.blurSigma = Float(H * 0.035)
        b.u.misc.x = Float(opacity)
        b.grade = true
        b.u.g0.x *= 0.45
        return b
    }

    private func grade(_ layer: inout LayerDraw, _ clip: Clip, _ v: (AnimProperty, Double) -> Double) {
        var g = clip.grade
        g.exposure = v(.exposure, g.exposure); g.contrast = v(.contrast, g.contrast)
        g.saturation = v(.saturation, g.saturation); g.temperature = v(.temperature, g.temperature)
        layer.lut = g.lutPath.flatMap { MediaStore.shared.lut($0) }
        if let lut = layer.lut { layer.u.g3.z = Float(g.lutIntensity); layer.u.g3.w = Float(lut.width) }
        if g.hasCurves { layer.curves = MediaStore.shared.curve(g) }
        var plain = g
        plain.lutPath = nil; plain.lutIntensity = 1; plain.curve = []; plain.curveR = []; plain.curveG = []; plain.curveB = []
        guard !plain.isIdentity else { return }
        layer.grade = true
        layer.u.g0 = SIMD4(Float(exp2(g.exposure)), Float(g.contrast), Float(1 + g.saturation), Float(g.vibrance))
        // Equal-luminance white balance: warming trades blue for red without brightening the picture.
        let r = exp2(g.temperature * 0.55 + g.tint * 0.18), b = exp2(-g.temperature * 0.55 + g.tint * 0.18), gr = exp2(-g.tint * 0.35)
        let lum = 0.2126 * r + 0.7152 * gr + 0.0722 * b
        layer.u.g1 = SIMD4(Float(r / lum), Float(gr / lum), Float(b / lum), Float(g.fade))
        layer.u.g2 = SIMD4(Float(g.highlights), Float(g.shadows), Float(g.whites), Float(g.blacks))
        let h = g.hue * .pi / 180
        layer.u.g3.x = Float(cos(h)); layer.u.g3.y = Float(sin(h))
        layer.u.lift = SIMD4(Float(g.lift.r - 0.5), Float(g.lift.g - 0.5), Float(g.lift.b - 0.5), 0) * 0.8
        func inv(_ x: Double) -> Float { Float(exp2(-(x - 0.5) * 3)) }
        layer.u.gamma = SIMD4(inv(g.gamma.r), inv(g.gamma.g), inv(g.gamma.b), 0)
        func amp(_ x: Double) -> Float { Float(exp2((x - 0.5) * 2)) }
        layer.u.gain = SIMD4(amp(g.gain.r), amp(g.gain.g), amp(g.gain.b), 0)
    }

    private func effects(_ layer: inout LayerDraw, _ clip: Clip, _ w: Double, _ h: Double, rotated: Bool, _ pb: CVPixelBuffer?) {
        let e = clip.effects
        if e.vignette > 0 || e.grain > 0 || e.pixelate > 0 || e.chromaticAberration > 0 || e.sharpen > 0 || e.glitch > 0 { layer.fx = true }
        layer.u.fx0 = SIMD4(Float(e.vignette), Float(e.grain), Float(e.pixelate > 0 ? max(2, e.pixelate * 0.09 * H) : 0), Float(e.chromaticAberration))
        layer.u.fx1 = SIMD4(Float(e.sharpen), Float(e.glitch), Float(e.glow * 1.4), 0)
        if e.glow > 0, clip.assetID != nil { layer.aux = 2; layer.auxSigma = Float(H * 0.022) }
        if let k = e.chromaKey {
            layer.key = true
            let y = 0.2126 * k.color.r + 0.7152 * k.color.g + 0.0722 * k.color.b
            layer.u.key0 = SIMD4(Float((k.color.b - y) / 1.8556), Float((k.color.r - y) / 1.5748), Float(k.tolerance), Float(k.softness))
            layer.u.key1 = SIMD4(Float(k.spill), 0, 0, 0)
        }
        if e.cutout != .off, let pb, let m = segmenter.matte(pb, accurate: store.highQuality) {
            layer.matte = m
            if e.cutout == .blurBackground { layer.aux = 1; layer.auxSigma = Float(H * 0.018) }
        }
        if e.cornerRadius > 0 || e.borderWidth > 0 || e.shadow > 0 || rotated {
            layer.mask = true
            let pad = e.shadow > 0 ? H * 0.045 * (0.4 + e.shadow) : 1
            layer.u.mask = SIMD4(Float(e.cornerRadius * min(w, h) / 2), Float(e.borderWidth * H / 20), Float(e.shadow), Float(pad))
            layer.u.border = e.borderColor.simd
        }
    }

    private func text(_ content: TextContent, _ clip: Clip, _ local: Double, _ t: inout Transform, _ opacity: inout Double) -> TextRenderer.Rendered? {
        let k = H / 1080, d = min(content.animationDuration, clip.duration / 2)
        var visible = -1
        func animate(_ a: TextAnimation, _ p: Double, entering: Bool) {
            let e = Easing.easeOut.apply(p), off = 1 - e
            switch a {
            case .none: break
            case .fade: opacity *= p
            case .slideUp: t.y += off * 0.09 * (entering ? 1 : -1); opacity *= e
            case .slideDown: t.y -= off * 0.09 * (entering ? 1 : -1); opacity *= e
            case .slideLeft: t.x += off * 0.12 * (entering ? 1 : -1); opacity *= e
            case .slideRight: t.x -= off * 0.12 * (entering ? 1 : -1); opacity *= e
            case .pop:
                // Captions change every second or so, so they pop far more gently than titles. They stay solid:
                // fading each one in would blink the strip off for a frame at every change.
                let s = 1.70158, u = p - 1, from = content.isCaption ? 0.93 : 0.6
                t.scale *= from + (1 - from) * (1 + (s + 1) * u * u * u + s * u * u)
                if !content.isCaption { opacity *= (p * 3).clamped(0, 1) }
            case .zoomIn: t.scale *= 1 + off * 0.35; opacity *= p
            case .typewriter: visible = Int((p * Double(content.text.count)).rounded(.down))
            }
        }
        if content.animateIn != .none, d > 0, local < d { animate(content.animateIn, local / d, entering: true) }
        if content.animateOut != .none, d > 0, clip.duration - local < d { animate(content.animateOut, (clip.duration - local) / d, entering: false) }
        let active = content.words.lastIndex { $0.start <= local + 1e-4 } ?? -1
        // Rasterise at the final on-screen size so scaled-up text stays sharp, then draw it at its logical size.
        let peak = max(clip.transform.scale, clip.keyframes["scale"]?.map(\.value).max() ?? 0).clamped(0.25, 6)
        guard let r = TextRenderer.shared.render(content, scale: k * peak, canvasWidth: W * peak, activeWord: active, visibleCharacters: visible) else { return nil }
        return TextRenderer.Rendered(texture: r.texture, width: r.width / peak, height: r.height / peak)
    }

    /// Maps upright display coordinates back to the stored frame, honouring the rotation phones record.
    static func orientation(_ natural: CGSize, _ preferred: CGAffineTransform) -> (CGAffineTransform, CGSize) {
        let r = CGRect(origin: .zero, size: natural).applying(preferred)
        guard natural.width > 0, natural.height > 0 else { return (.identity, .zero) }
        let toSource = CGAffineTransform(scaleX: r.width, y: r.height)
            .concatenating(CGAffineTransform(translationX: r.minX, y: r.minY))
            .concatenating(preferred.inverted())
            .concatenating(CGAffineTransform(scaleX: 1 / natural.width, y: 1 / natural.height))
        return (toSource, r.size)
    }
}
