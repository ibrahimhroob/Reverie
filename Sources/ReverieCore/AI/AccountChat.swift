import Foundation

typealias TokenUsage = (input: Int, cached: Int, output: Int)
/// Runs one tool the model asked for and returns its answer.
public typealias ToolRunner = @MainActor @Sendable (ToolCall) async -> ToolOutput

/// A conversation held by the provider's own program, signed in with the user's account. That program talks to the
/// model and calls back for each edit; it is started with none of its own tools, so editing the open project is all it can do.
protocol HostedChat: AnyObject, Sendable {
    /// Returns when the whole request is finished. Cancelling the task stops the model but keeps the conversation.
    func send(_ text: String, _ emit: @escaping @Sendable (StreamEvent) -> Void) async throws -> TokenUsage
    func close()
}

/// The request in progress. Whoever takes it out finishes it, so it is always resumed exactly once.
private final class PendingTurn: @unchecked Sendable {
    struct Turn { let id = UUID(); var emit: @Sendable (StreamEvent) -> Void; var done: CheckedContinuation<TokenUsage, Error>; var stopping = false }
    private let turn = Locked<Turn?>(nil)

    func run(_ emit: @escaping @Sendable (StreamEvent) -> Void, start: @escaping @Sendable () -> Void, interrupt: @escaping @Sendable () -> Void, giveUp: @escaping @Sendable () -> Void) async throws -> TokenUsage {
        let stop: @Sendable () -> Void = { [self] in
            guard let id = turn.with({ t -> UUID? in guard t != nil, t?.stopping == false else { return nil }; t?.stopping = true; return t?.id }) else { return }
            interrupt()
            // A program that ignores the request to stop is ended instead.
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) { [self] in
                if let t = turn.with({ t -> Turn? in guard t?.id == id else { return nil }; defer { t = nil }; return t }) { giveUp(); t.done.resume(throwing: CancellationError()) }
            }
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                turn.with { $0 = Turn(emit: emit, done: c) }
                start()
                if Task.isCancelled { stop() }
            }
        } onCancel: { stop() }
    }
    func emit(_ e: StreamEvent) { turn.with { $0?.emit }?(e) }
    func finish(_ r: Result<TokenUsage, Error>) {
        guard let t = turn.with({ t -> Turn? in defer { t = nil }; return t }) else { return }
        if t.stopping { return t.done.resume(throwing: CancellationError()) }
        switch r { case .success(let u): t.done.resume(returning: u); case .failure(let e): t.done.resume(throwing: e) }
    }
}

/// Claude through the user's own Claude Code. Tools reach it over a private loopback server with a one-time token.
final class ClaudeAccountChat: HostedChat, @unchecked Sendable {
    private let program: URL, model: String, effort: String, server: MCPServer, config: URL
    private let turn = PendingTurn()
    private let process = Locked<LineProcess?>(nil)
    private static let toolPrefix = "mcp__reverie__"

    @MainActor init(program: URL, model: String, effort: String, session: EditorSession, run: @escaping ToolRunner) {
        self.program = program; self.model = model; self.effort = effort
        server = MCPServer(session: session, port: 0, token: UUID().uuidString + UUID().uuidString, run: run)
        config = FileManager.default.temporaryDirectory.appendingPathComponent("reverie-\(UUID().uuidString).json")
    }

