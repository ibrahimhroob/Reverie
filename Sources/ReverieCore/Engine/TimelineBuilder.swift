import Foundation
import AVFoundation

public struct BuiltTimeline: @unchecked Sendable {
    public let composition: AVMutableComposition
    public let videoComposition: AVMutableVideoComposition
    public let audioMix: AVMutableAudioMix
    public let store: RenderStore
    public let duration: Double
    let audioClipTracks: [String: CMPersistentTrackID]
    /// Clips whose media couldn't be loaded.
    public let missing: [String]
}

public enum RenderPurpose: Sendable {
    case preview(maxHeight: Int)
    case export(width: Int, height: Int, tenBit: Bool)
}

/// Compiles a `Project` into AVFoundation objects.
public enum TimelineBuilder {
    /// The parts of a project that need a rebuild when they change. Everything else updates live.
    public struct Structure: Hashable {
        struct Item: Hashable { var id: String; var asset: String?; var start, duration, sourceIn, speed: Double; var reversed, freeze, enabled: Bool; var fx: AudioFX; var transition: Transition? }
        var tracks: [[Item]], flags: [[Bool]], fps: Double, width: Int, height: Int
    }
    public static func structure(_ p: Project) -> Structure {
        Structure(tracks: p.tracks.map { t in t.clips.map { Structure.Item(id: $0.id, asset: $0.assetID, start: $0.start, duration: $0.duration, sourceIn: $0.sourceIn, speed: $0.speed, reversed: $0.reversed, freeze: $0.freeze, enabled: $0.enabled, fx: $0.audioFX, transition: $0.transitionIn) } },
                  flags: p.tracks.map { [$0.hidden, $0.kind == .video] }, fps: p.settings.fps, width: p.settings.width, height: p.settings.height)
    }

    private static let scale: CMTimeScale = 705_600_000   // divisible by every common frame and sample rate
    static func time(_ s: Double) -> CMTime { CMTime(value: CMTimeValue((s * Double(scale)).rounded()), timescale: scale) }

    private struct Placed { var target: CMTimeRange; var source: CMTimeRange; var url: URL; var track: CMPersistentTrackID }

    /// Hands out composition tracks so clips that overlap never share one, using as few tracks (decoders) as possible.
    private struct Lanes {
        var lanes: [[Placed]] = []
        mutating func add(_ parts: [Placed]) -> Int {
            guard let first = parts.first else { return -1 }
            let i = lanes.firstIndex { $0.last.map { CMTimeCompare($0.target.end, first.target.start) <= 0 } ?? true } ?? lanes.count
            if i == lanes.count { lanes.append([]) }
            lanes[i] += parts
            return i
        }
    }

