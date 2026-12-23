import Foundation
import CoreGraphics

/// Where a clip's picture sits on the canvas, for on-screen handles. Canvas units, y down.
public struct LayerBox: Equatable, Sendable {
    public var center: CGPoint
    public var size: CGSize
    public var rotation: Double
    public func contains(_ p: CGPoint) -> Bool {
        let a = -rotation * .pi / 180, dx = p.x - center.x, dy = p.y - center.y
        return abs(dx * cos(a) - dy * sin(a)) <= size.width / 2 && abs(dx * sin(a) + dy * cos(a)) <= size.height / 2
    }
}

extension Project {
    public func box(of clip: Clip, at time: Double) -> LayerBox? {
        let W = Double(settings.width), H = Double(settings.height), local = (time - clip.start).clamped(0, clip.duration)
        var base = CGSize(width: W, height: H)
        switch clip.content {
        case .media(let id):
            guard let a = asset(id), a.width > 0, a.height > 0 else { return nil }
            let sx = W / Double(a.width), sy = H / Double(a.height)
            if clip.transform.fit != .stretch { let k = clip.transform.fit == .fit ? min(sx, sy) : max(sx, sy); base = CGSize(width: Double(a.width) * k, height: Double(a.height) * k) }
        case .text(let t):
            base = TextRenderer.shared.measure(t, canvas: settings.size)
            guard base.width > 0 else { return nil }
        case .solid: break
        case .adjustment: return nil
        }
        let t = clip.transform, c = clip.crop
        let s = clip.value(.scale, at: local, base: t.scale), r = clip.value(.rotation, at: local, base: t.rotation), a = r * .pi / 180
        let fw = base.width * s, fh = base.height * s, ox = (c.left - c.right) / 2 * fw, oy = (c.top - c.bottom) / 2 * fh
        return LayerBox(center: CGPoint(x: W / 2 + clip.value(.x, at: local, base: t.x) * W + ox * cos(a) - oy * sin(a), y: H / 2 + clip.value(.y, at: local, base: t.y) * H + ox * sin(a) + oy * cos(a)),
                        size: CGSize(width: fw * max(0.001, 1 - c.left - c.right), height: fh * max(0.001, 1 - c.top - c.bottom)), rotation: r)
    }

    /// Topmost visible clip under a canvas point.
    public func clip(at p: CGPoint, time: Double) -> Clip? {
        for t in videoTracks.reversed() where !t.hidden && !t.locked {
            if let c = t.clips.first(where: { $0.enabled && time >= $0.start && time < $0.end }), let b = box(of: c, at: time), b.contains(p) { return c }
        }
        return nil
    }
}
