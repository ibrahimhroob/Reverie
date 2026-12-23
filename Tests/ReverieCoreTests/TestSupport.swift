import Foundation
import AVFoundation
import CoreGraphics
@testable import ReverieCore

enum Fixtures {
    /// Set by scripts/test.sh, which generates the clips with ffmpeg.
    static let dir = URL(fileURLWithPath: ProcessInfo.processInfo.environment["REVERIE_TEST_MEDIA"] ?? "/tmp/reverie-test-media")
    static func url(_ n: String) -> URL { dir.appendingPathComponent(n) }
    static func asset(_ n: String) async throws -> MediaAsset { try await MediaStore.shared.probe(url(n)) }
    static func out(_ ext: String) -> URL {
        let d = dir.appendingPathComponent("out")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d.appendingPathComponent(UUID().uuidString + "." + ext)
    }
}

struct Pixels {
    let w: Int, h: Int, data: [UInt8]
    init(_ cg: CGImage) {
        w = cg.width; h = cg.height
        var d = [UInt8](repeating: 0, count: w * h * 4)
        let ctx = CGContext(data: &d, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: cg.colorSpace ?? CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        data = d
    }
    /// Colour at a normalised position, 0...1 per channel.
    func at(_ x: Double, _ y: Double) -> SIMD3<Double> {
        let i = (min(h - 1, Int(y * Double(h))) * w + min(w - 1, Int(x * Double(w)))) * 4
        return SIMD3(Double(data[i]), Double(data[i + 1]), Double(data[i + 2])) / 255
    }
    func luma(_ x: Double, _ y: Double) -> Double { let c = at(x, y); return 0.2126 * c.x + 0.7152 * c.y + 0.0722 * c.z }
    /// Frame number from the 12-bit barcode drawn across the top of the test clips.
    func barcode(sourceWidth: Double = 1920, sourceHeight: Double = 1080) -> Int {
        (0..<12).reduce(0) { $0 | (luma((Double($1) * 64 + 32) / sourceWidth, 32 / sourceHeight) > 0.5 ? 1 << $1 : 0) }
    }
    func meanAbsDiff(_ o: Pixels) -> Double {
        var t = 0; for i in stride(from: 0, to: min(data.count, o.data.count), by: 4) { for c in 0..<3 { t += abs(Int(data[i + c]) - Int(o.data[i + c])) } }
        return Double(t) / Double(w * h * 3) / 255
    }
}

/// Decodes every frame of an exported file.
func decode(_ url: URL, _ body: (Int, Pixels) -> Void) async throws -> Int {
    let a = AVURLAsset(url: url)
    let track = try await a.loadTracks(withMediaType: .video)[0]
    let r = try AVAssetReader(asset: a)
    let o = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
    r.add(o); r.startReading()
    var i = 0
    while let sb = o.copyNextSampleBuffer() {
        guard let pb = sb.imageBuffer else { continue }
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        let ctx = CGContext(data: CVPixelBufferGetBaseAddress(pb), width: CVPixelBufferGetWidth(pb), height: CVPixelBufferGetHeight(pb), bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pb), space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
        body(i, Pixels(ctx.makeImage()!))
        CVPixelBufferUnlockBaseAddress(pb, .readOnly)
        i += 1
    }
    return i
}
