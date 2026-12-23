import Foundation
import AVFoundation
import Observation

/// Plays the open project. Two players take turns: a changed timeline is prepared on the hidden one and swapped in
/// once its first frame is ready, so edits never flash black.
@MainActor @Observable
public final class PlayerEngine {
    public private(set) var isPlaying = false
    public private(set) var rate: Float = 1
    /// Names of clips whose media couldn't be loaded.
    public private(set) var missing: [String] = []
    public private(set) var problem: String?
    public var loops = false
    public var volume: Float = 1 { didSet { for p in players { p.volume = volume } } }
    /// Preview resolution cap. Lower values help with many heavy layers on 4K timelines.
    public var maxHeight = 1080 { didSet { if maxHeight != oldValue { rebuild() } } }

    /// Add this to a view; it holds both video layers.
    @ObservationIgnored public let videoLayer = CALayer()
    /// Called on every displayed frame while playing and after every seek.
    @ObservationIgnored public var onTime: ((Double) -> Void)?

    @ObservationIgnored private let session: EditorSession
    @ObservationIgnored private let players = [AVPlayer(), AVPlayer()]
    @ObservationIgnored private var layers: [AVPlayerLayer] = []
    @ObservationIgnored private var front = 0
    @ObservationIgnored private(set) var built: BuiltTimeline?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var installed = 0
    @ObservationIgnored private var buildTask: Task<Void, Never>?
    @ObservationIgnored private var refreshQueued = false
    @ObservationIgnored private var seekTarget: Double?
    @ObservationIgnored private var seeking = false
    @ObservationIgnored private var observers: [Any] = []

