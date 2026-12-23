import Foundation
import AVFoundation
import AudioToolbox
import Accelerate
import VideoToolbox
import ImageIO
import UniformTypeIdentifiers

/// Files computed once from source media and cached: reversed footage, processed audio and freeze-frame stills.
public final class DerivedMedia: @unchecked Sendable {
    public static let shared = DerivedMedia()
    public static let didFinish = Notification.Name("ReverieDerivedMediaReady")

    private let jobs = Locked<[String: Task<URL, Error>]>([:])
    /// Failed jobs aren't retried on every rebuild.
    private let failed = Locked<Set<String>>([])
    public var isBusy: Bool { jobs.with { !$0.isEmpty } }

    private func run(_ out: URL, _ body: @escaping @Sendable (URL) async throws -> Void) async throws -> URL {
        if FileManager.default.fileExists(atPath: out.path) { return out }
        let key = out.path
        let task = jobs.with { j -> Task<URL, Error> in
            if let t = j[key] { return t }
            let t = Task.detached(priority: .userInitiated) { [self] () throws -> URL in
                let tmp = out.deletingLastPathComponent().appendingPathComponent(".tmp-" + UUID().uuidString).appendingPathExtension(out.pathExtension)
                defer { jobs.with { $0[key] = nil }; try? FileManager.default.removeItem(at: tmp) }
                do {
                    try await body(tmp)
                    try? FileManager.default.removeItem(at: out)
                    try FileManager.default.moveItem(at: tmp, to: out)
                } catch {
                    failed.with { _ = $0.insert(key) }
                    Log.engine.error("Derived media failed: \(error.localizedDescription, privacy: .public)")
                    throw error
                }
                return out
            }
            j[key] = t
            return t
        }
        return try await task.value
    }

    /// Returns the cached file, or starts making it and posts `didFinish` when it's ready.
    private func ready(_ out: URL, _ make: @escaping @Sendable () async throws -> URL) -> URL? {
        if FileManager.default.fileExists(atPath: out.path) { return out }
        guard !failed.with({ $0.contains(out.path) }), jobs.with({ $0[out.path] == nil }) else { return nil }
        Task.detached { if (try? await make()) != nil { NotificationCenter.default.post(name: Self.didFinish, object: nil) } }
        return nil
    }

    // MARK: Stills

    public func still(_ url: URL, at t: Double) async throws -> URL {
        let out = Paths.cacheFile("stills", Paths.fingerprint(url, extra: String(format: "%.4f", t)) + ".png")
        return try await run(out) { tmp in
            let src = try await MediaStore.shared.source(url)
            let g = AVAssetImageGenerator(asset: src.asset)
            g.appliesPreferredTrackTransform = true
            g.requestedTimeToleranceBefore = .zero; g.requestedTimeToleranceAfter = .zero
            let safe = min(t, max(0, src.videoRange.duration.seconds - 0.05))
            let image = try await g.image(at: CMTime(seconds: safe + 0.0005, preferredTimescale: 240_000)).image
            try ImageFile.write(image, to: tmp, type: .png)
        }
    }

    // MARK: Reverse

    private func reversedURL(_ url: URL) -> URL { Paths.cacheFile("reversed", Paths.fingerprint(url) + ".mov") }
    func reversedIfReady(_ url: URL) -> URL? { ready(reversedURL(url)) { try await self.reversed(url) } }

