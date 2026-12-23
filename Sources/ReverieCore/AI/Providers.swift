import Foundation

public struct ToolCall: Sendable { public var id: String; public var name: String; public var arguments: JSONValue?; public var rawArguments: String }

public enum StreamEvent: Sendable { case text(String); case newText; case progress(String); case toolPending(String) }

public struct Turn: Sendable {
    public enum Stop: Sendable { case done, tools, resume }
    public var stop: Stop
    public var calls: [ToolCall] = []
    public var usage: (input: Int, cached: Int, output: Int) = (0, 0, 0)
}

/// One model conversation in the provider's own wire format. History is append-only: both APIs tie their hidden
/// reasoning to the exact messages before it, and caching depends on an unchanged prefix.
protocol ChatProvider: AnyObject, Sendable {
    func addUser(_ text: String)
    func addResults(_ results: [(call: ToolCall, output: ToolOutput)])
    func turn(_ emit: @escaping @Sendable (StreamEvent) -> Void) async throws -> Turn
}

enum HTTP {
    static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 600
        c.timeoutIntervalForResource = 3600
        return URLSession(configuration: c)
    }()

    static func request(_ url: URL, _ headers: [String: String], _ body: JSONValue?) -> URLRequest {
        var r = URLRequest(url: url)
        if let body { r.httpMethod = "POST"; r.httpBody = body.data(); r.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
        return r
    }

    static func message(_ status: Int, _ body: Data, _ provider: AIProviderKind) -> String {
        let detail = (try? JSONValue.parse(body))?["error"]?["message"]?.string ?? String(decoding: body.prefix(300), as: UTF8.self)
        switch status {
        case 401, 403: return "\(provider.company) didn't accept the API key. Check it in Settings. (\(detail))"
        case 404: return "\(provider.company) doesn't offer that model to this account. Choose another in the model menu. (\(detail))"
        case 429: return "\(provider.company)'s rate or spending limit was reached. (\(detail))"
        case 500...: return "\(provider.company) is having trouble right now. Try again in a moment. (\(detail))"
        default: return "\(provider.company) rejected the request: \(detail)"
        }
    }

    /// Opens a server-sent-event stream, retrying overloads and dropped connections before any output arrives.
    static func stream(_ request: URLRequest, _ provider: AIProviderKind, _ onEvent: (JSONValue) throws -> Void) async throws {
        var attempt = 0
        while true {
            var started = false
            do {
                let (bytes, response) = try await session.bytes(for: request)
                let http = response as! HTTPURLResponse
                guard http.statusCode == 200 else {
                    var body = Data()
                    for try await b in bytes { body.append(b); if body.count > 100_000 { break } }
                    if [408, 409, 429, 500, 502, 503, 504, 529].contains(http.statusCode), attempt < 3 {
                        let wait = Double(http.value(forHTTPHeaderField: "retry-after") ?? "") ?? pow(2, Double(attempt))
                        if wait <= 30 { attempt += 1; try await Task.sleep(for: .seconds(wait)); continue }
                    }
                    throw ReverieError(message(http.statusCode, body, provider))
                }
                for try await line in bytes.lines where line.hasPrefix("data:") {
                    let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                    if payload == "[DONE]" { break }
                    started = true
                    try onEvent(try JSONValue.parse(payload))
                }
                return
            } catch let e as URLError where e.code != .cancelled && !started && attempt < 3 {
                attempt += 1
                try await Task.sleep(for: .seconds(pow(2, Double(attempt - 1))))
            } catch let e as URLError where e.code != .cancelled {
                throw ReverieError("Couldn't reach \(provider.company): \(e.localizedDescription)")
            }
        }
    }
}

// MARK: Claude (Messages API)

final class ClaudeProvider: ChatProvider, @unchecked Sendable {
    private let model: String, effort: String, credential: Credential, base: URL
    private let system: JSONValue, tools: JSONValue
    private(set) var messages: [JSONValue] = []

