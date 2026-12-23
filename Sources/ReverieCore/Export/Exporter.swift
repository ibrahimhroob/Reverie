import Foundation
import AVFoundation
import VideoToolbox
import ImageIO
import UniformTypeIdentifiers

public struct ExportSettings: Codable, Hashable, Sendable {
    public enum Format: String, Codable, CaseIterable, Sendable {
        case hevc, h264, hevc10, proRes422, proRes422HQ, gif, audioM4A, audioWAV
        public var title: String {
            switch self {
            case .hevc: "HEVC (H.265)"
            case .h264: "H.264"
            case .hevc10: "HEVC 10-bit"
            case .proRes422: "ProRes 422"
            case .proRes422HQ: "ProRes 422 HQ"
            case .gif: "Animated GIF"
            case .audioM4A: "Audio only (M4A)"
            case .audioWAV: "Audio only (WAV)"
            }
        }
        public var fileExtension: String {
            switch self {
            case .hevc, .h264, .hevc10: "mp4"
            case .proRes422, .proRes422HQ: "mov"
            case .gif: "gif"
            case .audioM4A: "m4a"
            case .audioWAV: "wav"
            }
        }
        var tenBit: Bool { self == .hevc10 || self == .proRes422 || self == .proRes422HQ }
        public var isAudio: Bool { self == .audioM4A || self == .audioWAV }
    }
    public enum Quality: String, Codable, CaseIterable, Sendable { case small, balanced, high, max
        /// Bits per pixel per frame at 30 fps for HEVC.
        var bpp: Double { switch self { case .small: 0.035; case .balanced: 0.07; case .high: 0.13; case .max: 0.24 } }
    }
    public var format: Format = .hevc
    public var quality: Quality = .high
    /// Short-side pixels; nil keeps the project size.
    public var resolution: Int?
    public var range: TimeSpan?
    /// Slower encode that spends more effort per bit. The default runs the media engine about 1.7x faster for a ~0.4 dB SSIM cost.
    public var bestCompression = false
    public init(format: Format = .hevc, quality: Quality = .high, resolution: Int? = nil, range: TimeSpan? = nil, bestCompression: Bool = false) { self.bestCompression = bestCompression; self.format = format; self.quality = quality; self.resolution = resolution; self.range = range }

    public func size(for p: ProjectSettings) -> (w: Int, h: Int) {
        guard let resolution else { return (Int(TimelineBuilder.even(Double(p.width))), Int(TimelineBuilder.even(Double(p.height)))) }
        let k = Double(resolution) / Double(min(p.width, p.height))
        return (Int(TimelineBuilder.even(Double(p.width) * k)), Int(TimelineBuilder.even(Double(p.height) * k)))
    }
    public func bitrate(for p: ProjectSettings) -> Int {
        let s = size(for: p), rate = pow(p.fps / 30, 0.75) * 30
        return max(400_000, Int(Double(s.w * s.h) * rate * quality.bpp * (format == .h264 ? 1.5 : format == .hevc10 ? 1.15 : 1)))
    }
}

public struct ExportProgress: Sendable {
    public var fraction: Double
    public var fps: Double
    public var elapsed: Double
}

public struct ExportResult: Sendable {
    public var url: URL
    public var seconds: Double
    public var frames: Int
    public var fps: Double
    public var bytes: Int64
}