    /// Decodes in short chunks from the end of the file and re-encodes in reverse, so memory use stays bounded.
    public func reversed(_ url: URL) async throws -> URL {
        try await run(reversedURL(url)) { tmp in
            let src = try await MediaStore.shared.source(url)
            guard let track = src.video else { throw ReverieError("There's no video to reverse") }
            let fps = Double(try await track.load(.nominalFrameRate)), total = src.videoRange.duration.seconds, origin = src.videoRange.start.seconds
            let writer = try AVAssetWriter(outputURL: tmp, fileType: .mov)
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: Int(src.naturalSize.width), AVVideoHeightKey: Int(src.naturalSize.height),
                AVVideoCompressionPropertiesKey: [kVTCompressionPropertyKey_Quality as String: 0.85, AVVideoMaxKeyFrameIntervalKey: 12],
            ])
            input.transform = src.transform
            input.expectsMediaDataInRealTime = false
            let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
            writer.add(input)
            guard writer.startWriting() else { throw writer.error ?? ReverieError("Couldn't reverse the clip") }
            writer.startSession(atSourceTime: .zero)
            let chunk = max(0.1, 40 / max(1, fps))
            var hi = total
            while hi > 1e-4 {
                try Task.checkCancellation()
                let lo = max(0, hi - chunk)
                let reader = try AVAssetReader(asset: src.asset)
                let out = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelBufferIOSurfacePropertiesKey as String: [String: String]()])
                out.alwaysCopiesSampleData = false
                reader.timeRange = CMTimeRange(start: TimelineBuilder.time(origin + lo), end: TimelineBuilder.time(origin + hi))
                reader.add(out)
                reader.startReading()
                var frames: [(CVPixelBuffer, Double)] = []
                while let sb = out.copyNextSampleBuffer() {
                    let t = sb.presentationTimeStamp.seconds - origin
                    if let pb = sb.imageBuffer, t >= lo - 1e-5, t < hi - 1e-5 { frames.append((pb, t)) }
                }
                if reader.status == .failed { throw reader.error ?? ReverieError("Couldn't read the clip") }
                for (pb, t) in frames.reversed() {
                    while !input.isReadyForMoreMediaData {
                        guard writer.status == .writing else { throw writer.error ?? ReverieError("Couldn't reverse the clip") }
                        try await Task.sleep(for: .milliseconds(1))
                    }
                    adaptor.append(pb, withPresentationTime: TimelineBuilder.time(max(0, total - t - 1 / fps)))
                }
                hi = lo
            }
            input.markAsFinished()
            writer.endSession(atSourceTime: TimelineBuilder.time(total))
            await writer.finishWriting()
            guard writer.status == .completed else { throw writer.error ?? ReverieError("Couldn't reverse the clip") }
        }
    }

    private func reversedAudioURL(_ url: URL) -> URL { Paths.cacheFile("reversed", Paths.fingerprint(url) + ".caf") }
    func reversedAudioIfReady(_ url: URL) -> URL? { ready(reversedAudioURL(url)) { try await self.reversedAudio(url) } }
    public func reversedAudio(_ url: URL) async throws -> URL {
        let pcm = try await self.pcm(url)
        return try await run(reversedAudioURL(url)) { tmp in
            let input = try AVAudioFile(forReading: pcm), format = input.processingFormat
            let output = try AVAudioFile(forWriting: tmp, settings: Self.pcmSettings(format), commonFormat: .pcmFormatFloat32, interleaved: false)
            let block: AVAudioFramePosition = 262_144
            var end = input.length
            while end > 0 {
                let start = max(0, end - block), n = AVAudioFrameCount(end - start)
                let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: n)!
                input.framePosition = start
                try input.read(into: buf, frameCount: n)
                for ch in 0..<Int(format.channelCount) { var samples = UnsafeMutableBufferPointer(start: buf.floatChannelData![ch], count: Int(buf.frameLength)); samples.reverse() }
                try output.write(from: buf)
                end = start
            }
        }
    }

    // MARK: Audio

    static func pcmSettings(_ f: AVAudioFormat) -> [String: Any] {
        [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: f.sampleRate, AVNumberOfChannelsKey: f.channelCount, AVLinearPCMBitDepthKey: 24, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false]
    }

    /// Uncompressed 48 kHz copy of a file's audio, aligned to the start of its audio track.
    public func pcm(_ url: URL) async throws -> URL {
        try await run(Paths.cacheFile("pcm", Paths.fingerprint(url) + ".caf")) { tmp in
            let src = try await MediaStore.shared.source(url)
            guard let track = src.audio else { throw ReverieError("'\(url.lastPathComponent)' has no audio") }
            let reader = try AVAssetReader(asset: src.asset)
            let out = AVAssetReaderTrackOutput(track: track, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false])
            out.alwaysCopiesSampleData = false
            reader.add(out)
            let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: true)!
            let file = try AVAudioFile(forWriting: tmp, settings: Self.pcmSettings(format), commonFormat: .pcmFormatFloat32, interleaved: true)
            guard reader.startReading() else { throw reader.error ?? ReverieError("Couldn't read audio") }
            while let sb = out.copyNextSampleBuffer() {
                let n = CMSampleBufferGetNumSamples(sb)
                guard n > 0, let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)) else { continue }
                buf.frameLength = AVAudioFrameCount(n)
                CMSampleBufferCopyPCMDataIntoAudioBufferList(sb, at: 0, frameCount: Int32(n), into: buf.mutableAudioBufferList)
                try file.write(from: buf)
            }
            if reader.status == .failed { throw reader.error ?? ReverieError("Couldn't read audio") }
        }
    }

    private func processedURL(_ url: URL, _ fx: AudioFX) -> URL { Paths.cacheFile("audiofx", Paths.fingerprint(url, extra: "v3\(fx)") + ".caf") }
    func processedIfReady(_ url: URL, _ fx: AudioFX) -> URL? { ready(processedURL(url, fx)) { try await self.processed(url, fx) } }

    /// Runs the clip's audio chain offline, much faster than real time, so playback carries no DSP cost.
    public func processed(_ url: URL, _ fx: AudioFX) async throws -> URL {
        let pcm = try await self.pcm(url)
        return try await run(processedURL(url, fx)) { tmp in
            guard let target = fx.loudness else { return try AudioChain.render(pcm, to: tmp, fx) }
            let raw = tmp.deletingLastPathComponent().appendingPathComponent(".raw-" + UUID().uuidString + ".caf")
            defer { try? FileManager.default.removeItem(at: raw) }
            try AudioChain.render(pcm, to: raw, fx)
            try Leveler.render(raw, to: tmp, target: target)
        }
    }
}

