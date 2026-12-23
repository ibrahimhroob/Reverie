import Foundation
import Metal
import MetalPerformanceShaders
import CoreVideo
import simd

/// Pixels feeding a layer.
enum LayerSource {
    case pixelBuffer(CVPixelBuffer)
    case texture(MTLTexture)
    case solid
    case adjustment
}

struct LayerDraw {
    var u = LayerUniforms()
    var source: LayerSource
    var grade = false, fx = false, key = false, blend = false, trans = false, mask = false, supersample = false
    var lut: MTLTexture?
    var curves: MTLTexture?
    var matte: CVPixelBuffer?
    /// Blur radius (sigma) in canvas pixels applied to the source itself.
    var blurSigma: Float = 0
    /// 1 blurs behind the matte, 2 adds glow. `auxSigma` is in canvas pixels.
    var aux = 0
    var auxSigma: Float = 0
}

struct FramePlan {
    var canvas: SIMD2<Int>
    var background: SIMD4<Float>
    var layers: [LayerDraw]
}

/// Single-pass layer compositor for Apple GPUs.
///
/// All layers are drawn in one render pass whose half-float colour attachment is memoryless. Blending uses
/// framebuffer fetch, and a tile kernel writes the result straight to the IOSurface that the display or the
/// video encoder reads, so a frame makes one trip through memory.
public final class MetalRenderer: @unchecked Sendable {
    public static let shared = MetalRenderer()

    public let device: MTLDevice
    let queue: MTLCommandQueue
    let library: MTLLibrary
    private let textureCache: CVMetalTextureCache
    private let pipelines = Locked<[PipelineKey: MTLRenderPipelineState]>([:])
    private let copyPipelines = Locked<[Int: MTLRenderPipelineState]>([:])
    private let blurs = Locked<[Int: MPSImageGaussianBlur]>([:])
    private let pool = Locked<[MTLTexture]>([])
    private let canvases = Locked<[SIMD2<Int>: MTLTexture]>([:])
    private let resolveRGB: MTLRenderPipelineState
    private let resolveYUV: MTLRenderPipelineState
    private let tile = 32

    struct PipelineKey: Hashable { var src: Int32; var aux: Int32; var flags: UInt16 }

    private init() {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(maxCommandBufferCount: 32) else { fatalError("Reverie needs a Metal GPU") }
        precondition(device.supportsFamily(.apple7), "Reverie needs Apple silicon")
        self.device = device
        self.queue = queue
        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
        textureCache = cache!
        let options = MTLCompileOptions()
        options.mathMode = .fast
        do {
            let library = try device.makeLibrary(source: ShaderSource.msl, options: options)
            self.library = library
            func tilePipeline(_ name: String) throws -> MTLRenderPipelineState {
                let d = MTLTileRenderPipelineDescriptor()
                d.tileFunction = library.makeFunction(name: name)!
                d.colorAttachments[0].pixelFormat = .rgba16Float
                d.threadgroupSizeMatchesTileSize = true
                return try device.makeRenderPipelineState(tileDescriptor: d, options: [], reflection: nil)
            }
            resolveRGB = try tilePipeline("resolveRGB")
            resolveYUV = try tilePipeline("resolveYUV")
        } catch { fatalError("Shader compilation failed: \(error)") }
        // Common variants are compiled up front so the first frame of playback doesn't hitch.
        for src: Int32 in 0...3 { for f: UInt16 in [0, 1, 32] { _ = pipeline(PipelineKey(src: src, aux: 0, flags: f)) } }
    }

    // MARK: Pipelines

    private func constants(src: Int32, aux: Int32, flags: UInt16) -> MTLFunctionConstantValues {
        let v = MTLFunctionConstantValues()
        var s = src, a = aux
        v.setConstantValue(&s, type: .int, index: 0)
        v.setConstantValue(&a, type: .int, index: 9)
        for (bit, index) in [1, 2, 3, 4, 5, 6, 7, 8, 10, 11].enumerated() {
            var on = flags & (1 << UInt16(bit)) != 0
            v.setConstantValue(&on, type: .bool, index: index)
        }
        return v
    }

    private func pipeline(_ key: PipelineKey) -> MTLRenderPipelineState {
        if let p = pipelines.with({ $0[key] }) { return p }
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = library.makeFunction(name: "layerVertex")
        d.fragmentFunction = try! library.makeFunction(name: "layerFragment", constantValues: constants(src: key.src, aux: key.aux, flags: key.flags))
        d.colorAttachments[0].pixelFormat = .rgba16Float
        let p = try! device.makeRenderPipelineState(descriptor: d)
        pipelines.with { $0[key] = p }
        return p
    }