    init(model: String, effort: String, credential: Credential, system: String, tools: [Tool], base: URL = URL(string: "https://api.anthropic.com")!) {
        self.model = model; self.effort = effort; self.credential = credential; self.base = base
        self.system = [["type": "text", "text": .string(system), "cache_control": ["type": "ephemeral"]]]
        self.tools = .array(tools.map { ["name": .string($0.name), "description": .string($0.description), "input_schema": $0.schema, "eager_input_streaming": true] })
    }

    static func headers(_ c: Credential, beta: [String] = []) -> [String: String] {
        var h = ["anthropic-version": "2026-10-21"]
        switch c { case .apiKey(let k): h["x-api-key"] = k; case .bearer(let t): h["Authorization"] = "Bearer \(t)" }
        if !beta.isEmpty { h["anthropic-beta"] = beta.joined(separator: ",") }
        return h
    }
    /// Models with progress updates between tool calls and server-side refusal fallback.
    private var isCurrent: Bool { ["claude-opus-5-6", "claude-opus-5-5", "claude-sonnet-5-6", "claude-sonnet-5-5", "claude-fable-5-1", "claude-fable-5-2"].contains(model) }

    func addUser(_ text: String) { messages.append(["role": "user", "content": [["type": "text", "text": .string(text)]]]) }

    func addResults(_ results: [(call: ToolCall, output: ToolOutput)]) {
        // Every result goes back in one message, which is what keeps parallel tool calls working.
        messages.append(["role": "user", "content": .array(results.map { r in
            var content: [JSONValue] = [["type": "text", "text": .string(r.output.text)]]
            content += r.output.images.map { ["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": .string($0.base64EncodedString())]] }
            var b: JSONValue = ["type": "tool_result", "tool_use_id": .string(r.call.id), "content": .array(content)]
            if r.output.isError { b["is_error"] = true }
            return b
        })])
    }

    func turn(_ emit: @escaping @Sendable (StreamEvent) -> Void) async throws -> Turn {
        var body: JSONValue = ["model": .string(model), "max_tokens": 64000, "stream": true, "system": system, "tools": tools, "messages": .array(messages),
                               "thinking": ["type": "adaptive", "display": isCurrent ? "updates" : "summarized"], "output_config": ["effort": .string(effort)], "cache_control": ["type": "ephemeral"]]
        if isCurrent { body["fallbacks"] = "default" }
        let request = HTTP.request(base.appendingPathComponent("v1/messages"), Self.headers(credential, beta: isCurrent ? ["thinking-display-updates-2026-08-18", "server-side-fallback-2026-07-01"] : []), body)

        var blocks: [Int: JSONValue] = [:], json: [Int: String] = [:], stop: String?, finished = false, explanation: String?
        var turn = Turn(stop: .done)
        try await HTTP.stream(request, .claude) { e in
            switch e["type"]?.string {
            case "message_start":
                let u = e["message"]?["usage"]
                turn.usage.cached = u?["cache_read_input_tokens"]?.int ?? 0
                turn.usage.input = (u?["input_tokens"]?.int ?? 0) + (u?["cache_creation_input_tokens"]?.int ?? 0) + turn.usage.cached
            case "content_block_start":
                guard let i = e["index"]?.int, let b = e["content_block"] else { return }
                blocks[i] = b
                if b["type"]?.string == "tool_use" { json[i] = ""; emit(.toolPending(b["name"]?.string ?? "")) }
                if b["type"]?.string == "text", let t = b["text"]?.string, !t.isEmpty { emit(.text(t)) }
            case "content_block_delta":
                guard let i = e["index"]?.int, let d = e["delta"], var b = blocks[i] else { return }
                func grow(_ key: String, _ s: String) { b[key] = .string((b[key]?.string ?? "") + s) }
                switch d["type"]?.string {
                case "text_delta": let s = d["text"]?.string ?? ""; grow("text", s); emit(.text(s))
                case "thinking_delta": let s = d["thinking"]?.string ?? ""; grow("thinking", s); if isCurrent, !s.isEmpty { emit(.progress(s)) }
                case "signature_delta": grow("signature", d["signature"]?.string ?? "")
                case "input_json_delta": json[i, default: ""] += d["partial_json"]?.string ?? ""
                case "citations_delta": if let c = d["citation"] { b["citations"] = .array((b["citations"]?.array ?? []) + [c]) }
                default: break
                }
                blocks[i] = b
            case "message_delta":
                stop = e["delta"]?["stop_reason"]?.string ?? stop
                explanation = e["delta"]?["stop_details"]?["explanation"]?.string
                turn.usage.output = e["usage"]?["output_tokens"]?.int ?? turn.usage.output
            case "message_stop": finished = true
            case "error": throw ReverieError("Anthropic stopped the reply: \(e["error"]?["message"]?.string ?? "unknown error")")
            default: break
            }
        }
        try Task.checkCancellation()
        guard finished, let stop else { throw ReverieError("The connection to Anthropic dropped before the reply finished. Send your message again.") }

        // Tool input arrives as unvalidated fragments, so parse it strictly before anything runs.
        for (i, raw) in json {
            let text = raw.isEmpty ? "{}" : raw, parsed = (try? JSONValue.parse(text)).flatMap { $0.object == nil ? nil : $0 }
            blocks[i]?["input"] = parsed ?? .object([:])
            turn.calls.append(ToolCall(id: blocks[i]?["id"]?.string ?? "", name: blocks[i]?["name"]?.string ?? "", arguments: parsed, rawArguments: text))
        }
        let order = json.keys.sorted()
        turn.calls = order.compactMap { i in turn.calls.first { $0.id == blocks[i]?["id"]?.string } }
        let content = blocks.keys.sorted().map { blocks[$0]! }

        switch stop {
        case "tool_use": messages.append(["role": "assistant", "content": .array(content)]); turn.stop = .tools
        case "pause_turn": messages.append(["role": "assistant", "content": .array(content)]); turn.stop = .resume; turn.calls = []
        case "refusal": throw ReverieError("Claude declined this request." + (explanation.map { " \($0)" } ?? ""))
        case "max_tokens" where !turn.calls.isEmpty: throw ReverieError("Claude's reply was cut off partway through an edit, so that edit wasn't made. Try a smaller step.")
        case "model_context_window_exceeded": throw ReverieError("This chat has become too long. Start a new chat to continue; your project is unaffected.")
        case "schema_enforcement_failed": throw ReverieError("Claude's reply came back malformed. Send your message again.")
        default:
            if !content.isEmpty { messages.append(["role": "assistant", "content": .array(content)]) }
            turn.calls = []
        }
        return turn
    }
}

