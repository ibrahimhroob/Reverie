import Foundation
import AVFoundation
import Vision
import Accelerate

public enum VideoAnalysis {
    /// Decodes a range at reduced size; the media engine does the scaling.
    static func frames(_ url: URL, _ range: TimeSpan?, width: Int, format: OSType = kCVPixelFormatType_32BGRA, every: Double = 0, _ body: (CVPixelBuffer, Double) throws -> Void) async throws {
        let src = try await MediaStore.shared.source(url)
        guard let v = src.video else { throw ReverieError("'\(url.lastPathComponent)' has no video") }
        let reader = try AVAssetReader(asset: src.asset), h = Int((Double(width) * src.naturalSize.height / src.naturalSize.width / 2).rounded()) * 2
        let out = AVAssetReaderTrackOutput(track: v, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: format, kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: h, kCVPixelBufferIOSurfacePropertiesKey as String: [String: String]()])
        out.alwaysCopiesSampleData = false
        reader.add(out)
        if let range { reader.timeRange = CMTimeRange(start: TimelineBuilder.time(range.start), end: TimelineBuilder.time(range.end)) }
        guard reader.startReading() else { throw reader.error ?? ReverieError("Couldn't read video") }
        var next = -1.0
        while let sb = out.copyNextSampleBuffer() {
            try Task.checkCancellation()
            let t = sb.presentationTimeStamp.seconds
            guard let pb = sb.imageBuffer, t >= next - 1e-4 else { continue }
            if every > 0 { next = t + every }
            try autoreleasepool { try body(pb, t) }
        }
    }

    /// Shot changes, found from jumps in the colour histogram that stand out from their neighbours.
    public static func scenes(_ url: URL, sensitivity: Double = 0.5) async throws -> [Double] {
        var last: [Float] = [], diffs: [(Double, Float)] = []
        try await frames(url, nil, width: 160) { pb, t in
            CVPixelBufferLockBaseAddress(pb, .readOnly); defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
            let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb), bpr = CVPixelBufferGetBytesPerRow(pb), p = CVPixelBufferGetBaseAddress(pb)!.assumingMemoryBound(to: UInt8.self)
            // A 4x4 grid of 32-bin histograms notices layout changes as well as colour changes.
            var hist = [Float](repeating: 0, count: 16 * 32)
            for y in 0..<h { for x in 0..<w {
                let q = p + y * bpr + x * 4, cell = (y * 4 / h) * 4 + x * 4 / w
                // Each pixel is shared between neighbouring bins, so noise on a bin edge doesn't look like a cut.
                func add(_ base: Int, _ v: Float) { let b = min(14, Int(v)), f = min(1, v - Float(b)); hist[base + b] += 1 - f; hist[base + b + 1] += f }
                add(cell * 32, Float(Int(q[0]) + Int(q[1]) * 6 + Int(q[2]) * 3) / 170)
                add(cell * 32 + 16, Float(abs(Int(q[2]) - Int(q[0]))) / 17)
            } }
            if !last.isEmpty { diffs.append((t, vDSP.sum(vDSP.absolute(vDSP.subtract(hist, last))) / Float(w * h * 4))) }
            last = hist
        }
        let bar = Float(0.42 - 0.3 * sensitivity.clamped(0, 1))
        var out: [Double] = []
        for i in diffs.indices {
            let lo = max(0, i - 8), hi = min(diffs.count, i + 9)
            let around = (diffs[lo..<i].map(\.1) + diffs[min(i + 1, hi)..<hi].map(\.1)).sorted(), typical = around.isEmpty ? 0 : around[around.count / 2]
            if diffs[i].1 > bar, diffs[i].1 > typical * 3 + 0.05, diffs[i].0 - (out.last ?? -1) > 0.3 { out.append(diffs[i].0) }
        }
        return out
    }

    /// Follows the main subject (faces, then people, then whatever draws attention) and returns its horizontal
    /// and vertical centre over time, normalised, with y down.
    public static func subjectPath(_ url: URL, _ range: TimeSpan, every: Double = 0.25) async throws -> [(time: Double, x: Double, y: Double)] {
        var raw: [(Double, Double, Double)] = []
        let src = try await MediaStore.shared.source(url)
        let (toSource, _) = FramePlanner.orientation(src.naturalSize, src.transform)
        try await frames(url, range, width: 640, every: every) { pb, t in
            let faces = VNDetectFaceRectanglesRequest(), people = VNDetectHumanRectanglesRequest(), attention = VNGenerateAttentionBasedSaliencyImageRequest()
            people.upperBodyOnly = false
            let h = VNImageRequestHandler(cvPixelBuffer: pb)
            try h.perform([faces, people])
            var box = faces.results?.max { $0.boundingBox.width < $1.boundingBox.width }?.boundingBox ?? people.results?.max { $0.boundingBox.width * $0.boundingBox.height < $1.boundingBox.width * $1.boundingBox.height }?.boundingBox
            if box == nil {
                try h.perform([attention])
                box = attention.results?.first?.salientObjects?.max { $0.confidence < $1.confidence }?.boundingBox
            }
            guard let b = box else { return }
            let p = CGPoint(x: b.midX, y: 1 - b.midY).applying(toSource.inverted())
            raw.append((t, p.x.clamped(0, 1), p.y.clamped(0, 1)))
        }
        // Median removes single-frame misdetections, then a wide average gives a camera-operator feel.
        func smooth(_ v: [Double]) -> [Double] {
            let med = v.indices.map { i in let s = v[max(0, i - 2)...min(v.count - 1, i + 2)].sorted(); return s[s.count / 2] }
            return med.indices.map { i in let s = med[max(0, i - 4)...min(med.count - 1, i + 4)]; return s.reduce(0, +) / Double(s.count) }
        }
        let xs = smooth(raw.map(\.1)), ys = smooth(raw.map(\.2))
        return raw.indices.map { (raw[$0].0, xs[$0], ys[$0]) }
    }

    /// Per-frame corrections that cancel handheld shake while keeping intentional camera moves.
    public static func stabilise(_ url: URL, _ range: TimeSpan, strength: Double = 1) async throws -> (path: [(time: Double, x: Double, y: Double)], zoom: Double) {
        var previous: CVPixelBuffer?, times: [Double] = [], px: [Double] = [], py: [Double] = [], x = 0.0, y = 0.0
        try await frames(url, range, width: 480, format: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) { pb, t in
            if let prev = previous {
                let r = VNTranslationalImageRegistrationRequest(targetedCVPixelBuffer: pb)
                try VNImageRequestHandler(cvPixelBuffer: prev).perform([r])
                if let a = r.results?.first?.alignmentTransform {
                    let dx = a.tx / Double(CVPixelBufferGetWidth(pb)), dy = a.ty / Double(CVPixelBufferGetHeight(pb))
                    if abs(dx) < 0.15, abs(dy) < 0.15 { x += dx; y += dy }
                }
            }
            previous = pb
            times.append(t); px.append(x); py.append(y)
        }
        guard times.count > 3 else { throw ReverieError("The clip is too short to stabilise") }
        let radius = 18
        func smooth(_ v: [Double]) -> [Double] { v.indices.map { i in
            var s = 0.0, w = 0.0
            for j in max(0, i - radius)...min(v.count - 1, i + radius) { let k = exp(-pow(Double(j - i) / Double(radius) * 2, 2) / 2); s += v[j] * k; w += k }
            return s / w
        } }
        let sx = smooth(px), sy = smooth(py)
        var dx = zip(px, sx).map { ($0 - $1) * strength }, dy = zip(py, sy).map { -($0 - $1) * strength }
        let limit = 0.06
        dx = dx.map { $0.clamped(-limit, limit) }; dy = dy.map { $0.clamped(-limit, limit) }
        let worst = max(dx.map(abs).max() ?? 0, dy.map(abs).max() ?? 0)
        return (times.indices.map { (times[$0], dx[$0], dy[$0]) }, 1 + worst * 2 + 0.005)
    }
}