enum AudioChain {
    static func render(_ input: URL, to out: URL, _ fx: AudioFX) throws {
        let file = try AVAudioFile(forReading: input), format = file.processingFormat
        let engine = AVAudioEngine(), player = AVAudioPlayerNode()
        engine.attach(player)
        var nodes: [AVAudioNode] = [player], units: [AVAudioUnit] = []
        if fx.loudness != nil {
            // Quiet recordings are lifted first, so the noise model and compressor work at the level they expect.
            let level = try AudioAnalysis.loudness(of: input), lift = AVAudioUnitEQ(numberOfBands: 1)
            lift.bands[0].bypass = true
            lift.globalGain = level.isFinite ? Float((-20 - level).clamped(-24, 24)) : 0
            nodes.append(lift); units.append(lift)
        }
        if fx.voiceIsolation > 0 {
            let u = AVAudioUnitEffect(audioComponentDescription: AudioComponentDescription(componentType: kAudioUnitType_Effect, componentSubType: kAudioUnitSubType_AUSoundIsolation, componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0))
            AudioUnitSetParameter(u.audioUnit, AudioUnitParameterID(kAUSoundIsolationParam_WetDryMixPercent), kAudioUnitScope_Global, 0, Float(fx.voiceIsolation * 100), 0)
            AudioUnitSetParameter(u.audioUnit, AudioUnitParameterID(kAUSoundIsolationParam_SoundToIsolate), kAudioUnitScope_Global, 0, Float(kAUSoundIsolationSoundType_Voice), 0)
            nodes.append(u); units.append(u)
        }
        if fx.eq != .none {
            let bands: [(AVAudioUnitEQFilterType, Float, Float, Float)] = switch fx.eq {
            case .none: []
            case .voice: [(.highPass, 85, 0, 0.7), (.parametric, 250, -2.5, 1.2), (.parametric, 3200, 3.5, 1.2), (.highShelf, 9000, 2, 0.7)]
            case .bassBoost: [(.lowShelf, 110, 6, 0.7), (.parametric, 300, -1.5, 1)]
            case .trebleBoost: [(.highShelf, 6500, 5, 0.7)]
            case .telephone: [(.highPass, 420, 0, 0.7), (.lowPass, 3100, 0, 0.7), (.parametric, 1500, 5, 1)]
            case .warm: [(.lowShelf, 200, 2.5, 0.7), (.highShelf, 7000, -2.5, 0.7)]
            }
            let eq = AVAudioUnitEQ(numberOfBands: bands.count)
            for (b, d) in zip(eq.bands, bands) { b.filterType = d.0; b.frequency = d.1; b.gain = d.2; b.bandwidth = d.3; b.bypass = false }
            nodes.append(eq); units.append(eq)
        }
        if fx.compressor {
            let c = AVAudioUnitEffect(audioComponentDescription: AudioComponentDescription(componentType: kAudioUnitType_Effect, componentSubType: kAudioUnitSubType_DynamicsProcessor, componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0))
            for (id, value) in [(kDynamicsProcessorParam_Threshold, -24), (kDynamicsProcessorParam_HeadRoom, 6), (kDynamicsProcessorParam_AttackTime, 0.006), (kDynamicsProcessorParam_ReleaseTime, 0.12), (kDynamicsProcessorParam_OverallGain, 6)] as [(AudioUnitParameterID, Float)] {
                AudioUnitSetParameter(c.audioUnit, id, kAudioUnitScope_Global, 0, value, 0)
            }
            nodes.append(c); units.append(c)
        }
        if fx.reverb > 0 {
            let r = AVAudioUnitReverb()
            r.loadFactoryPreset(.mediumHall)
            r.wetDryMix = Float(fx.reverb * 60)
            nodes.append(r); units.append(r)
        }
        for n in nodes.dropFirst() { engine.attach(n) }
        nodes.append(engine.mainMixerNode)
        for (a, b) in zip(nodes, nodes.dropFirst()) { engine.connect(a, to: b, format: format) }
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        try engine.start()
        player.scheduleFile(file, at: nil)
        player.play()

        let writer = try AVAudioFile(forWriting: out, settings: DerivedMedia.pcmSettings(format), commonFormat: format.commonFormat, interleaved: format.isInterleaved)
        let buffer = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: 4096)!
        // Drop each unit's processing delay so the result stays in sync with the picture.
        var skip = AVAudioFramePosition((units.reduce(0) { $0 + $1.auAudioUnit.latency } * format.sampleRate).rounded())
        var remaining = file.length
        while remaining > 0 {
            let status = try engine.renderOffline(4096, to: buffer)
            guard status == .success || status == .insufficientDataFromInputNode, buffer.frameLength > 0 else { throw ReverieError("Audio processing stopped early") }
            var n = AVAudioFramePosition(buffer.frameLength), offset: AVAudioFramePosition = 0
            if skip > 0 { offset = min(skip, n); skip -= offset; n -= offset }
            n = min(n, remaining)
            guard n > 0 else { continue }
            if offset > 0 { for ch in 0..<Int(format.channelCount) { let p = buffer.floatChannelData![ch]; memmove(p, p + Int(offset), Int(n) * 4) } }
            buffer.frameLength = AVAudioFrameCount(n)
            try writer.write(from: buffer)
            remaining -= n
        }
        player.stop(); engine.stop()
    }
}

