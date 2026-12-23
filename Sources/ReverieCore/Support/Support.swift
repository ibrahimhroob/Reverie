import Foundation
import CryptoKit
import os

public struct ReverieError: LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

public enum Log {
    public static let engine = Logger(subsystem: "app.reverie", category: "engine")
    public static let ai = Logger(subsystem: "app.reverie", category: "ai")
    public static let app = Logger(subsystem: "app.reverie", category: "app")
}

public enum Paths {
    static func ensure(_ url: URL) -> URL {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    public static var cache: URL {
        if let override = ProcessInfo.processInfo.environment["REVERIE_CACHE_DIR"] { return ensure(URL(fileURLWithPath: override)) }
        return ensure(FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Reverie"))
    }
    public static var support: URL {
        if let override = ProcessInfo.processInfo.environment["REVERIE_SUPPORT_DIR"] { return ensure(URL(fileURLWithPath: override)) }
        return ensure(FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Reverie"))
    }
    public static var projects: URL { ensure(support.appendingPathComponent("Projects")) }
    public static func cacheFile(_ folder: String, _ name: String) -> URL { ensure(cache.appendingPathComponent(folder)).appendingPathComponent(name) }

    /// Identity of a file's contents that is cheap to compute: path, size and modification date.
    public static func fingerprint(_ url: URL, extra: String = "") -> String {
        let path = url.resolvingSymlinksInPath().path
        let a = try? FileManager.default.attributesOfItem(atPath: path)
        let size = (a?[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = (a?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let digest = SHA256.hash(data: Data("\(path)|\(size)|\(mtime)|\(extra)".utf8))
        return digest.prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    /// Returns `url`, or `name 2.ext`, `name 3.ext`... so an existing file is never overwritten.
    public static func unused(_ url: URL) -> URL {
        guard FileManager.default.fileExists(atPath: url.path) else { return url }
        let dir = url.deletingLastPathComponent(), ext = url.pathExtension, stem = url.deletingPathExtension().lastPathComponent
        for i in 2... {
            let c = dir.appendingPathComponent("\(stem) \(i)").appendingPathExtension(ext)
            if !FileManager.default.fileExists(atPath: c.path) { return c }
        }
        return url
    }
}

/// Minimal lock-protected box for state shared with render and audio threads.
public final class Locked<Value>: @unchecked Sendable {
    private var value: Value
    private let lock = OSAllocatedUnfairLock()
    public init(_ value: Value) { self.value = value }
    @discardableResult
    public func with<R>(_ body: (inout Value) throws -> R) rethrows -> R {
        lock.lock(); defer { lock.unlock() }
        return try body(&value)
    }
    public var current: Value { with { $0 } }
}

public enum NewID {
    private static let alphabet = Array("abcdefghjkmnpqrstuvwxyz23456789")
    public static func make(_ prefix: String) -> String { prefix + "_" + String((0..<7).map { _ in alphabet.randomElement()! }) }
}

public func formatTime(_ s: Double, fps: Double? = nil) -> String {
    let t = max(0, s.isFinite ? s : 0)
    let h = Int(t) / 3600, m = Int(t) / 60 % 60, sec = Int(t) % 60
    let tail: String
    if let fps { tail = String(format: "%02d", min(Int(fps.rounded()) - 1, Int((t - t.rounded(.down)) * fps + 0.001))) }
    else { tail = String(format: "%02d", Int((t - t.rounded(.down)) * 100)) }
    return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) + ":" + tail : String(format: "%02d:%02d", m, sec) + ":" + tail
}

/// Short form for labels: 0:12, 4:05, 1:02:03.
public func formatClock(_ s: Double) -> String {
    let t = Int(max(0, s.isFinite ? s.rounded() : 0))
    return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60) : String(format: "%d:%02d", t / 60, t % 60)
}

extension Comparable {
    public func clamped(_ lo: Self, _ hi: Self) -> Self { min(max(self, lo), hi) }
}