    public init(session: EditorSession) {
        self.session = session
        for (i, p) in players.enumerated() {
            p.actionAtItemEnd = .pause
            p.automaticallyWaitsToMinimizeStalling = false
            let l = AVPlayerLayer(player: p)
            l.videoGravity = .resize
            l.zPosition = i == 0 ? 1 : 0
            layers.append(l); videoLayer.addSublayer(l)
            observers.append(p.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 60), queue: .main) { [weak self] t in
                MainActor.assumeIsolated { self?.tick(i, t.seconds) }
            })
        }
        observers.append(NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: nil, queue: .main) { [weak self] n in
            let item = (n.object as? AVPlayerItem).map(ObjectIdentifier.init)
            MainActor.assumeIsolated { self?.reachedEnd(item) }
        })
        observers.append(NotificationCenter.default.addObserver(forName: DerivedMedia.didFinish, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.rebuild() }
        })
        session.onChange = { [weak self] old, new in self?.changed(old, new) }
        rebuild()
    }

    private var player: AVPlayer { players[front] }
    private var item: AVPlayerItem? { player.currentItem }

    public func layout(_ bounds: CGRect) {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        videoLayer.frame = bounds
        for l in layers { l.frame = CGRect(origin: .zero, size: bounds.size) }
        CATransaction.commit()
    }

    // MARK: Following edits

    private func changed(_ old: Project, _ new: Project) {
        if session.playhead > new.duration { session.playhead = new.duration }
        guard TimelineBuilder.structure(old) == TimelineBuilder.structure(new), let built else { return rebuild() }
        built.store.update(new)
        if Self.levels(old) != Self.levels(new) { item?.audioMix = TimelineBuilder.mix(new, built.audioClipTracks) }
        if !isPlaying, old.videoTracks != new.videoTracks || old.settings != new.settings { refresh() }
    }

    private struct Level: Equatable { var track, volume, fadeIn, fadeOut: Double; var muted: Bool; var keys: [Keyframe] }
    private static func levels(_ p: Project) -> [Level] {
        p.audioTracks.flatMap { t in t.clips.map { Level(track: t.muted ? 0 : t.volume * p.settings.masterVolume, volume: $0.volume, fadeIn: $0.fadeIn, fadeOut: $0.fadeOut, muted: $0.muted, keys: $0.keyframes[AnimProperty.volume.rawValue] ?? []) } }
    }

    /// Redraws the paused frame with current clip parameters.
    public func refresh() {
        guard !refreshQueued, let built else { return }
        refreshQueued = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.016) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.refreshQueued = false
                if self.built?.store === built.store { self.item?.videoComposition = built.videoComposition.mutableCopy() as? AVMutableVideoComposition }
            }
        }
    }

    public func rebuild() {
        generation += 1
        guard buildTask == nil else { return }
        buildTask = Task { [weak self] in
            while let self, self.installed != self.generation {
                let g = self.generation
                do {
                    let b = try await TimelineBuilder.build(self.session.project, purpose: .preview(maxHeight: self.maxHeight))
                    await self.install(b)
                    self.problem = nil
                } catch { self.problem = error.localizedDescription }
                self.installed = g
            }
            self?.buildTask = nil
        }
    }
    /// Waits until the preview matches the project.
    public func settle() async { while let t = buildTask { await t.value }; while seeking || refreshQueued { try? await Task.sleep(for: .milliseconds(5)) } }

    private func install(_ b: BuiltTimeline) async {
        b.store.update(session.project)
        let next = 1 - front, p = players[next]
        let it = AVPlayerItem(asset: b.composition.copy() as! AVComposition)
        it.videoComposition = b.videoComposition
        it.audioMix = TimelineBuilder.mix(session.project, b.audioClipTracks)
        it.audioTimePitchAlgorithm = .spectral
        if let outputs { it.add(outputs[next]) }
        p.replaceCurrentItem(with: it)
        await p.seek(to: time(session.playhead), toleranceBefore: .zero, toleranceAfter: .zero)
        if videoLayer.superlayer != nil {
            // Wait for the hidden layer's first frame, but never hold an edit back for long.
            for _ in 0..<60 where !layers[next].isReadyForDisplay { try? await Task.sleep(for: .milliseconds(5)) }
        }
        if isPlaying {
            await p.seek(to: player.currentTime(), toleranceBefore: .zero, toleranceAfter: .zero)
        } else if abs(p.currentTime().seconds - session.playhead) > session.project.frame / 2 {
            await p.seek(to: time(session.playhead), toleranceBefore: .zero, toleranceAfter: .zero)
        }
        let old = player
        built = b; missing = b.missing
        b.store.update(session.project)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        layers[next].zPosition = 1; layers[front].zPosition = 0
        CATransaction.commit()
        front = next
        old.pause()
        if isPlaying { p.rate = rate }
        // Release the old decoders after the swap is on screen, unless a newer edit is already loading into that player.
        let stale = old.currentItem
        Task {
            try? await Task.sleep(for: .milliseconds(60))
            if old.currentItem === stale { old.replaceCurrentItem(with: nil) }
        }
    }

    // MARK: Transport

    private func time(_ s: Double) -> CMTime {
        let fd = session.project.settings.frameDuration
        return CMTimeMultiply(fd, multiplier: Int32((max(0, s) / fd.seconds).rounded()))
    }

    public func play(rate r: Float = 1) {
        guard session.project.duration > 0 else { return }
        if r > 0, session.playhead >= session.project.duration - session.project.frame * 1.5 { seek(to: 0) }
        rate = r; isPlaying = true
        player.rate = r
    }
    public func pause() {
        guard isPlaying else { return }
        isPlaying = false; rate = 1
        for p in players { p.pause() }
        seek(to: session.project.snap(player.currentTime().seconds))
    }
    public func toggle() { if isPlaying { pause() } else { play() } }
    /// J and L: each press goes faster in that direction, or turns around.
    public func shuttle(_ direction: Float) {
        guard isPlaying else { return play(rate: direction) }
        play(rate: rate * direction > 0 ? max(-8, min(8, rate * 2)) : direction)
    }
    public func step(_ frames: Int) { if isPlaying { pause() }; seek(to: session.playhead + Double(frames) * session.project.frame) }

    /// Frame-exact seek. While dragging, intermediate positions are skipped so the picture keeps up with the pointer.
    public func seek(to s: Double) {
        let t = session.project.snap(s.clamped(0, max(0, session.project.duration)))
        session.playhead = t
        onTime?(t)
        seekTarget = t
        pump()
    }
    private func pump() {
        guard !seeking, let t = seekTarget, item != nil else { return }
        seekTarget = nil; seeking = true
        // The last position shows the last frame rather than the empty instant after it.
        let last = max(0, session.project.duration - session.project.frame)
        player.seek(to: time(min(t, last)), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.seeking = false; self?.pump() } }
        }
    }

    private func tick(_ i: Int, _ t: Double) {
        guard i == front, isPlaying, !seeking, player.rate != 0, t.isFinite else { return }
        if rate < 0, t <= 0.001 { return pause() }
        session.playhead = min(t, session.project.duration)
        onTime?(session.playhead)
    }
    private func reachedEnd(_ id: ObjectIdentifier?) {
        guard isPlaying, let item, ObjectIdentifier(item) == id else { return }
        if loops { seek(to: 0); player.rate = rate; return }
        isPlaying = false; rate = 1
        seek(to: session.project.duration)
    }

    // MARK: Test access

    @ObservationIgnored private var outputs: [AVPlayerItemVideoOutput]?
    /// Lets tests read the frames the player displays.
    func captureFrames() {
        outputs = players.map { _ in AVPlayerItemVideoOutput(pixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]) }
        rebuild()
    }
    func newFrame() -> CVPixelBuffer? {
        guard let o = outputs?[front], o.hasNewPixelBuffer(forItemTime: player.currentTime()) else { return nil }
        return o.copyPixelBuffer(forItemTime: player.currentTime(), itemTimeForDisplay: nil)
    }
}
