import Foundation
import AVFoundation
import ImageIO
import Metal
import UniformTypeIdentifiers

/// Loads and caches AVFoundation tracks, still images and LUTs.
public final class MediaStore: @unchecked Sendable {
    public static let shared = MediaStore()

    public struct Source: @unchecked Sendable {
        public let asset: AVURLAsset
        public let video: AVAssetTrack?
        public let audio: AVAssetTrack?
        public let naturalSize: CGSize
        public let transform: CGAffineTransform
        public let videoRange: CMTimeRange
        public let audioRange: CMTimeRange
    }

    private let sources = Locked<[String: Source]>([:])
    private let images = Locked<[String: (texture: MTLTexture, width: Int, height: Int)]>([:])
    private let luts = Locked<[String: MTLTexture]>([:])
    private let curves = Locked<[ColorGrade: MTLTexture]>([:])

    public static let videoExtensions: Set<String> = ["mov", "mp4", "m4v", "qt", "3gp", "mpg", "mpeg", "ts", "mts", "m2ts", "avi", "mkv", "webm"]
    public static let audioExtensions: Set<String> = ["mp3", "m4a", "wav", "aif", "aiff", "caf", "aac", "flac", "ogg", "opus"]
    public static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "heic", "heif", "tif", "tiff", "gif", "webp", "bmp", "avif"]
    public static func isSupported(_ url: URL) -> Bool {
        let e = url.pathExtension.lowercased()
        return videoExtensions.contains(e) || audioExtensions.contains(e) || imageExtensions.contains(e)
    }

    public func source(_ url: URL) async throws -> Source {
        let key = Paths.fingerprint(url)
        if let s = sources.with({ $0[key] }) { return s }
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let video = try await asset.loadTracks(withMediaType: .video).first
        let audio = try await asset.loadTracks(withMediaType: .audio).first
        guard video != nil || audio != nil else { throw ReverieError("'\(url.lastPathComponent)' has no playable video or audio") }
        var size = CGSize.zero, transform = CGAffineTransform.identity, vr = CMTimeRange.zero, ar = CMTimeRange.zero
        if let video { (size, transform, vr) = try await video.load(.naturalSize, .preferredTransform, .timeRange) }
        if let audio { ar = try await audio.load(.timeRange) }
        let s = Source(asset: asset, video: video, audio: audio, naturalSize: size, transform: transform, videoRange: vr, audioRange: ar)
        sources.with { $0[key] = s }
        return s
    }

    /// Reads a file's properties for the media library. Formats AVFoundation can't open are converted once with ffmpeg if it is installed.
    public func probe(_ original: URL) async throws -> MediaAsset {
        guard FileManager.default.isReadableFile(atPath: original.path) else { throw ReverieError("Can't read '\(original.path)'") }
        var a = MediaAsset()
        a.name = original.lastPathComponent
        a.path = original.standardizedFileURL.path
        if Self.imageExtensions.contains(original.pathExtension.lowercased()) {
            guard let src = CGImageSourceCreateWithURL(original as CFURL, nil), let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
                  let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int else { throw ReverieError("'\(a.name)' isn't a readable image") }
            let turned = ((p[kCGImagePropertyOrientation] as? Int) ?? 1) >= 5
            a.kind = .image; a.width = turned ? h : w; a.height = turned ? w : h; a.duration = 0
            a.codec = original.pathExtension.uppercased()
            return a
        }
        let url = try await MediaConverter.playable(original)
        if url != original { a.path = url.path }
        let s = try await source(url)
        if let v = s.video {
            let display = s.naturalSize.applying(s.transform)
            a.kind = .video
            a.width = Int(abs(display.width).rounded()); a.height = Int(abs(display.height).rounded())
            let measured = Double(try await v.load(.nominalFrameRate))
            // Phones report the average they achieved, such as 30.002; use the standard rate it stands for.
            a.fps = [24_000 / 1001, 24, 25, 30_000 / 1001, 30, 48, 50, 60_000 / 1001, 60, 100, 120, 240].first { abs($0 - measured) < 0.006 * $0 / 30 } ?? measured
            a.duration = s.videoRange.duration.seconds
            if let f = try await v.load(.formatDescriptions).first { a.codec = Self.codecName(CMFormatDescriptionGetMediaSubType(f)) }
        } else {
            a.kind = .audio
            a.duration = s.audioRange.duration.seconds
            if let au = s.audio, let f = try await au.load(.formatDescriptions).first { a.codec = Self.codecName(CMFormatDescriptionGetMediaSubType(f)) }
        }
        a.hasAudio = s.audio != nil
        guard a.duration > 0 else { throw ReverieError("'\(a.name)' has no duration") }
        return a
    }

    static func codecName(_ c: FourCharCode) -> String {
        let names: [FourCharCode: String] = [kCMVideoCodecType_H264: "H.264", kCMVideoCodecType_HEVC: "HEVC", kCMVideoCodecType_AppleProRes422: "ProRes 422",
                                             kCMVideoCodecType_AppleProRes422HQ: "ProRes 422 HQ", kCMVideoCodecType_AppleProRes4444: "ProRes 4444", kCMVideoCodecType_AV1: "AV1",
                                             kAudioFormatMPEG4AAC: "AAC", kAudioFormatLinearPCM: "PCM", kAudioFormatMPEGLayer3: "MP3", kAudioFormatAppleLossless: "ALAC", kAudioFormatFLAC: "FLAC"]
        return names[c] ?? String([24, 16, 8, 0].compactMap { UnicodeScalar(UInt8((c >> $0) & 255)) }.map(Character.init)).trimmingCharacters(in: .whitespaces)
    }

    // MARK: Images

    public static func cgImage(_ url: URL, maxPixel: Int) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                                            kCGImageSourceThumbnailMaxPixelSize: maxPixel, kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }

    func image(_ url: URL) -> (texture: MTLTexture, width: Int, height: Int)? {
        let key = Paths.fingerprint(url)
        if let hit = images.with({ $0[key] }) { return hit }
        guard let cg = Self.cgImage(url, maxPixel: 8192), let t = Self.texture(cg) else { return nil }
        let v = (t, cg.width, cg.height)
        images.with { $0[key] = v; if $0.count > 48, let k = $0.keys.first(where: { $0 != key }) { $0[k] = nil } }
        return v
    }

    static func texture(_ cg: CGImage) -> MTLTexture? {
        guard let ctx = CGContext(data: nil, width: cg.width, height: cg.height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        return ctx.data.flatMap { MetalRenderer.shared.makeTexture(bgra: $0, width: cg.width, height: cg.height, bytesPerRow: ctx.bytesPerRow, mipmapped: true) }
    }

    func lut(_ path: String) -> MTLTexture? {
        if let t = luts.with({ $0[path] }) { return t }
        guard let cube = try? CubeLUT(url: URL(fileURLWithPath: path)), let t = MetalRenderer.shared.makeLUT(cube) else { return nil }
        luts.with { $0[path] = t }
        return t
    }

    func curve(_ g: ColorGrade) -> MTLTexture? {
        var key = ColorGrade()
        key.curve = g.curve; key.curveR = g.curveR; key.curveG = g.curveG; key.curveB = g.curveB
        if let t = curves.with({ $0[key] }) { return t }
        let t = MetalRenderer.shared.makeCurves(key)
        curves.with { if $0.count > 64 { $0.removeAll() }; $0[key] = t }
        return t
    }
}