    private func connect() async throws -> LineProcess {
        if let p = process.with({ $0 }) { return p }
        if server.port == 0 { try await server.start() }
        // Edits such as transcribing or exporting can take minutes, so calls may wait up to an hour. The token is passed in the environment, not in the file.
        let servers: JSONValue = ["mcpServers": ["reverie": ["type": "http", "url": .string(server.url), "headers": ["Authorization": "Bearer ${REVERIE_TOKEN}"], "timeout": 3_600_000]]]
        try servers.data().write(to: config, options: .atomic)
        var args = ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose", "--include-partial-messages", "--no-session-persistence",
                    "--tools", "", "--strict-mcp-config", "--mcp-config", config.path, "--allowedTools", "mcp__reverie", "--permission-mode", "dontAsk",
                    "--setting-sources", "", "--disable-slash-commands", "--effort", effort, "--system-prompt", EditorTools.instructions]
        if !model.isEmpty { args += ["--model", model] }
        let mine = Locked<ObjectIdentifier?>(nil)
        let p = try LineProcess(program, args, environment: ["REVERIE_TOKEN": server.token, "ENABLE_TOOL_SEARCH": "false", "CLAUDE_CODE_MCP_AUTO_BACKGROUND_MS": "0", "MAX_MCP_OUTPUT_TOKENS": "100000", "CLAUDE_CODE_DISABLE_AUTO_MEMORY": "1"],
                                onLine: { [weak self] in self?.receive($0) }, onExit: { [weak self] status, text in
            guard let self else { return }
            process.with { if let c = $0, ObjectIdentifier(c) == mine.with({ $0 }) { $0 = nil } }
            turn.finish(.failure(Self.explain(text.isEmpty ? "Claude Code stopped unexpectedly (\(status))." : String(text.suffix(300)))))
        })
        mine.with { $0 = ObjectIdentifier(p) }
        process.with { $0 = p }
        return p
    }
    func send(_ text: String, _ emit: @escaping @Sendable (StreamEvent) -> Void) async throws -> TokenUsage {
        let p = try await connect()
        return try await turn.run(emit, start: { p.send(["type": "user", "message": ["role": "user", "content": [["type": "text", "text": .string(text)]]]]) },
                                  interrupt: { p.send(["type": "control_request", "request_id": .string(UUID().uuidString), "request": ["subtype": "interrupt"]]) },
                                  giveUp: { [self] in process.with { $0 = nil }; p.close() })
    }
    func close() { process.with { p in p?.close(); p = nil }; server.stop(); try? FileManager.default.removeItem(at: config) }
    deinit { close() }

    private func receive(_ m: JSONValue) {
        switch m["type"]?.string {
        case "stream_event":
            guard let e = m["event"] else { return }
            if let t = e["delta"]?["text"]?.string { turn.emit(.text(t)) }
            else if let b = e["content_block"], b["type"]?.string == "tool_use", let n = b["name"]?.string { turn.emit(.toolPending(n.replacingOccurrences(of: Self.toolPrefix, with: ""))) }
        case "system" where m["subtype"]?.string == "api_retry": turn.emit(.progress("Claude is busy. Trying again…"))
        case "system" where m["subtype"]?.string == "init":
            if let s = m["mcp_servers"]?.array?.first(where: { $0["name"]?.string == "reverie" })?["status"]?.string, s == "failed" { turn.finish(.failure(ReverieError("Claude Code couldn’t connect to the editor. Try again."))) }
        case "result":
            let u = m["usage"], text = m["result"]?.string ?? ""
            func n(_ k: String) -> Int { u?[k]?.int ?? 0 }
            if m["is_error"]?.bool == true { turn.finish(.failure(Self.explain(text.isEmpty ? m["errors"]?.array?.compactMap(\.string).joined(separator: " ") ?? "" : text))) }
            else if m["stop_reason"]?.string == "refusal", text.isEmpty { turn.finish(.failure(ReverieError("Claude declined this request. Try wording it differently."))) }
            else { turn.finish(.success((n("input_tokens") + n("cache_creation_input_tokens") + n("cache_read_input_tokens"), n("cache_read_input_tokens"), n("output_tokens")))) }
        default: break
        }
    }
    static func explain(_ t: String) -> ReverieError {
        if t.contains("/login") || t.localizedCaseInsensitiveContains("not logged in") { return ReverieError("You’re signed out of Claude. Sign in again in Settings.") }
        return ReverieError(t.isEmpty ? "Claude couldn’t finish this request. Try again." : t)
    }
}

/// ChatGPT through the user's own Codex sign-in, in a thread that has Reverie's tools and nothing else.
final class ChatGPTAccountChat: HostedChat, @unchecked Sendable {
    private let program: URL, model: String, effort: String, run: ToolRunner
    private let turn = PendingTurn()
    private struct Link { var server: CodexServer; var thread: String }
    private let link = Locked<Link?>(nil), current = Locked<String?>(nil)

    init(program: URL, model: String, effort: String, run: @escaping ToolRunner) { self.program = program; self.model = model; self.effort = effort; self.run = run }