/// Filmstrip thumbnails for the timeline and media bin.
public final class Thumbnails: @unchecked Sendable {
    public static let shared = Thumbnails()
    private let cache = NSCache<NSString, CGImage>()
    private let pending = Locked<Set<String>>([])
    private let generators = Locked<[String: AVAssetImageGenerator]>([:])
    init() { cache.countLimit = 6000; cache.totalCostLimit = 400 << 20 }

    /// Returns a cached thumbnail, or nil after queueing it; `ready` runs on the main queue when it arrives.
    public func image(_ asset: MediaAsset, at t: Double, ready: @escaping @Sendable () -> Void) -> CGImage? {
        let bucket = asset.kind == .image ? 0 : (t * 2).rounded() / 2, key = "\(asset.path)@\(bucket)"
        if let c = cache.object(forKey: key as NSString) { return c }
        guard pending.with({ $0.insert(key).inserted }) else { return nil }
        Task.detached(priority: .utility) { [self] in
            var img: CGImage?
            if asset.kind == .image { img = MediaStore.cgImage(asset.url, maxPixel: 240) }
            else if asset.kind == .video {
                let g = generators.with { d -> AVAssetImageGenerator in
                    if let g = d[asset.path] { return g }
                    let g = AVAssetImageGenerator(asset: AVURLAsset(url: asset.url))
                    g.appliesPreferredTrackTransform = true
                    g.maximumSize = CGSize(width: 240, height: 240)
                    // Nearest keyframe is close enough for a filmstrip and much cheaper to decode.
                    g.requestedTimeToleranceBefore = CMTime(seconds: 1, preferredTimescale: 600); g.requestedTimeToleranceAfter = CMTime(seconds: 1, preferredTimescale: 600)
                    d[asset.path] = g
                    return g
                }
                img = try? await g.image(at: CMTime(seconds: min(bucket, max(0, asset.duration - 0.1)), preferredTimescale: 600)).image
            }
            if let img { cache.setObject(img, forKey: key as NSString, cost: img.bytesPerRow * img.height) }
            pending.with { _ = $0.remove(key) }
            if img != nil { DispatchQueue.main.async(execute: ready) }
        }
        return nil
    }
}