    private func copyPipeline(_ src: Int) -> MTLRenderPipelineState {
        if let p = copyPipelines.with({ $0[src] }) { return p }
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = library.makeFunction(name: "layerVertex")
        d.fragmentFunction = try! library.makeFunction(name: "copyFragment", constantValues: constants(src: Int32(src), aux: 0, flags: 0))
        d.colorAttachments[0].pixelFormat = .rgba16Float
        let p = try! device.makeRenderPipelineState(descriptor: d)
        copyPipelines.with { $0[src] = p }
        return p
    }

    // MARK: Textures

    /// Wraps a pixel-buffer plane as a texture without copying.
    private func wrap(_ pb: CVPixelBuffer, plane: Int, _ format: MTLPixelFormat, usage: MTLTextureUsage, keep: inout [AnyObject]) -> MTLTexture? {
        let planar = CVPixelBufferIsPlanar(pb)
        let w = planar ? CVPixelBufferGetWidthOfPlane(pb, plane) : CVPixelBufferGetWidth(pb)
        let h = planar ? CVPixelBufferGetHeightOfPlane(pb, plane) : CVPixelBufferGetHeight(pb)
        var out: CVMetalTexture?
        let attrs = [kCVMetalTextureUsage: usage.rawValue] as CFDictionary
        CVMetalTextureCacheCreateTextureFromImage(nil, textureCache, pb, attrs, format, w, h, planar ? plane : 0, &out)
        guard let out, let t = CVMetalTextureGetTexture(out) else { return nil }
        keep.append(out)
        return t
    }