    private func connect() async throws -> Link {
        if let l = link.with({ $0 }) { return l }
        let c = try await CodexServer(program: program, onNotice: { [weak self] in self?.notice($0, $1) }, onRequest: { [weak self] method, p in
            guard method == "item/tool/call", let self, let name = p["tool"]?.string else { return nil }
            let args = p["arguments"], out = await run(ToolCall(id: p["callId"]?.string ?? UUID().uuidString, name: name, arguments: args, rawArguments: args?.text() ?? ""))
            let images: [JSONValue] = out.images.map { ["type": "inputImage", "imageUrl": .string("data:image/jpeg;base64," + $0.base64EncodedString())] }
            return ["contentItems": .array([["type": "inputText", "text": .string(out.text)]] + images), "success": .bool(!out.isError)]
        }, onExit: { [weak self] why in self?.link.with { $0 = nil }; self?.turn.finish(.failure(ReverieError(why))) })
        do {
            var p: [String: JSONValue] = ["ephemeral": true, "isolatedDynamicTools": true, "environments": [], "approvalPolicy": "never", "sandbox": "read-only", "cwd": .string(VendorApp.workFolder().path),
                                          "baseInstructions": .string(EditorTools.instructions), "developerInstructions": "Use only the tools provided. They edit the project that is open in Reverie.",
                                          "dynamicTools": .array(EditorTools.all.map { ["type": "function", "name": .string($0.name), "description": .string($0.description), "inputSchema": $0.schema] })]
            if !model.isEmpty { p["model"] = .string(model) }
            let r = try await c.request("thread/start", .object(p))
            // Older versions ignore the request for isolation and would bring their own command-running tools along.
            guard r["isolatedDynamicTools"]?.bool == true, let id = r["thread"]?["id"]?.string else { throw ReverieError("This version of Codex is too old for Reverie. Update it, then try again.") }
            let l = Link(server: c, thread: id)
            link.with { $0 = l }
            return l
        } catch { c.close(); throw error }
    }
    func send(_ text: String, _ emit: @escaping @Sendable (StreamEvent) -> Void) async throws -> TokenUsage {
        let l = try await connect()
        current.with { $0 = nil }
        return try await turn.run(emit, start: { [self] in
            Task {
                do {
                    let r = try await l.server.request("turn/start", ["threadId": .string(l.thread), "input": [["type": "text", "text": .string(text)]], "effort": .string(self.effort), "summary": "auto"])
                    self.current.with { $0 = r["turn"]?["id"]?.string }
                } catch { self.turn.finish(.failure(Self.explain(error.localizedDescription, nil))) }
            }
        }, interrupt: { [self] in
            Task {
                // Stop can be pressed before the turn has been given an id.
                for _ in 0..<40 { if let id = self.current.with({ $0 }) { _ = try? await l.server.request("turn/interrupt", ["threadId": .string(l.thread), "turnId": .string(id)]); return }; try? await Task.sleep(for: .milliseconds(50)) }
            }
        }, giveUp: { [self] in close() })
    }
    func close() { link.with { l in l?.server.close(); l = nil } }
    deinit { close() }

    private func notice(_ method: String, _ p: JSONValue) {
        switch method {
        case "item/agentMessage/delta": turn.emit(.text(p["delta"]?.string ?? ""))
        case "item/started" where p["item"]?["type"]?.string == "agentMessage": turn.emit(.newText)
        case "item/reasoning/summaryTextDelta": turn.emit(.progress(p["delta"]?.string ?? ""))
        case "thread/tokenUsage/updated":
            guard let u = p["tokenUsage"]?["total"] else { return }
            let now: TokenUsage = (u["inputTokens"]?.int ?? 0, u["cachedInputTokens"]?.int ?? 0, u["outputTokens"]?.int ?? 0), before = total.with { $0 }
            total.with { $0 = now }
            pendingUsage.with { $0 = ($0.input + now.input - before.input, $0.cached + now.cached - before.cached, $0.output + now.output - before.output) }
        case "turn/completed":
            let t = p["turn"], used = pendingUsage.with { u -> TokenUsage in defer { u = (0, 0, 0) }; return u }
            if t?["status"]?.string == "completed" { turn.finish(.success(used)) }
            else { turn.finish(.failure(Self.explain(t?["error"]?["message"]?.string ?? "ChatGPT couldn’t finish this request. Try again.", t?["error"]?["codexErrorInfo"]))) }
        default: break
        }
    }
    private let total = Locked<TokenUsage>((0, 0, 0)), pendingUsage = Locked<TokenUsage>((0, 0, 0))

    static func explain(_ message: String, _ info: JSONValue?) -> ReverieError {
        switch info?.string {
        case "usageLimitExceeded": ReverieError("You’ve reached your ChatGPT plan’s limit for now. \(message)")
        case "unauthorized": ReverieError("You’re signed out of ChatGPT. Sign in again in Settings.")
        default: ReverieError(message)
        }
    }
}
