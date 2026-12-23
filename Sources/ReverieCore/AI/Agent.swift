import Foundation
import Observation

public struct AgentStep: Identifiable, Sendable {
    public enum State: Sendable { case running, done, failed }
    public let id: String
    public var tool: String
    public var detail: String
    public var state: State
    public var result = ""
}

public struct ChatEntry: Identifiable, Sendable {
    public enum Part: Identifiable, Sendable {
        case text(id: Int, String), step(AgentStep)
        public var id: String { switch self { case .text(let i, _): "t\(i)"; case .step(let s): s.id } }
    }
    public let id = UUID()
    public var isUser: Bool
    public var parts: [Part] = []
    public var error: String?
    public var text: String { parts.compactMap { if case .text(_, let t) = $0 { t } else { nil } }.joined() }
}

/// Chat with Claude or ChatGPT, where the model edits the project by calling `EditorTools`.
@MainActor @Observable
public final class Agent {
    public private(set) var entries: [ChatEntry] = []
    public private(set) var isRunning = false
    public private(set) var status = ""
    public private(set) var usage = (input: 0, cached: 0, output: 0)
    public var provider: AIProviderKind { didSet { if provider != oldValue, remembers { UserDefaults.standard.set(provider.rawValue, forKey: "provider"); load() } } }
    /// How the current provider is reached; nil until the user picks one or saves a key.
    public private(set) var method: ConnectionMethod?
    public var model: String { didSet { if model != oldValue, remembers { reset(); UserDefaults.standard.set(model, forKey: modelKey) } } }
    public var effort: String = UserDefaults.standard.string(forKey: "effort") ?? "medium" { didSet { if effort != oldValue, remembers { reset(); UserDefaults.standard.set(effort, forKey: "effort") } } }
    public static let efforts = ["low", "medium", "high"]

    /// False when settings come from the command line, which leaves the app's own choices alone.
    @ObservationIgnored private var remembers = true
    @ObservationIgnored private let session: EditorSession
    @ObservationIgnored private var chat: (any ChatProvider)?
    @ObservationIgnored private var hosted: (any HostedChat)?
    @ObservationIgnored private var toolTasks: [Task<ToolOutput, Never>] = []
    @ObservationIgnored public let accounts: Accounts
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var textParts = 0
    @ObservationIgnored private var separate = false
    /// Test hook: supplies a provider instead of building one from stored credentials.
    @ObservationIgnored var makeProvider: (@MainActor () -> any ChatProvider)?
    @ObservationIgnored var makeHosted: (@MainActor (@escaping ToolRunner) -> any HostedChat)?
    /// A runaway loop stops here; long edits normally finish in far fewer turns.
    static let maxTurns = 60

    public init(session: EditorSession, accounts: Accounts? = nil) {
        self.session = session
        self.accounts = accounts ?? Accounts { _ in }
        let p = UserDefaults.standard.string(forKey: "provider").flatMap(AIProviderKind.init) ?? .claude
        provider = p
        let m = Self.savedMethod(p)
        method = m
        model = UserDefaults.standard.string(forKey: Self.modelKey(p, m)) ?? Self.defaultModel(p, m)
    }

    /// An assistant with fixed settings that saves nothing.
    public convenience init(session: EditorSession, accounts: Accounts, provider: AIProviderKind, method: ConnectionMethod, model: String?, effort: String) {
        self.init(session: session, accounts: accounts)
        remembers = false
        self.provider = provider; self.method = method; self.effort = effort
        self.model = model ?? Self.defaultModel(provider, method)
    }

    // MARK: Connection