    private func borrow(_ w: Int, _ h: Int) -> MTLTexture {
        if let t = pool.with({ p -> MTLTexture? in p.firstIndex { $0.width == w && $0.height == h }.map { p.remove(at: $0) } }) { return t }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: w, height: h, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead, .shaderWrite]
        d.storageMode = .private
        return device.makeTexture(descriptor: d)!
    }
    private func giveBack(_ t: [MTLTexture]) { pool.with { p in p.append(contentsOf: t); if p.count > 24 { p.removeFirst(p.count - 24) } } }

    private func canvasTexture(_ size: SIMD2<Int>) -> MTLTexture {
        canvases.with { c in
            if let t = c[size] { return t }
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: size.x, height: size.y, mipmapped: false)
            d.usage = .renderTarget
            d.storageMode = .memoryless
            // Nothing is ever stored, so frames in flight can share it without the driver serialising them.
            d.hazardTrackingMode = .untracked
            let t = device.makeTexture(descriptor: d)!
            if c.count > 6 { c.removeAll() }
            c[size] = t
            return t
        }
    }

    // MARK: Colour

    static func isTenBit(_ f: OSType) -> Bool {
        f == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange || f == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange || f == kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange
    }

    private static func setYUV(_ u: inout LayerUniforms, _ pb: CVPixelBuffer) {
        let f = CVPixelBufferGetPixelFormatType(pb), ten = isTenBit(f)
        let full = f == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange || f == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        // Plane values arrive as unorm; 10-bit samples sit in the high bits of 16.
        let code: Float = ten ? 65535.0 / 64.0 : 255
        let s: Float = ten ? 4 : 1
        let yOff = full ? 0 : 16 * s, yRange = full ? (ten ? 1023 : 255) : 219 * s, cMid = 128 * s, cRange = full ? (ten ? 1023 : 255) : 224 * s
        let ys = code / yRange, yo = -yOff / yRange, cs = code / cRange, co = -cMid / cRange
        let matrix = CVBufferCopyAttachment(pb, kCVImageBufferYCbCrMatrixKey, nil) as? String
        var rv: Float = 1.5748, gu: Float = -0.18732, gv: Float = -0.46812, bu: Float = 1.8556
        if matrix == kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String { (rv, gu, gv, bu) = (1.402, -0.344136, -0.714136, 1.772) }
        else if matrix == kCVImageBufferYCbCrMatrix_ITU_R_2020 as String { (rv, gu, gv, bu) = (1.4746, -0.16455, -0.57135, 1.8814) }
        u.yuvR = SIMD4(ys, 0, rv * cs, yo + rv * co)
        u.yuvG = SIMD4(ys, gu * cs, gv * cs, yo + (gu + gv) * co)
        u.yuvB = SIMD4(ys, bu * cs, 0, yo + bu * co)
    }

    // MARK: Render

    private struct Bound { var src: Int32; var t0: MTLTexture?; var t1: MTLTexture? }

    private func bind(_ layer: inout LayerDraw, keep: inout [AnyObject]) -> Bound? {
        switch layer.source {
        case .solid: return Bound(src: 2)
        case .adjustment: return Bound(src: 3)
        case .texture(let t): return Bound(src: 1, t0: t)
        case .pixelBuffer(let pb):
            keep.append(pb)
            guard CVPixelBufferIsPlanar(pb) else {
                return wrap(pb, plane: 0, .bgra8Unorm, usage: .shaderRead, keep: &keep).map { Bound(src: 1, t0: $0) }
            }
            let ten = Self.isTenBit(CVPixelBufferGetPixelFormatType(pb))
            guard let y = wrap(pb, plane: 0, ten ? .r16Unorm : .r8Unorm, usage: .shaderRead, keep: &keep),
                  let c = wrap(pb, plane: 1, ten ? .rg16Unorm : .rg8Unorm, usage: .shaderRead, keep: &keep) else { return nil }
            Self.setYUV(&layer.u, pb)
            return Bound(src: 0, t0: y, t1: c)
        }
    }

    /// Renders the source, upright and cropped, into a small texture and blurs it. Large radii use a smaller
    /// texture so cost stays roughly constant.
    private func blurred(_ layer: LayerDraw, _ b: Bound, sigma: Float, _ cb: MTLCommandBuffer, borrowed: inout [MTLTexture]) -> MTLTexture {
        let reduce = max(1, sigma / 8)
        let w = max(8, (Int(layer.u.size.x / reduce) + 7) / 8 * 8).clamped(8, 4096), h = max(8, (Int(layer.u.size.y / reduce) + 7) / 8 * 8).clamped(8, 4096)
        let a = borrow(w, h), out = borrow(w, h)
        borrowed += [a, out]
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = a
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        let e = cb.makeRenderCommandEncoder(descriptor: pass)!
        var u = layer.u
        u.pos0 = SIMD4(2, 0, -1, 0); u.pos1 = SIMD4(0, -2, 1, 0); u.mask = .zero
        e.setRenderPipelineState(copyPipeline(Int(b.src)))
        e.setVertexBytes(&u, length: MemoryLayout<LayerUniforms>.stride, index: 0)
        e.setFragmentBytes(&u, length: MemoryLayout<LayerUniforms>.stride, index: 0)
        e.setFragmentTexture(b.t0, index: 0)
        e.setFragmentTexture(b.t1, index: 1)
        e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        e.endEncoding()
        let key = max(1, Int((sigma / reduce * 8).rounded()))
        let blur = blurs.with { c -> MPSImageGaussianBlur in
            if let k = c[key] { return k }
            let k = MPSImageGaussianBlur(device: device, sigma: Float(key) / 8)
            k.edgeMode = .clamp
            c[key] = k
            return k
        }
        blur.encode(commandBuffer: cb, sourceTexture: a, destinationTexture: out)
        return out
    }

    func render(_ plan: FramePlan, to output: CVPixelBuffer, completion: @escaping @Sendable (Error?) -> Void) {
        guard let cb = queue.makeCommandBuffer() else { return completion(ReverieError("GPU command buffer unavailable")) }
        var keep: [AnyObject] = [output], borrowed: [MTLTexture] = []

        struct Ready { var layer: LayerDraw; var bound: Bound; var aux: MTLTexture?; var matte: MTLTexture? }
        var ready: [Ready] = []
        for var layer in plan.layers {
            guard var b = bind(&layer, keep: &keep) else { continue }
            var aux: MTLTexture?
            let sampled = b.src == 0 || b.src == 1
            if layer.aux != 0, sampled { aux = blurred(layer, b, sigma: max(0.5, layer.auxSigma), cb, borrowed: &borrowed) }
            if layer.blurSigma > 0.3, sampled {
                b = Bound(src: 1, t0: blurred(layer, b, sigma: layer.blurSigma, cb, borrowed: &borrowed))
                layer.u.uv0 = SIMD4(1, 0, 0, 0); layer.u.uv1 = SIMD4(0, 1, 0, 0)
                layer.supersample = false
            }
            var matte: MTLTexture?
            if let m = layer.matte { matte = wrap(m, plane: 0, .r8Unorm, usage: .shaderRead, keep: &keep); keep.append(m) }
            for case let t? in [b.t0, b.t1, layer.lut, layer.curves, matte, aux] { keep.append(t) }
            ready.append(Ready(layer: layer, bound: b, aux: aux, matte: matte))
        }

        let canvas = canvasTexture(plan.canvas)
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = canvas
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .dontCare
        pass.colorAttachments[0].clearColor = MTLClearColor(red: Double(plan.background.x), green: Double(plan.background.y), blue: Double(plan.background.z), alpha: 1)
        pass.tileWidth = tile
        pass.tileHeight = tile
        guard let e = cb.makeRenderCommandEncoder(descriptor: pass) else { return completion(ReverieError("GPU encoder unavailable")) }

        for var r in ready {
            let l = r.layer
            var flags: UInt16 = 0
            for (bit, on) in [l.grade, l.fx, l.key, l.lut != nil, l.blend, l.trans, l.mask, r.matte != nil, l.curves != nil, l.supersample].enumerated() where on { flags |= 1 << UInt16(bit) }
            e.setRenderPipelineState(pipeline(PipelineKey(src: r.bound.src, aux: r.aux == nil ? 0 : Int32(l.aux), flags: flags)))
            e.setVertexBytes(&r.layer.u, length: MemoryLayout<LayerUniforms>.stride, index: 0)
            e.setFragmentBytes(&r.layer.u, length: MemoryLayout<LayerUniforms>.stride, index: 0)
            for (i, t) in [r.bound.t0, r.bound.t1, l.lut, l.curves, r.matte, r.aux].enumerated() { if let t { e.setFragmentTexture(t, index: i) } }
            e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }

        let format = CVPixelBufferGetPixelFormatType(output)
        var ru = ResolveUniforms()
        ru.size = SIMD4(Float(plan.canvas.x), Float(plan.canvas.y), 0, 0)
        if format == kCVPixelFormatType_32BGRA {
            guard let t = wrap(output, plane: 0, .bgra8Unorm, usage: .shaderWrite, keep: &keep) else { e.endEncoding(); return completion(ReverieError("Output surface can't be written")) }
            ru.dither.x = 1 / 255
            e.setRenderPipelineState(resolveRGB)
            e.setTileTexture(t, index: 0)
        } else {
            let ten = Self.isTenBit(format)
            guard let y = wrap(output, plane: 0, ten ? .r16Unorm : .r8Unorm, usage: .shaderWrite, keep: &keep),
                  let c = wrap(output, plane: 1, ten ? .rg16Unorm : .rg8Unorm, usage: .shaderWrite, keep: &keep) else { e.endEncoding(); return completion(ReverieError("Output surface can't be written")) }
            let k: Float = ten ? 64.0 / 65535.0 : 1.0 / 255.0, s: Float = ten ? 4 : 1
            ru.luma = SIMD4(16 * s * k, 219 * s * k, 128 * s * k, 224 * s * k)
            ru.dither.x = k
            e.setRenderPipelineState(resolveYUV)
            e.setTileTexture(y, index: 0)
            e.setTileTexture(c, index: 1)
        }
        e.setTileBytes(&ru, length: MemoryLayout<ResolveUniforms>.stride, index: 0)
        e.dispatchThreadsPerTile(MTLSize(width: tile, height: tile, depth: 1))
        e.endEncoding()

        keep.append(canvas)
        let retained = Retained(keep: keep, borrowed: borrowed)
        cb.addCompletedHandler { [weak self] cb in
            withExtendedLifetime(retained) { self?.giveBack(retained.borrowed) }
            completion(cb.error)
        }
        cb.commit()
    }

    private final class Retained: @unchecked Sendable {
        let keep: [AnyObject], borrowed: [MTLTexture]
        init(keep: [AnyObject], borrowed: [MTLTexture]) { self.keep = keep; self.borrowed = borrowed }
    }

    // MARK: Uploads

    func makeTexture(bgra data: UnsafeRawPointer, width: Int, height: Int, bytesPerRow: Int, mipmapped: Bool) -> MTLTexture? {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: mipmapped)
        d.usage = .shaderRead
        d.storageMode = .shared
        guard let t = device.makeTexture(descriptor: d) else { return nil }
        t.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: data, bytesPerRow: bytesPerRow)
        if mipmapped, t.mipmapLevelCount > 1, let cb = queue.makeCommandBuffer(), let e = cb.makeBlitCommandEncoder() {
            e.generateMipmaps(for: t); e.endEncoding(); cb.commit(); cb.waitUntilCompleted()
        }
        return t
    }

    func makeCurves(_ g: ColorGrade) -> MTLTexture? {
        func table(_ pts: [CurvePoint]) -> [Float] { CurveMath.table(pts) }
        let m = table(g.curve), r = table(g.curveR), gr = table(g.curveG), b = table(g.curveB)
        var data = [Float16](repeating: 1, count: 256 * 4)
        for i in 0..<256 {
            data[i * 4] = Float16(m[Int((r[i] * 255).rounded())])
            data[i * 4 + 1] = Float16(m[Int((gr[i] * 255).rounded())])
            data[i * 4 + 2] = Float16(m[Int((b[i] * 255).rounded())])
        }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 256, height: 1, mipmapped: false)
        d.usage = .shaderRead; d.storageMode = .shared
        let t = device.makeTexture(descriptor: d)
        t?.replace(region: MTLRegionMake2D(0, 0, 256, 1), mipmapLevel: 0, withBytes: data, bytesPerRow: 256 * 8)
        return t
    }

    func makeLUT(_ cube: CubeLUT) -> MTLTexture? {
        let d = MTLTextureDescriptor()
        d.textureType = .type3D; d.pixelFormat = .rgba16Float
        d.width = cube.size; d.height = cube.size; d.depth = cube.size
        d.usage = .shaderRead; d.storageMode = .shared
        let t = device.makeTexture(descriptor: d)
        t?.replace(region: MTLRegionMake3D(0, 0, 0, cube.size, cube.size, cube.size), mipmapLevel: 0, slice: 0, withBytes: cube.data,
                   bytesPerRow: cube.size * 8, bytesPerImage: cube.size * cube.size * 8)
        return t
    }
}

