import Foundation
import Network

/// Model Context Protocol endpoint, so Claude Code, Claude Desktop and other local AI apps can edit the open project.
@MainActor
public final class MCPHandler {
    let session: EditorSession
    private let run: ToolRunner
    public init(_ session: EditorSession, run: ToolRunner? = nil) {
        self.session = session
        self.run = run ?? { c in await EditorTools.run(c.name, c.arguments ?? [:], in: session) }
    }

    /// Handles one JSON-RPC message. Notifications return nil.
    public func handle(_ m: JSONValue) async -> JSONValue? {
        guard let method = m["method"]?.string else { return nil }
        guard let id = m["id"], !id.isNull else { return nil }
        func ok(_ r: JSONValue) -> JSONValue { ["jsonrpc": "2.0", "id": id, "result": r] }
        func fail(_ code: Int, _ msg: String) -> JSONValue { ["jsonrpc": "2.0", "id": id, "error": ["code": .int(code), "message": .string(msg)]] }
        switch method {
        case "initialize":
            let known = ["2025-03-26", "2025-06-18", "2025-11-25"], asked = m["params"]?["protocolVersion"]?.string ?? ""
            return ok(["protocolVersion": .string(known.contains(asked) ? asked : known.last!), "capabilities": ["tools": ["listChanged": false]],
                       "serverInfo": ["name": "reverie", "title": "Reverie", "version": "1.0.0"], "instructions": .string(EditorTools.instructions)])
        case "ping": return ok([:])
        case "tools/list":
            return ok(["tools": .array(EditorTools.all.map { ["name": .string($0.name), "title": .string($0.title), "description": .string($0.description), "inputSchema": $0.schema, "annotations": ["readOnlyHint": .bool($0.readOnly), "openWorldHint": false], "_meta": ["anthropic/maxResultSizeChars": 300_000]] })])
        case "tools/call":
            guard let name = m["params"]?["name"]?.string else { return fail(-32602, "Missing tool name") }
            let args = m["params"]?["arguments"] ?? [:]
            let r = await run(ToolCall(id: UUID().uuidString, name: name, arguments: args, rawArguments: args.text()))
            var content: [JSONValue] = [["type": "text", "text": .string(r.text)]]
            content += r.images.map { ["type": "image", "data": .string($0.base64EncodedString()), "mimeType": "image/jpeg"] }
            return ok(["content": .array(content), "isError": .bool(r.isError)])
        default: return fail(-32601, "Method not found: \(method)")
        }
    }
}