    private static func savedMethod(_ p: AIProviderKind) -> ConnectionMethod? { UserDefaults.standard.string(forKey: "connection.\(p.rawValue)").flatMap(ConnectionMethod.init) }
    private static func modelKey(_ p: AIProviderKind, _ m: ConnectionMethod?) -> String { "model.\(p.rawValue)" + (m == .account ? ".account" : "") }
    /// Plans differ in the models they include, so an account starts with the plan's own default.
    private static func defaultModel(_ p: AIProviderKind, _ m: ConnectionMethod?) -> String { m == .account ? "" : p.defaultModels[0] }
    private var modelKey: String { Self.modelKey(provider, method) }
    private func load() {
        method = Self.savedMethod(provider)
        model = UserDefaults.standard.string(forKey: modelKey) ?? Self.defaultModel(provider, method)
        reset()
    }
    public static func method(for p: AIProviderKind) -> ConnectionMethod? { savedMethod(p) }
    /// Chooses how to reach a provider and starts a new chat if it is the current one.
    public func use(_ m: ConnectionMethod?, for p: AIProviderKind) {
        UserDefaults.standard.set(m?.rawValue, forKey: "connection.\(p.rawValue)")
        if p == provider { load() }
    }
    /// True when a message can be sent: signed in, or a key is available.
    public func isConnected() async -> Bool {
        if method == .account { return await accounts.refresh(provider).signedIn }
        return await Credentials.resolve(provider) != nil
    }
    public func availableModels() async -> [String] { method == .account ? await accounts.models(provider) : await ModelCatalog.available(provider) }

    /// Starts a new conversation. The project is unaffected.
    public func reset() { stop(); chat = nil; hosted?.close(); hosted = nil; entries = []; status = ""; usage = (0, 0, 0) }
    public func stop() { task?.cancel(); toolTasks.forEach { $0.cancel() } }
    public func wait() async { await task?.value }

    public func send(_ text: String) {
        let message = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty, !isRunning else { return }
        entries.append(ChatEntry(isUser: true, parts: [.text(id: 0, message)]))
        entries.append(ChatEntry(isUser: false))
        isRunning = true; status = "Thinking…"
        task = Task { [self] in
            session.beginGroup("AI: " + message.prefix(40))
            do { try await run(message) } catch is CancellationError { status = "" } catch {
                if !Task.isCancelled, let i = entries.indices.last { entries[i].error = error.localizedDescription }
            }
            // A stopped request can leave an edit finishing; it belongs to the same undo step.
            for t in toolTasks { _ = await t.value }
            toolTasks = []
            session.endGroup()
            isRunning = false; status = ""
        }
    }

    private func connectHosted() throws -> (any HostedChat)? {
        if let hosted { return hosted }
        let run: ToolRunner = { [weak self] in await self?.runForAccount($0) ?? ToolOutput("The editor was closed.", isError: true) }
        if let makeHosted { hosted = makeHosted(run) } else {
            guard makeProvider == nil, method == .account else { return nil }
            guard let app = accounts.program(provider) else { throw ReverieError("\(provider == .claude ? "Claude Code" : "Codex") isn’t on this Mac any more. Install it again, or use an API key in Settings.") }
            hosted = provider == .claude ? ClaudeAccountChat(program: app, model: model, effort: effort, session: session, run: run) : ChatGPTAccountChat(program: app, model: model, effort: effort, run: run)
        }
        return hosted
    }
    /// Tool calls from an account chat arrive from outside the loop below. They run one at a time, and never after Stop.
    private func runForAccount(_ call: ToolCall) async -> ToolOutput {
        let previous = toolTasks.last
        let t = Task { [self] in
            _ = await previous?.value
            guard isRunning, !Task.isCancelled, task?.isCancelled == false else { return ToolOutput("The user pressed Stop before this ran.", isError: true) }
            defer { status = "Thinking…" }
            return await execute(call)
        }
        toolTasks.append(t)
        return await t.value
    }
    private func execute(_ call: ToolCall) async -> ToolOutput {
        status = EditorTools.title(call.name) + "…"
        push(.step(AgentStep(id: call.id, tool: call.name, detail: Self.summary(call), state: .running)))
        let out: ToolOutput
        if let a = call.arguments { out = await EditorTools.run(call.name, a, in: session) }
        else { out = ToolOutput(JSONValue.object(["INVALID_JSON": .string(call.rawArguments)]).text(), isError: true) }
        finish(call.id, out)
        return out
    }