// MARK: ChatGPT (Responses API)

final class OpenAIProvider: ChatProvider, @unchecked Sendable {
    private let model: String, effort: String, key: String, base: URL, instructions: String, tools: JSONValue, cacheKey = UUID().uuidString
    private(set) var input: [JSONValue] = []

    init(model: String, effort: String, key: String, system: String, tools: [Tool], base: URL = URL(string: "https://api.openai.com")!) {
        self.model = model; self.effort = effort; self.key = key; self.base = base; instructions = system
        self.tools = .array(tools.map { ["type": "function", "name": .string($0.name), "description": .string($0.description), "parameters": $0.schema, "strict": false] })
    }

    func addUser(_ text: String) { input.append(["type": "message", "role": "user", "content": [["type": "input_text", "text": .string(text)]]]) }

    func addResults(_ results: [(call: ToolCall, output: ToolOutput)]) {
        for r in results {
            let text = (r.output.isError ? "Error: " : "") + r.output.text
            let out: JSONValue = r.output.images.isEmpty ? .string(text) : .array([["type": "input_text", "text": .string(text)]] + r.output.images.map { ["type": "input_image", "detail": "auto", "image_url": .string("data:image/jpeg;base64," + $0.base64EncodedString())] })
            input.append(["type": "function_call_output", "call_id": .string(r.call.id), "output": out])
        }
    }