enum MediaConverter {
    static var ffmpeg: URL? {
        ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"].map { URL(fileURLWithPath: $0) }.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    private static func opens(_ url: URL) async -> Bool {
        let asset = AVURLAsset(url: url)
        guard (try? await asset.load(.isPlayable)) == true, let tracks = try? await asset.load(.tracks) else { return false }
        return !tracks.isEmpty
    }

    /// Returns the file itself when AVFoundation can play it, otherwise a conversion. Projects refer to the
    /// converted file, so it is kept with the app's data rather than in the cache.
    static func playable(_ url: URL) async throws -> URL {
        if await opens(url) { return url }
        let dir = Paths.ensure(Paths.support.appendingPathComponent("Converted"))
        let out = dir.appendingPathComponent(Paths.fingerprint(url) + ".mov")
        if FileManager.default.fileExists(atPath: out.path) { return out }
        guard let ffmpeg else { throw ReverieError("macOS can't open '\(url.lastPathComponent)'. Install ffmpeg (brew install ffmpeg) and Reverie will convert it automatically.") }
        let tmp = dir.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: tmp) }
        // Often only the container is unsupported, so try to keep the original picture before re-encoding.
        for video in [["-c:v", "copy"], ["-c:v", "hevc_videotoolbox", "-q:v", "70", "-tag:v", "hvc1"]] {
            let ok = await run(ffmpeg, ["-y", "-v", "error", "-i", url.path, "-map", "0:v:0?", "-map", "0:a:0?"] + video + ["-c:a", "aac", "-b:a", "256k", tmp.path])
            if ok, await opens(tmp) { try FileManager.default.moveItem(at: tmp, to: out); return out }
        }
        throw ReverieError("Couldn't convert '\(url.lastPathComponent)'")
    }
    private static func run(_ tool: URL, _ arguments: [String]) async -> Bool {
        let p = Process()
        p.executableURL = tool; p.arguments = arguments
        p.standardInput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        return await withCheckedContinuation { c in
            p.terminationHandler = { c.resume(returning: $0.terminationStatus == 0) }
            do { try p.run() } catch { c.resume(returning: false) }
        }
    }
}