    private func connect() async throws -> any ChatProvider {
        if let chat { return chat }
        let p: any ChatProvider
        if let makeProvider { p = makeProvider() } else {
            guard let c = await Credentials.resolve(provider) else { throw ReverieError("Sign in to \(provider.title) or add an API key in Settings.") }
            switch (provider, c) {
            case (.claude, _): p = ClaudeProvider(model: model, effort: effort, credential: c, system: EditorTools.instructions, tools: EditorTools.all)
            case (.openAI, .apiKey(let k)), (.openAI, .bearer(let k)): p = OpenAIProvider(model: model, effort: effort, key: k, system: EditorTools.instructions, tools: EditorTools.all)
            }
        }
        chat = p
        return p
    }

    private func run(_ message: String) async throws {
        // Per-turn context travels with the message, so earlier history never changes.
        var context = "Playhead: \(session.playhead.r3.text())s."
        if !session.selection.isEmpty { context += " Selected clip ids: \(session.selection.sorted().prefix(20).joined(separator: ", "))." }
        let full = "\(message)\n\n<editor_state>\(context)</editor_state>"
        // The main queue is first-in first-out, so streamed text can't overtake the step that follows it.
        let emit: @Sendable (StreamEvent) -> Void = { [weak self] e in DispatchQueue.main.async { MainActor.assumeIsolated { self?.receive(e) } } }
        if let hosted = try connectHosted() {
            let u = try await hosted.send(full, emit)
            usage = (usage.input + u.input, usage.cached + u.cached, usage.output + u.output)
            return
        }
        let chat = try await connect()
        chat.addUser(full)

        for _ in 0..<Self.maxTurns {
            try Task.checkCancellation()
            let turn = try await chat.turn(emit)
            usage = (usage.input + turn.usage.input, usage.cached + turn.usage.cached, usage.output + turn.usage.output)
            switch turn.stop {
            case .done: return
            case .resume: continue
            case .tools: break
            }
            var results: [(ToolCall, ToolOutput)] = []
            for call in turn.calls {
                // Every call needs an answer even after Stop, or the conversation can't be continued.
                guard !Task.isCancelled else { results.append((call, ToolOutput("The user pressed Stop before this ran.", isError: true))); continue }
                results.append((call, await execute(call)))
            }
            chat.addResults(results.map { (call: $0.0, output: $0.1) })
            status = "Thinking…"
        }
        throw ReverieError("Stopped after \(Self.maxTurns) steps. Send “continue” to keep going.")
    }

    // MARK: Transcript for the UI

    private func push(_ p: ChatEntry.Part) { if let i = entries.indices.last { entries[i].parts.append(p) } }
    private func finish(_ id: String, _ out: ToolOutput) {
        guard let e = entries.indices.last, let i = entries[e].parts.lastIndex(where: { $0.id == id }), case .step(var s) = entries[e].parts[i] else { return }
        s.state = out.isError ? .failed : .done
        s.result = String(((try? JSONValue.parse(out.text))?["result"]?.string ?? out.text).prefix(200))
        entries[e].parts[i] = .step(s)
    }
    private func receive(_ e: StreamEvent) {
        guard isRunning, let last = entries.indices.last, !entries[last].isUser else { return }
        switch e {
        case .text(let t) where t.isEmpty: break
        case .newText: separate = true
        case .text(let t):
            if !separate, case .text(let id, let old) = entries[last].parts.last { entries[last].parts[entries[last].parts.count - 1] = .text(id: id, old + t) } else { separate = false; textParts += 1; push(.text(id: textParts, t)) }
        case .progress(let t):
            let base = status.hasSuffix("…") ? "" : status
            status = String((base + t).suffix(180))
        case .toolPending(let n): status = EditorTools.title(n) + "…"
        }
    }

    static func summary(_ c: ToolCall) -> String {
        guard let o = c.arguments?.object else { return "" }
        let skip: Set<String> = ["clip_ids", "clip_id", "track_id", "asset_id"]
        return o.filter { !skip.contains($0.key) }.sorted { $0.key < $1.key }.map { k, v in
            let t = v.string ?? (v.array.map { "\($0.count) item\($0.count == 1 ? "" : "s")" }) ?? (v.object != nil ? "…" : v.text())
            return "\(k.replacingOccurrences(of: "_", with: " ")): \(t.prefix(40))"
        }.joined(separator: ", ")
    }
}