/// Decode -> GPU composite -> encode, with every stage on dedicated hardware and no copies in between.
public enum Exporter {
    public static func export(_ project: Project, to url: URL, settings: ExportSettings, progress: @escaping @Sendable (ExportProgress) -> Void = { _ in }) async throws -> ExportResult {
        guard project.duration > 0 else { throw ReverieError("The timeline is empty") }
        guard !FileManager.default.fileExists(atPath: url.path) else { throw ReverieError("'\(url.lastPathComponent)' already exists") }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let began = Date()
        let size = settings.size(for: project.settings)
        let built = try await TimelineBuilder.build(project, purpose: .export(width: size.w, height: size.h, tenBit: settings.format.tenBit))
        guard built.missing.isEmpty else { throw ReverieError("\(built.missing.count) clip\(built.missing.count == 1 ? "'s" : "s'") media can't be found. Relink or remove \(built.missing.count == 1 ? "it" : "them") before exporting.") }
        var span = settings.range ?? TimeSpan(0, project.duration)
        span = TimeSpan(project.snap(max(0, span.start)), project.snap(min(project.duration, span.end)))
        guard span.length >= project.frame * 0.5 else { throw ReverieError("The export range is empty") }

        // Write in a hidden folder beside the destination and move into place, so a cancelled export never leaves a broken file.
        // Removing the whole folder also clears the copy the MP4 writer makes while it moves the index to the front.
        let work = url.deletingLastPathComponent().appendingPathComponent(".reverie-export-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: work) }
        let tmp = work.appendingPathComponent("export.\(url.pathExtension)")
        let frames: Int
        if settings.format == .gif { frames = try await gif(project, built, tmp, settings, span, began, progress) }
        else { frames = try await Job(project, built, tmp, settings, span, began, progress).run() }
        try FileManager.default.moveItem(at: tmp, to: url)
        let seconds = Date().timeIntervalSince(began)
        let bytes = ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.int64Value ?? 0
        progress(ExportProgress(fraction: 1, fps: Double(frames) / seconds, elapsed: seconds))
        return ExportResult(url: url, seconds: seconds, frames: frames, fps: Double(frames) / seconds, bytes: bytes)
    }

    static func cmRange(_ s: TimeSpan, _ p: Project) -> CMTimeRange {
        let fd = p.settings.frameDuration
        func g(_ t: Double) -> CMTime { CMTimeMultiply(fd, multiplier: Int32((t / fd.seconds).rounded())) }
        return CMTimeRange(start: g(s.start), end: g(s.end))
    }

    private final class Job: @unchecked Sendable {
        let project: Project, built: BuiltTimeline, url: URL, settings: ExportSettings, span: TimeSpan, began: Date, progress: @Sendable (ExportProgress) -> Void
        let count = Locked(0), cancelled = Locked(false)
        init(_ p: Project, _ b: BuiltTimeline, _ u: URL, _ s: ExportSettings, _ r: TimeSpan, _ d: Date, _ cb: @escaping @Sendable (ExportProgress) -> Void) { project = p; built = b; url = u; settings = s; span = r; began = d; progress = cb }

        func run() async throws -> Int {
            let reader = try AVAssetReader(asset: built.composition)
            reader.timeRange = Exporter.cmRange(span, project)
            let type: AVFileType = switch settings.format { case .proRes422, .proRes422HQ: .mov; case .audioM4A: .m4a; case .audioWAV: .wav; default: .mp4 }
            let writer = try AVAssetWriter(outputURL: url, fileType: type)
            if type == .mp4 || type == .m4a { writer.shouldOptimizeForNetworkUse = true }
            var pumps: [(AVAssetReaderOutput, AVAssetWriterInput, String)] = []

            if !settings.format.isAudio {
                // Only video tracks the compositor reads; the filler is excluded from decoding by the instructions.
                let vo = AVAssetReaderVideoCompositionOutput(videoTracks: built.composition.tracks(withMediaType: .video),
                    videoSettings: [kCVPixelBufferPixelFormatTypeKey as String: settings.format.tenBit ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                    kCVPixelBufferIOSurfacePropertiesKey as String: [String: String]()])
                vo.videoComposition = built.videoComposition
                vo.alwaysCopiesSampleData = false
                reader.add(vo)
                let vi = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings())
                vi.expectsMediaDataInRealTime = false
                vi.mediaTimeScale = project.settings.frameDuration.timescale
                writer.add(vi)
                pumps.append((vo, vi, "video"))
            }
            let audioTracks = built.composition.tracks(withMediaType: .audio)
            if !audioTracks.isEmpty {
                let ao = AVAssetReaderAudioMixOutput(audioTracks: audioTracks, audioSettings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false])
                ao.audioMix = built.audioMix
                ao.audioTimePitchAlgorithm = .spectral
                ao.alwaysCopiesSampleData = false
                reader.add(ao)
                let ai = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings())
                ai.expectsMediaDataInRealTime = false
                writer.add(ai)
                pumps.append((ao, ai, "audio"))
            } else if settings.format.isAudio { throw ReverieError("The timeline has no audio to export") }

            guard reader.startReading() else { throw reader.error ?? ReverieError("Couldn't start reading the timeline") }
            guard writer.startWriting() else { throw writer.error ?? ReverieError("Couldn't start writing the file") }
            writer.startSession(atSourceTime: reader.timeRange.start)

            await withTaskCancellationHandler {
                await withTaskGroup(of: Void.self) { g in
                    for p in pumps { let box = UncheckedBox((p, reader, writer)); g.addTask { await self.pump(box.value.0, box.value.1, box.value.2) } }
                }
            } onCancel: { cancelled.with { $0 = true } }

