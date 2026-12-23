import Foundation

public struct ToolOutput: Sendable {
    public var text: String
    public var images: [Data] = []   // JPEG
    public var isError = false
    public init(_ text: String, images: [Data] = [], isError: Bool = false) { self.text = text; self.images = images; self.isError = isError }
    public init(_ json: JSONValue) { text = json.text() }
}

public struct Tool: Sendable {
    public let name: String
    public let title: String
    public let description: String
    public let schema: JSONValue
    public let readOnly: Bool
    let run: @MainActor @Sendable (EditorSession, Args) async throws -> ToolOutput
}

/// Compact builders for the JSON Schema subset both providers accept.
enum S {
    static func obj(_ p: [String: JSONValue], _ required: [String] = []) -> JSONValue {
        ["type": "object", "properties": .object(p), "required": .array(required.map { .string($0) }), "additionalProperties": false]
    }
    static func str(_ d: String) -> JSONValue { ["type": "string", "description": .string(d)] }
    static func num(_ d: String, _ lo: Double? = nil, _ hi: Double? = nil) -> JSONValue {
        var v: JSONValue = ["type": "number", "description": .string(d)]
        if let lo { v["minimum"] = .number(lo) }
        if let hi { v["maximum"] = .number(hi) }
        return v
    }
    static func int(_ d: String, _ lo: Int, _ hi: Int) -> JSONValue { ["type": "integer", "description": .string(d), "minimum": .int(lo), "maximum": .int(hi)] }
    static func bool(_ d: String) -> JSONValue { ["type": "boolean", "description": .string(d)] }
    static func oneOf(_ v: [String], _ d: String) -> JSONValue { ["type": "string", "enum": .array(v.map { .string($0) }), "description": .string(d)] }
    static func list(_ item: JSONValue, _ d: String) -> JSONValue { ["type": "array", "items": item, "description": .string(d)] }
    static let ids = list(["type": "string"], "Clip ids from get_project")
}

/// Checks model-written arguments before a tool runs, since streamed tool input isn't validated by the API.
public enum SchemaCheck {
    public static func problems(_ v: JSONValue, _ s: JSONValue, _ path: String = "") -> [String] {
        let at = path.isEmpty ? "arguments" : path
        switch s["type"]?.string {
        case "object":
            guard let o = v.object else { return ["\(at) must be an object"] }
            let props = s["properties"]?.object ?? [:]
            var out = (s["required"]?.array ?? []).compactMap(\.string).filter { o[$0] == nil || o[$0]!.isNull }.map { "missing '\(path.isEmpty ? $0 : path + "." + $0)'" }
            for (k, x) in o {
                guard let p = props[k] else { out.append("unknown field '\(k)' (expected: \(props.keys.sorted().joined(separator: ", ")))"); continue }
                if !x.isNull { out += problems(x, p, path.isEmpty ? k : path + "." + k) }
            }
            return out
        case "array":
            guard let a = v.array, let item = s["items"] else { return ["\(at) must be a list"] }
            return a.enumerated().flatMap { problems($0.element, item, "\(at)[\($0.offset)]") }
        case "string":
            guard let x = v.string else { return ["\(at) must be text"] }
            if let e = s["enum"]?.array, !e.contains(.string(x)) { return ["\(at) must be one of: \(e.compactMap(\.string).joined(separator: ", "))"] }
        case "number", "integer":
            guard let x = v.double, x.isFinite else { return ["\(at) must be a number"] }
            if s["type"]?.string == "integer", x != x.rounded() { return ["\(at) must be a whole number"] }
            if let lo = s["minimum"]?.double, x < lo { return ["\(at) must be at least \(lo.r3.text())"] }
            if let hi = s["maximum"]?.double, x > hi { return ["\(at) must be at most \(hi.r3.text())"] }
        case "boolean": if v.bool == nil { return ["\(at) must be true or false"] }
        default: break
        }
        return []
    }
}

/// Typed access to arguments that already passed `SchemaCheck`.
struct Args: Sendable {
    let raw: JSONValue
    func has(_ k: String) -> Bool { raw[k].map { !$0.isNull } ?? false }
    func num(_ k: String) -> Double? { raw[k]?.double }
    func str(_ k: String) -> String? { raw[k]?.string }
    func bool(_ k: String) -> Bool? { raw[k]?.bool }
    func int(_ k: String) -> Int? { raw[k]?.int }
    func strings(_ k: String) -> [String] { raw[k]?.array?.compactMap(\.string) ?? [] }
    func items(_ k: String) -> [Args] { raw[k]?.array?.map { Args(raw: $0) } ?? [] }
    func obj(_ k: String) -> Args? { raw[k]?.object != nil ? Args(raw: raw[k]!) : nil }
    func color(_ k: String) throws -> RGBA? {
        guard let s = str(k) else { return nil }
        guard let c = RGBA(hex: s) else { throw ReverieError("'\(s)' isn't a colour. Use #RRGGBB or #RRGGBBAA.") }
        return c
    }
}