/// Brings a recording to a target loudness. A look-ahead limiter turns peaks down smoothly instead of clipping them.
enum Leveler {
    static let ceiling: Float = 0.84   // -1.5 dBFS
    static func render(_ input: URL, to out: URL, target: Double) throws {
        let level = try AudioAnalysis.loudness(of: input)
        var gain = level.isFinite ? (target - level).clamped(-40, 40) : 0
        try pass(input, to: out, gain)
        // One bump or clap can make a quiet recording measure louder than its speech, and limiting changes the level
        // too, so check the result and correct it.
        for _ in 0..<3 {
            let short = target - (try AudioAnalysis.loudness(of: out))
            guard short.isFinite, abs(short) > 0.4, gain < 40 else { break }
            gain = min(gain + short.clamped(-12, 12), 40)
            try pass(input, to: out, gain)
        }
    }
    private static func pass(_ input: URL, to out: URL, _ gainDB: Double) throws {
        let file = try AVAudioFile(forReading: input), format = file.processingFormat, channels = Int(format.channelCount)
        var limiter = Limiter(channels: channels, gain: Float(pow(10, gainDB / 20)), ceiling: ceiling, rate: format.sampleRate)
        let writer = try AVAudioFile(forWriting: out, settings: DerivedMedia.pcmSettings(format), commonFormat: .pcmFormatFloat32, interleaved: false)
        let block = AVAudioFrameCount(65_536), buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: block)!
        var skip = limiter.delay, remaining = Int(file.length)
        while remaining > 0 {
            buffer.frameLength = 0
            if file.framePosition < file.length { try file.read(into: buffer, frameCount: block) }
            let read = Int(buffer.frameLength)
            // Silence after the end pushes the last delayed samples out.
            if read < Int(block) { for c in 0..<channels { vDSP_vclr(buffer.floatChannelData![c] + read, 1, vDSP_Length(Int(block) - read)) }; buffer.frameLength = block }
            limiter.process(buffer.floatChannelData!, Int(block))
            let drop = min(skip, Int(block)), n = min(Int(block) - drop, remaining)
            skip -= drop
            guard n > 0 else { continue }
            if drop > 0 { for c in 0..<channels { let p = buffer.floatChannelData![c]; memmove(p, p + drop, n * 4) } }
            buffer.frameLength = AVAudioFrameCount(n)
            try writer.write(from: buffer)
            remaining -= n
        }
    }
}