public enum CurveMath {
    /// Monotone cubic interpolation, so curves never overshoot between points.
    public static func table(_ points: [CurvePoint]) -> [Float] {
        let p = points.sorted { $0.x < $1.x }
        guard p.count >= 2 else { return (0..<256).map { Float($0) / 255 } }
        let n = p.count
        var d = [Double](repeating: 0, count: n - 1), m = [Double](repeating: 0, count: n)
        for i in 0..<(n - 1) { d[i] = (p[i + 1].y - p[i].y) / max(1e-6, p[i + 1].x - p[i].x) }
        m[0] = d[0]; m[n - 1] = d[n - 2]
        for i in 1..<max(1, n - 1) { m[i] = d[i - 1] * d[i] <= 0 ? 0 : (d[i - 1] + d[i]) / 2 }
        for i in 0..<(n - 1) where d[i] != 0 {
            let a = m[i] / d[i], b = m[i + 1] / d[i], s = a * a + b * b
            if s > 9 { let t = 3 / s.squareRoot(); m[i] = t * a * d[i]; m[i + 1] = t * b * d[i] }
        }
        return (0..<256).map { i in
            let x = Double(i) / 255
            if x <= p[0].x { return Float(p[0].y.clamped(0, 1)) }
            if x >= p[n - 1].x { return Float(p[n - 1].y.clamped(0, 1)) }
            let k = (0..<(n - 1)).last { p[$0].x <= x }!
            let h = p[k + 1].x - p[k].x, t = (x - p[k].x) / h, t2 = t * t, t3 = t2 * t
            let y = (2 * t3 - 3 * t2 + 1) * p[k].y + (t3 - 2 * t2 + t) * h * m[k] + (-2 * t3 + 3 * t2) * p[k + 1].y + (t3 - t2) * h * m[k + 1]
            return Float(y.clamped(0, 1))
        }
    }
}