    public static func build(_ project: Project, purpose: RenderPurpose) async throws -> BuiltTimeline {
        let comp = AVMutableComposition()
        let fd = project.settings.frameDuration
        func grid(_ t: Double) -> CMTime { CMTimeMultiply(fd, multiplier: Int32((t / fd.seconds).rounded())) }
        let duration = max(project.duration, fd.seconds)
        var missing: [String] = [], images: [String: URL] = [:]
        var layers: [RenderLayer] = [], laneOf: [String: Int] = [:]
        var video = Lanes(), audio = Lanes(), audioLane: [(clip: Clip, track: Track, lane: Int)] = []
        let highQuality: Bool
        if case .export = purpose { highQuality = true } else { highQuality = false }

        // ---- Video layers, bottom to top ----
        struct Pending { var layerIndex: Int; var parts: [Placed] }
        var pending: [Pending] = []
        for track in project.videoTracks where !track.hidden {
            let clips = track.clips.filter(\.enabled)
            // The whole frames a transition covers, worked out once per cut so both clips use the same ones. Rounding each
            // clip's own times could put them a frame apart, and the track below would show between two sliding pictures.
            // Starting between two frames would let the incoming shot show at full strength for one frame before its fade.
            func joins(_ i: Int) -> (kind: TransitionKind, start: CMTime, end: CMTime)? {
                guard i > 0, i < clips.count, let tr = clips[i].transitionIn, tr.duration > 0, abs(clips[i].start - clips[i - 1].end) < project.frame * 0.5 else { return nil }
                let length = min(tr.duration, clips[i - 1].duration * 0.9, clips[i].duration * 0.9)
                let frames = max(1, Int32((length / fd.seconds).rounded())), first = Int32((clips[i].start / fd.seconds).rounded()) - frames / 2
                return (tr.kind, CMTimeMultiply(fd, multiplier: first), CMTimeMultiply(fd, multiplier: first + frames))
            }
            for (i, clip) in clips.enumerated() {
                let inT = joins(i), outT = joins(i + 1)
                let start = inT?.start ?? grid(clip.start), end = outT?.end ?? grid(clip.end)
                guard CMTimeCompare(end, start) > 0 else { continue }
                var layer = RenderLayer(clipID: clip.id, span: TimeSpan(start.seconds, end.seconds))
                if let inT { layer.transitionIn = (inT.kind, TimeSpan(inT.start.seconds, inT.end.seconds)) }
                if let outT { layer.transitionOut = (outT.kind, TimeSpan(outT.start.seconds, outT.end.seconds)) }
                if let id = clip.assetID {
                    guard let asset = project.asset(id), asset.exists else { missing.append(clip.id); continue }
                    if asset.kind == .image { images[clip.id] = asset.url; layer.imageKey = clip.id }
                    else if clip.freeze {
                        guard let still = try? await DerivedMedia.shared.still(asset.url, at: clip.sourceIn) else { missing.append(clip.id); continue }
                        images[clip.id] = still; layer.imageKey = clip.id
                    } else {
                        var url = asset.url, sourceIn = clip.sourceIn
                        if clip.reversed {
                            if highQuality { url = try await DerivedMedia.shared.reversed(asset.url) }
                            else if let r = DerivedMedia.shared.reversedIfReady(asset.url) { url = r }
                            if url != asset.url { sourceIn = max(0, asset.duration - clip.sourceIn - clip.sourceDuration) }
                        }
                        guard let src = try? await MediaStore.shared.source(url), let v = src.video else { missing.append(clip.id); continue }
                        layer.naturalSize = src.naturalSize
                        layer.preferred = src.transform
                        // A tiny nudge keeps rounding from landing on the previous source frame.
                        let nudge = min(0.002, 0.1 / max(1, asset.fps))
                        let parts = segments(url, v.trackID, src.videoRange, from: sourceIn + nudge - (clip.start - start.seconds) * clip.speed, speed: clip.speed, start: start, end: end, sourceFrame: 1 / max(1, asset.fps))
                        guard !parts.isEmpty else { missing.append(clip.id); continue }
                        pending.append(Pending(layerIndex: layers.count, parts: parts))
                    }
                }
                layers.append(layer)
            }
        }
        for p in pending.sorted(by: { CMTimeCompare($0.parts[0].target.start, $1.parts[0].target.start) < 0 }) { laneOf[layers[p.layerIndex].clipID] = video.add(p.parts) }

        // ---- Audio ----
        let soloed = project.audioTracks.contains(where: \.solo)
        var audioParts: [(Clip, Track, [Placed])] = []
        for track in project.audioTracks {
            guard !track.muted || soloed else { continue }
            if soloed && !track.solo { continue }
            for clip in track.clips where clip.enabled && !clip.freeze {
                guard let asset = project.asset(clip.assetID), asset.exists else { missing.append(clip.id); continue }
                var url = asset.url, sourceIn = clip.sourceIn
                if !clip.audioFX.isIdentity {
                    if highQuality { url = try await DerivedMedia.shared.processed(asset.url, clip.audioFX) }
                    else if let r = DerivedMedia.shared.processedIfReady(asset.url, clip.audioFX) { url = r }
                }
                if clip.reversed {
                    if highQuality { url = try await DerivedMedia.shared.reversedAudio(url) } else if let r = DerivedMedia.shared.reversedAudioIfReady(url) { url = r } else { continue }
                    sourceIn = max(0, asset.duration - clip.sourceIn - clip.sourceDuration)
                }
                guard let src = try? await MediaStore.shared.source(url), let a = src.audio else { continue }
                let parts = segments(url, a.trackID, src.audioRange, from: sourceIn, speed: clip.speed, start: grid(clip.start), end: grid(clip.end), sourceFrame: nil)
                if !parts.isEmpty { audioParts.append((clip, track, parts)) }
            }
        }
        for (clip, track, parts) in audioParts.sorted(by: { CMTimeCompare($0.2[0].target.start, $1.2[0].target.start) < 0 }) { audioLane.append((clip, track, audio.add(parts))) }

        // ---- Composition tracks ----
        func commit(_ lanes: Lanes, _ type: AVMediaType) throws -> [CMPersistentTrackID] {
            try lanes.lanes.map { parts in
                guard let t = comp.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid) else { throw ReverieError("Couldn't create a \(type.rawValue) track") }
                var segs: [AVCompositionTrackSegment] = [], cursor = CMTime.zero
                for p in parts {
                    if CMTimeCompare(p.target.start, cursor) > 0 { segs.append(AVCompositionTrackSegment(timeRange: CMTimeRange(start: cursor, end: p.target.start))) }
                    segs.append(AVCompositionTrackSegment(url: p.url, trackID: p.track, sourceTimeRange: p.source, targetTimeRange: p.target))
                    cursor = p.target.end
                }
                try t.validateSegments(segs)
                t.segments = segs
                return t.trackID
            }
        }
        // The filler gives the timeline its full length, so titles and gaps with no footage still render.
        let filler = try await Filler.url()
        let fillerSource = try await MediaStore.shared.source(filler)
        let ft = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)!
        let total = grid(duration)
        ft.segments = [AVCompositionTrackSegment(url: filler, trackID: fillerSource.video!.trackID, sourceTimeRange: CMTimeRange(start: .zero, duration: fillerSource.videoRange.duration), targetTimeRange: CMTimeRange(start: .zero, duration: total))]
        let videoIDs = try commit(video, .video), audioIDs = try commit(audio, .audio)
        for i in layers.indices { if let lane = laneOf[layers[i].clipID] { layers[i].trackID = videoIDs[lane] } }

        // ---- Video composition ----
        let store = RenderStore(project, images: images, highQuality: highQuality)
        let vc = AVMutableVideoComposition()
        vc.frameDuration = fd
        vc.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        vc.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        vc.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
        switch purpose {
        case .preview(let maxHeight):
            let s = min(1, Double(maxHeight) / Double(min(project.settings.height, project.settings.width)))
            vc.renderSize = CGSize(width: even(Double(project.settings.width) * s), height: even(Double(project.settings.height) * s))
            vc.customVideoCompositorClass = TimelineCompositor.self
        case .export(let w, let h, let ten):
            vc.renderSize = CGSize(width: even(Double(w)), height: even(Double(h)))
            vc.customVideoCompositorClass = ten ? ExportCompositor10.self : ExportCompositor8.self
        }
        vc.instructions = instructions(layers, total: total, frameDuration: fd, store: store)

        var clipTracks: [String: CMPersistentTrackID] = [:]
        for a in audioLane { clipTracks[a.clip.id] = audioIDs[a.lane] }
        return BuiltTimeline(composition: comp, videoComposition: vc, audioMix: mix(project, clipTracks), store: store, duration: duration, audioClipTracks: clipTracks, missing: missing)
    }

    static func even(_ v: Double) -> Double { max(16, (v / 2).rounded() * 2) }

    /// One media segment, plus held edge frames where a transition reaches past the available media.
    private static func segments(_ url: URL, _ track: CMPersistentTrackID, _ available: CMTimeRange, from: Double, speed: Double, start: CMTime, end: CMTime, sourceFrame: Double?) -> [Placed] {
        let lo = available.start.seconds, hi = available.end.seconds
        let length = (end - start).seconds, s0 = lo + from, s1 = s0 + length * speed
        let a = max(lo, s0), b = min(hi, s1)
        guard b > a + 1e-4 else { return [] }
        let headHold = (a - s0) / speed, tailHold = (s1 - b) / speed
        var out: [Placed] = [], t0 = start, t1 = end
        if let f = sourceFrame, headHold > 1e-3 {
            let edge = start + time(headHold)
            out.append(Placed(target: CMTimeRange(start: start, end: edge), source: CMTimeRange(start: time(lo), duration: time(min(f, hi - lo))), url: url, track: track))
            t0 = edge
        } else if sourceFrame == nil, headHold > 1e-3 { t0 = start + time(headHold) }
        var tail: Placed?
        if tailHold > 1e-3 {
            let edge = end - time(tailHold)
            if let f = sourceFrame { tail = Placed(target: CMTimeRange(start: edge, end: end), source: CMTimeRange(start: time(max(lo, hi - f)), end: time(hi)), url: url, track: track) }
            t1 = edge
        }
        if CMTimeCompare(t1, t0) > 0 { out.append(Placed(target: CMTimeRange(start: t0, end: t1), source: CMTimeRange(start: time(a), end: time(b)), url: url, track: track)) }
        if let tail { out.append(tail) }
        return out
    }

    /// One instruction per stretch of timeline where the set of visible layers is constant.
    private static func instructions(_ layers: [RenderLayer], total: CMTime, frameDuration fd: CMTime, store: RenderStore) -> [TimelineInstruction] {
        let f = fd.seconds, last = Int((total.seconds / f).rounded())
        func index(_ t: Double) -> Int { Int((t / f).rounded()).clamped(0, last) }
        func at(_ i: Int) -> CMTime { CMTimeMultiply(fd, multiplier: Int32(i)) }
        var edges: Set<Int> = [0, last], opens: [Int: [Int]] = [:]
        for (i, l) in layers.enumerated() {
            edges.insert(index(l.span.start)); edges.insert(index(l.span.end))
            opens[index(l.span.start), default: []].append(i)
        }
        let sorted = edges.sorted()
        var active = Set<Int>(), out: [TimelineInstruction] = []
        out.reserveCapacity(sorted.count)
        for (a, b) in zip(sorted, sorted.dropFirst()) {
            active = active.filter { index(layers[$0].span.end) > a }
            active.formUnion((opens[a] ?? []).filter { index(layers[$0].span.end) > a })
            out.append(TimelineInstruction(range: CMTimeRange(start: at(a), end: at(b)), layers: active.sorted().map { layers[$0] }, store: store))
        }
        return out
    }

    // MARK: Audio mix

    /// Rebuilt on its own when only levels change, so volume edits are heard immediately.
    public static func mix(_ project: Project, _ clipTracks: [String: CMPersistentTrackID]) -> AVMutableAudioMix {
        var params: [CMPersistentTrackID: AVMutableAudioMixInputParameters] = [:]
        for track in project.audioTracks {
            for clip in track.clips {
                guard let id = clipTracks[clip.id] else { continue }
                let p = params[id] ?? {
                    let p = AVMutableAudioMixInputParameters()
                    p.trackID = id
                    p.audioTimePitchAlgorithm = .spectral
                    params[id] = p
                    return p
                }()
                ramps(clip, gain: clip.muted ? 0 : track.volume * project.settings.masterVolume, p)
            }
        }
        let m = AVMutableAudioMix()
        m.inputParameters = Array(params.values)
        return m
    }

    static func level(_ c: Clip, at local: Double) -> Double {
        var v = c.value(.volume, at: local, base: c.volume)
        // Equal-power fades avoid the dip that linear ramps give when clips overlap.
        if c.fadeIn > 0, local < c.fadeIn { v *= sin((local / c.fadeIn).clamped(0, 1) * .pi / 2) }
        if c.fadeOut > 0, c.duration - local < c.fadeOut { v *= sin(((c.duration - local) / c.fadeOut).clamped(0, 1) * .pi / 2) }
        return v
    }

    private static func ramps(_ c: Clip, gain: Double, _ p: AVMutableAudioMixInputParameters) {
        let keys = c.keyframes[AnimProperty.volume.rawValue] ?? []
        guard c.fadeIn > 0 || c.fadeOut > 0 || !keys.isEmpty else { p.setVolume(Float(c.volume * gain), at: time(c.start)); return }
        var cuts: Set<Double> = [0, c.duration]
        func subdivide(_ a: Double, _ b: Double, _ n: Int) { for i in 0...n { let t = a + (b - a) * Double(i) / Double(n); if t >= 0, t <= c.duration { cuts.insert(t) } } }
        if c.fadeIn > 0 { subdivide(0, min(c.fadeIn, c.duration), 8) }
        if c.fadeOut > 0 { subdivide(max(0, c.duration - c.fadeOut), c.duration, 8) }
        for (a, b) in zip(keys, keys.dropFirst()) { subdivide(a.time, b.time, a.easing == .linear || a.value == b.value ? 1 : 6) }
        for k in keys where k.time > 0 && k.time < c.duration { cuts.insert(k.time) }
        let pts = cuts.sorted()
        for (a, b) in zip(pts, pts.dropFirst()) where b - a > 1e-5 {
            p.setVolumeRamp(fromStartVolume: Float(level(c, at: a) * gain), toEndVolume: Float(level(c, at: b - 1e-7) * gain), timeRange: CMTimeRange(start: time(c.start + a), end: time(c.start + b)))
        }
    }
}