struct Limiter {
    let delay: Int
    private let gain: Float, ceiling: Float, release: Float, channels: Int
    private var lines: [[Float]], needed: [Float], at = 0, held: Float = 1, sum: Float, window: [Float]
    init(channels: Int, gain: Float, ceiling: Float, rate: Double) {
        delay = Int(rate * 0.005); self.channels = channels; self.gain = gain; self.ceiling = ceiling
        release = Float(1 - exp(-1 / (rate * 0.09)))
        lines = Array(repeating: [Float](repeating: 0, count: delay), count: channels)
        needed = [Float](repeating: 1, count: delay); window = needed; sum = Float(delay)
    }
    mutating func process(_ x: UnsafePointer<UnsafeMutablePointer<Float>>, _ n: Int) {
        for i in 0..<n {
            var peak: Float = 0
            for c in 0..<channels { peak = max(peak, abs(x[c][i] * gain)) }
            needed[at] = peak > ceiling ? ceiling / peak : 1
            // The lowest gain needed in the next 5 ms, then averaged over 5 ms, always arrives before the peak does.
            let floor = vDSP.minimum(needed)
            held = floor < held ? floor : held + (floor - held) * release
            sum += held - window[at]; window[at] = held
            let g = min(sum / Float(delay), 1)
            for c in 0..<channels { let v = x[c][i] * gain; x[c][i] = (lines[c][at] * g).clamped(-ceiling, ceiling); lines[c][at] = v }
            at += 1; if at == delay { at = 0; sum = vDSP.sum(window) }   // resummed so rounding can't build up
        }
    }
}

public enum ImageFile {
    public static func write(_ image: CGImage, to url: URL, type: UTType, quality: Double = 0.9) throws {
        guard let d = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) else { throw ReverieError("Can't write '\(url.lastPathComponent)'") }
        CGImageDestinationAddImage(d, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(d) else { throw ReverieError("Can't write '\(url.lastPathComponent)'") }
    }
    public static func jpeg(_ image: CGImage, quality: Double = 0.8) -> Data? {
        let data = NSMutableData()
        guard let d = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(d, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(d) ? data as Data : nil
    }
}