/// Parser for Adobe / Resolve `.cube` 3D LUT files.
public struct CubeLUT {
    public let size: Int
    public let data: [Float16]
    public init(url: URL) throws {
        let text = try String(contentsOf: url, encoding: .utf8)
        var size = 0, values: [Float] = [], lo: [Float] = [0, 0, 0], hi: [Float] = [1, 1, 1]
        for raw in text.split(whereSeparator: \.isNewline) {
            let parts = raw.split(separator: " ", omittingEmptySubsequences: true)
            guard let head = parts.first, !head.hasPrefix("#") else { continue }
            switch head {
            case "LUT_3D_SIZE": size = parts.count > 1 ? Int(parts[1]) ?? 0 : 0
            case "LUT_1D_SIZE": throw ReverieError("1D LUTs aren't supported; use a 3D .cube file")
            case "DOMAIN_MIN": lo = parts.dropFirst().compactMap { Float($0) }
            case "DOMAIN_MAX": hi = parts.dropFirst().compactMap { Float($0) }
            default:
                let v = parts.compactMap { Float($0) }
                if v.count == 3 { values += [v[0], v[1], v[2], 1] }
            }
        }
        guard (2...129).contains(size), values.count == size * size * size * 4 else { throw ReverieError("'\(url.lastPathComponent)' isn't a valid 3D .cube LUT") }
        guard lo == [0, 0, 0], hi == [1, 1, 1] else { throw ReverieError("Only LUTs with a 0–1 domain are supported") }
        self.size = size
        data = values.map { Float16($0) }
    }
}