/// Loopback-only HTTP transport. Requests need the access token, and browser pages are refused, so other sites
/// and other machines can't reach the editor.
public final class MCPServer: @unchecked Sendable {
    public static let defaultPort: UInt16 = 7423
    /// 0 until started when the system chooses the port.
    public private(set) var port: UInt16
    public let token: String
    private let handler: MCPHandler
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "app.reverie.mcp")

    @MainActor public init(session: EditorSession, port: UInt16 = MCPServer.defaultPort, token: String? = nil, run: ToolRunner? = nil) {
        handler = MCPHandler(session, run: run)
        self.port = port
        self.token = token ?? Self.savedToken()
    }

    static var tokenFile: URL { Paths.support.appendingPathComponent("mcp-token") }
    /// Created once with owner-only permissions.
    public static func savedToken() -> String {
        if let t = try? String(contentsOf: tokenFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines), t.count >= 32 { return t }
        var bytes = [UInt8](repeating: 0, count: 24)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let t = bytes.map { String(format: "%02x", $0) }.joined()
        FileManager.default.createFile(atPath: tokenFile.path, contents: Data(t.utf8), attributes: [.posixPermissions: 0o600])
        return t
    }
    public var url: String { "http://127.0.0.1:\(port)/mcp" }
    public var claudeCommand: String { "claude mcp add --transport http reverie \(url) --header \"Authorization: Bearer \(token)\"" }

    public func start() async throws {
        let p = NWParameters.tcp
        p.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port)!)
        p.allowLocalEndpointReuse = true
        let l = try NWListener(using: p)
        listener = l
        l.newConnectionHandler = { [weak self] c in guard let self else { return }; c.start(queue: queue); read(c, Data()) }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let once = Locked(false)
            l.stateUpdateHandler = { s in
                switch s {
                case .ready:
                    if let p = l.port?.rawValue { self.port = p }
                    if once.with({ let f = !$0; $0 = true; return f }) { cont.resume() }
                case .failed(let e): if once.with({ let f = !$0; $0 = true; return f }) { cont.resume(throwing: ReverieError("Couldn't open port \(self.port): \(e.localizedDescription)")) }
                default: break
                }
            }
            l.start(queue: queue)
        }
    }
    public func stop() { listener?.cancel(); listener = nil }

    private func read(_ c: NWConnection, _ buffer: Data) {
        if let r = parse(buffer) {
            switch r {
            case .success(let (head, body, used)):
                Task {
                    let reply = await respond(head, body)
                    c.send(content: reply, completion: .contentProcessed { [weak self] e in if e == nil { self?.queue.async { self?.read(c, Data(buffer.dropFirst(used))) } } else { c.cancel() } })
                }
            case .failure: c.send(content: Self.http(400, nil), completion: .contentProcessed { _ in c.cancel() })
            }
            return
        }
        guard buffer.count < 32 << 20 else { return c.cancel() }
        c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] d, _, done, e in
            guard let self, let d, !d.isEmpty, e == nil else { return c.cancel() }
            read(c, buffer + d)
            _ = done
        }
    }

    struct Head { var method: String; var path: String; var headers: [String: String] }

    /// nil while the request is still incomplete.
    private func parse(_ d: Data) -> Result<(Head, Data, Int), ReverieError>? {
        guard let split = d.range(of: Data("\r\n\r\n".utf8)) else { return d.count > 65_536 ? .failure(ReverieError("header too large")) : nil }
        let lines = String(decoding: d[d.startIndex..<split.lowerBound], as: UTF8.self).components(separatedBy: "\r\n"), first = lines[0].split(separator: " ")
        guard first.count == 3 else { return .failure(ReverieError("bad request")) }
        var h: [String: String] = [:]
        for l in lines.dropFirst() { if let i = l.firstIndex(of: ":") { h[l[..<i].lowercased()] = l[l.index(after: i)...].trimmingCharacters(in: .whitespaces) } }
        guard h["transfer-encoding"] == nil, let n = Int(h["content-length"] ?? "0"), (0...(32 << 20)).contains(n) else { return .failure(ReverieError("bad length")) }
        let start = split.upperBound
        guard d.endIndex - start >= n else { return nil }
        return .success((Head(method: String(first[0]), path: String(first[1]), headers: h), Data(d[start..<(start + n)]), start - d.startIndex + n))
    }

    private func respond(_ h: Head, _ body: Data) async -> Data {
        let host = (h.headers["host"] ?? "").split(separator: ":").first.map(String.init) ?? ""
        guard host == "127.0.0.1" || host == "localhost", h.headers["origin"] == nil else { return Self.http(403, nil) }
        let given = Array((h.headers["authorization"] ?? "").utf8), want = Array("Bearer \(token)".utf8)
        guard given.count == want.count, zip(given, want).reduce(0, { $0 | ($1.0 ^ $1.1) }) == 0 else { return Self.http(401, ["error": "Missing or wrong access token"]) }
        guard h.path == "/mcp" else { return Self.http(404, nil) }
        guard h.method == "POST" else { return Self.http(405, nil) }
        guard let m = try? JSONValue.parse(body) else { return Self.http(400, ["jsonrpc": "2.0", "id": nil, "error": ["code": -32700, "message": "Invalid JSON"]]) }
        guard let r = await handler.handle(m) else { return Self.http(202, nil) }
        return Self.http(200, r)
    }

    static func http(_ status: Int, _ body: JSONValue?) -> Data {
        let names = [200: "OK", 202: "Accepted", 400: "Bad Request", 401: "Unauthorized", 403: "Forbidden", 404: "Not Found", 405: "Method Not Allowed"]
        let d = body?.data() ?? Data()
        return Data("HTTP/1.1 \(status) \(names[status] ?? "")\r\nContent-Type: application/json\r\nContent-Length: \(d.count)\r\n\r\n".utf8) + d
    }
}