            if Task.isCancelled || cancelled.current { reader.cancelReading(); writer.cancelWriting(); throw CancellationError() }
            if reader.status == .failed { writer.cancelWriting(); throw reader.error ?? ReverieError("Rendering failed") }
            guard writer.status == .writing else { throw writer.error ?? ReverieError("Encoding failed") }
            writer.endSession(atSourceTime: reader.timeRange.end)
            await writer.finishWriting()
            guard writer.status == .completed else { throw writer.error ?? ReverieError("Couldn't finish the file") }
            return count.current
        }

        private func pump(_ p: (AVAssetReaderOutput, AVAssetWriterInput, String), _ reader: AVAssetReader, _ writer: AVAssetWriter) async {
            let (output, input, label) = p
            let q = DispatchQueue(label: "app.reverie.export.\(label)", qos: .userInitiated)
            let box = UncheckedBox((output, input, reader, writer))
            let total = span.length, start = span.start, isVideo = label == "video" || settings.format.isAudio
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                var done = false
                input.requestMediaDataWhenReady(on: q) { [self] in
                    let (output, input, reader, writer) = box.value
                    while input.isReadyForMoreMediaData, !done {
                        guard !cancelled.current, reader.status == .reading, writer.status == .writing, let sb = output.copyNextSampleBuffer() else {
                            done = true
                            input.markAsFinished()
                            c.resume()
                            return
                        }
                        let t = sb.presentationTimeStamp.seconds
                        if !input.append(sb) { done = true; input.markAsFinished(); c.resume(); return }
                        if isVideo {
                            let n = count.with { $0 += 1; return $0 }
                            if n % 10 == 0 {
                                let e = Date().timeIntervalSince(began)
                                progress(ExportProgress(fraction: ((t - start) / total).clamped(0, 0.995), fps: Double(n) / max(e, 0.001), elapsed: e))
                            }
                        }
                    }
                }
            }
        }

        private func videoSettings() -> [String: Any] {
            let size = settings.size(for: project.settings)
            var s: [String: Any] = [AVVideoWidthKey: size.w, AVVideoHeightKey: size.h,
                AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2, AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2, AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2]]
            var c: [String: Any] = [AVVideoAverageBitRateKey: settings.bitrate(for: project.settings), AVVideoExpectedSourceFrameRateKey: Int(project.settings.fps.rounded()),
                                    AVVideoMaxKeyFrameIntervalDurationKey: 2, AVVideoAllowFrameReorderingKey: true, kVTCompressionPropertyKey_RealTime as String: false,
                                    kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality as String: !settings.bestCompression]
            switch settings.format {
            case .h264: s[AVVideoCodecKey] = AVVideoCodecType.h264; c[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel; c[AVVideoH264EntropyModeKey] = AVVideoH264EntropyModeCABAC
            case .hevc: s[AVVideoCodecKey] = AVVideoCodecType.hevc; c[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main_AutoLevel
            case .hevc10: s[AVVideoCodecKey] = AVVideoCodecType.hevc; c[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main10_AutoLevel
            case .proRes422: s[AVVideoCodecKey] = AVVideoCodecType.proRes422; return s
            case .proRes422HQ: s[AVVideoCodecKey] = AVVideoCodecType.proRes422HQ; return s
            case .gif, .audioM4A, .audioWAV: break
            }
            s[AVVideoCompressionPropertiesKey] = c
            s[AVVideoEncoderSpecificationKey] = [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String: true]
            return s
        }

        private func audioSettings() -> [String: Any] {
            switch settings.format {
            case .proRes422, .proRes422HQ, .audioWAV:
                [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 24, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false]
            default:
                [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: settings.quality == .small ? 128_000 : 256_000]
            }
        }
    }

    private static func gif(_ project: Project, _ built: BuiltTimeline, _ url: URL, _ settings: ExportSettings, _ span: TimeSpan, _ began: Date, _ progress: @escaping @Sendable (ExportProgress) -> Void) async throws -> Int {
        let fps = min(15, project.settings.fps), n = max(1, Int(span.length * fps))
        guard n <= 1800 else { throw ReverieError("GIF export is limited to 2 minutes. Export a range instead.") }
        let g = FrameGrabber.generator(built, maxSize: CGSize(width: 720, height: 720))
        guard let d = CGImageDestinationCreateWithURL(url as CFURL, UTType.gif.identifier as CFString, n, nil) else { throw ReverieError("Can't write the GIF") }
        CGImageDestinationSetProperties(d, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        for i in 0..<n {
            try Task.checkCancellation()
            let image = try await g.image(at: TimelineBuilder.time(project.snap(span.start + Double(i) / fps) + project.frame * 0.25)).image
            CGImageDestinationAddImage(d, image, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFUnclampedDelayTime: 1 / fps]] as CFDictionary)
            let e = Date().timeIntervalSince(began)
            progress(ExportProgress(fraction: Double(i + 1) / Double(n), fps: Double(i + 1) / e, elapsed: e))
        }
        guard CGImageDestinationFinalize(d) else { throw ReverieError("Couldn't finish the GIF") }
        return n
    }
}

/// Still frames from the finished timeline.
public enum FrameGrabber {
    static func generator(_ built: BuiltTimeline, maxSize: CGSize) -> AVAssetImageGenerator {
        let g = AVAssetImageGenerator(asset: built.composition)
        g.videoComposition = built.videoComposition
        g.requestedTimeToleranceBefore = .zero
        g.requestedTimeToleranceAfter = .zero
        g.maximumSize = maxSize
        return g
    }
    public static func frame(_ project: Project, at t: Double, maxDimension: Int = 1280) async throws -> CGImage {
        try await frames(project, at: [t], maxDimension: maxDimension)[0]
    }
    public static func frames(_ project: Project, at times: [Double], maxDimension: Int = 1280) async throws -> [CGImage] {
        let long = max(project.settings.width, project.settings.height), k = min(1, Double(maxDimension) / Double(long))
        let built = try await TimelineBuilder.build(project, purpose: .preview(maxHeight: Int(Double(min(project.settings.width, project.settings.height)) * k)))
        let g = generator(built, maxSize: .zero)
        var out: [CGImage] = []
        for t in times {
            let last = max(0, project.duration - project.frame)
            out.append(try await g.image(at: TimelineBuilder.time(project.snap(t.clamped(0, last)) + project.frame * 0.25)).image)
        }
        return out
    }
}