    func turn(_ emit: @escaping @Sendable (StreamEvent) -> Void) async throws -> Turn {
        // store: false keeps the conversation off OpenAI's servers; encrypted reasoning items are replayed instead.
        let body: JSONValue = ["model": .string(model), "instructions": .string(instructions), "input": .array(input), "tools": tools, "stream": true, "store": false,
                               "reasoning": ["effort": .string(effort), "summary": "auto"], "include": ["reasoning.encrypted_content"], "prompt_cache_key": .string(cacheKey)]
        var items: [Int: JSONValue] = [:], completed = false, incomplete: String?
        var turn = Turn(stop: .done)
        try await HTTP.stream(HTTP.request(base.appendingPathComponent("v1/responses"), ["Authorization": "Bearer \(key)"], body), .openAI) { e in
            switch e["type"]?.string {
            case "response.output_text.delta", "response.refusal.delta": emit(.text(e["delta"]?.string ?? ""))
            case "response.reasoning_summary_text.delta": emit(.progress(e["delta"]?.string ?? ""))
            case "response.output_item.added": if e["item"]?["type"]?.string == "function_call" { emit(.toolPending(e["item"]?["name"]?.string ?? "")) }
            case "response.output_item.done": if let i = e["output_index"]?.int, let item = e["item"] { items[i] = item }
            case "response.completed", "response.incomplete":
                completed = true
                let u = e["response"]?["usage"]
                turn.usage = (u?["input_tokens"]?.int ?? 0, u?["input_tokens_details"]?["cached_tokens"]?.int ?? 0, u?["output_tokens"]?.int ?? 0)
                if e["type"]?.string == "response.incomplete" { incomplete = e["response"]?["incomplete_details"]?["reason"]?.string ?? "unknown" }
            case "response.failed": throw ReverieError("OpenAI couldn't finish the reply: \(e["response"]?["error"]?["message"]?.string ?? "unknown error")")
            case "error": throw ReverieError("OpenAI stopped the reply: \(e["message"]?.string ?? e["error"]?["message"]?.string ?? "unknown error")")
            default: break
            }
        }
        try Task.checkCancellation()
        guard completed else { throw ReverieError("The connection to OpenAI dropped before the reply finished. Send your message again.") }
        if let incomplete { throw ReverieError(incomplete == "max_output_tokens" ? "ChatGPT's reply was cut off. Try a smaller step." : "ChatGPT stopped early (\(incomplete)).") }
        let ordered = items.keys.sorted().map { items[$0]! }
        input += ordered
        turn.calls = ordered.filter { $0["type"]?.string == "function_call" }.map {
            let raw = $0["arguments"]?.string ?? "", text = raw.isEmpty ? "{}" : raw
            return ToolCall(id: $0["call_id"]?.string ?? "", name: $0["name"]?.string ?? "", arguments: (try? JSONValue.parse(text)).flatMap { $0.object == nil ? nil : $0 }, rawArguments: text)
        }
        turn.stop = turn.calls.isEmpty ? .done : .tools
        return turn
    }
}

public enum ModelCatalog {
    /// Asks the provider which models this key can use; falls back to the built-in list.
    public static func available(_ p: AIProviderKind) async -> [String] {
        guard let c = await Credentials.resolve(p) else { return p.defaultModels }
        let url = URL(string: p == .claude ? "https://api.anthropic.com/v1/models?limit=100" : "https://api.openai.com/v1/models")!
        let headers: [String: String] = switch (p, c) { case (.claude, _): ClaudeProvider.headers(c); case (_, .apiKey(let k)), (_, .bearer(let k)): ["Authorization": "Bearer \(k)"] }
        guard let (d, r) = try? await HTTP.session.data(for: HTTP.request(url, headers, nil)), (r as? HTTPURLResponse)?.statusCode == 200, let list = try? JSONValue.parse(d)["data"]?.array else { return p.defaultModels }
        let ids = list.compactMap { $0["id"]?.string }
        if p == .claude { return ids.isEmpty ? p.defaultModels : ids }
        // OpenAI lists every model it hosts; keep the known general-purpose ones this key can reach.
        let known = p.defaultModels.filter(ids.contains)
        return known.isEmpty ? p.defaultModels : known
    }
}