/// A tiny black clip stretched under the whole timeline.
enum Filler {
    private static let lock = Locked<Task<URL, Error>?>(nil)
    static func url() async throws -> URL {
        let task = lock.with { t -> Task<URL, Error> in
            if let t { return t }
            let new = Task { try await make() }
            t = new
            return new
        }
        let url = try await task.value
        if FileManager.default.fileExists(atPath: url.path) { return url }
        // The cache was cleared while the app was running.
        lock.with { $0 = nil }
        return try await self.url()
    }
    private static func make() async throws -> URL {
        let out = Paths.cacheFile("engine", "filler-v2.mov")
        if FileManager.default.fileExists(atPath: out.path) { return out }
        let tmp = out.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".mov")
        let w = try AVAssetWriter(outputURL: tmp, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 128, AVVideoHeightKey: 128])
        let ad = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        w.add(input)
        guard w.startWriting() else { throw w.error ?? ReverieError("Couldn't create the filler clip") }
        w.startSession(atSourceTime: .zero)
        for i in 0..<2 {
            var pb: CVPixelBuffer?
            CVPixelBufferCreate(nil, 128, 128, kCVPixelFormatType_32BGRA, nil, &pb)
            CVPixelBufferLockBaseAddress(pb!, [])
            memset(CVPixelBufferGetBaseAddress(pb!), 0, CVPixelBufferGetDataSize(pb!))
            CVPixelBufferUnlockBaseAddress(pb!, [])
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
            ad.append(pb!, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: 1))
        }
        input.markAsFinished()
        w.endSession(atSourceTime: CMTime(value: 2, timescale: 1))
        await w.finishWriting()
        guard w.status == .completed else { throw w.error ?? ReverieError("Couldn't create the filler clip") }
        try? FileManager.default.moveItem(at: tmp, to: out)
        return out
    }
}
