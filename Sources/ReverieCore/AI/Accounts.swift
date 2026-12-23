import Foundation
import Observation

/// How the chat reaches a provider: the user's own signed-in account, or an API key.
public enum ConnectionMethod: String, Sendable, CaseIterable { case account, apiKey }

public struct AccountStatus: Sendable, Equatable {
    public var installed = false
    public var signedIn = false
    public var email: String?
    public var plan: String?
    public init() {}
    public var summary: String { [email, plan.map { "\($0.capitalized) plan" }].compactMap { $0 }.joined(separator: ", ") }
}

/// The provider's own command-line program, run exactly as published. It opens the provider's sign-in page and
/// keeps the resulting tokens itself, so Reverie never sees a password or a token.
enum VendorApp {
    static func find(_ p: AIProviderKind) -> URL? {
        let home = NSHomeDirectory(), fm = FileManager.default
        let fixed = p == .claude
            ? ["\(home)/.local/bin/claude", "\(home)/.claude/local/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
            : ["/opt/homebrew/bin/codex", "/usr/local/bin/codex", "\(home)/.local/bin/codex", "/Applications/Codex.app/Contents/Resources/codex", "/Applications/ChatGPT.app/Contents/Resources/codex"]
        if let f = fixed.first(where: fm.isExecutableFile) { return URL(fileURLWithPath: f) }
        // The editor extensions ship the same signed program.
        let (prefix, inner) = p == .claude ? ("anthropic.claude-code-", "resources/native-binary/claude") : ("openai.chatgpt-", "bin/macos-aarch64/codex")
        for editor in [".vscode", ".vscode-insiders", ".cursor"] {
            let dir = "\(home)/\(editor)/extensions"
            let found = ((try? fm.contentsOfDirectory(atPath: dir)) ?? []).filter { $0.hasPrefix(prefix) }.sorted { $0.compare($1, options: .numeric) == .orderedDescending }
            if let f = found.lazy.map({ "\(dir)/\($0)/\(inner)" }).first(where: fm.isExecutableFile) { return URL(fileURLWithPath: f) }
        }
        return nil
    }

    /// A small, known environment. API keys in particular are left out, or they would silently replace the account.
    static func environment(_ extra: [String: String] = [:]) -> [String: String] {
        let keep: Set<String> = ["HOME", "USER", "LOGNAME", "TMPDIR", "LANG", "SHELL", "CLAUDE_CONFIG_DIR", "CODEX_HOME", "HTTPS_PROXY", "HTTP_PROXY", "NO_PROXY", "https_proxy", "http_proxy", "no_proxy", "NODE_EXTRA_CA_CERTS", "SSL_CERT_FILE"]
        var e = ProcessInfo.processInfo.environment.filter { keep.contains($0.key) }
        e["PATH"] = "\(NSHomeDirectory())/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        return e.merging(extra) { $1 }
    }

    /// An empty folder to run in, so no project's instructions or settings are picked up.
    static func workFolder() -> URL {
        let u = Paths.support.appendingPathComponent("Assistant", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
}

/// A child process that exchanges one JSON value per line. Both callbacks arrive in order on one queue.
final class LineProcess: @unchecked Sendable {
    private let process = Process()
    private let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
    private let writer = DispatchQueue(label: "app.reverie.account.write"), reader = DispatchQueue(label: "app.reverie.account.read")
    private let errors = Locked(Data())
    private var buffer = Data()   // reader queue only

    init(_ program: URL, _ arguments: [String], environment: [String: String] = [:], onLine: @escaping @Sendable (JSONValue) -> Void, onExit: @escaping @Sendable (Int32, String) -> Void) throws {
        process.executableURL = program; process.arguments = arguments
        process.environment = VendorApp.environment(environment); process.currentDirectoryURL = VendorApp.workFolder()
        process.standardInput = stdin; process.standardOutput = stdout; process.standardError = stderr
        // Writing to a program that has quit must be an error, not a signal that ends the app.
        _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        let done = DispatchGroup()
        done.enter(); done.enter()
        stdout.fileHandleForReading.readabilityHandler = { [self] h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; done.leave(); return }
            reader.async { self.take(d, onLine) }
        }
        stderr.fileHandleForReading.readabilityHandler = { [errors] h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil } else { errors.with { $0.append(d); if $0.count > 16_384 { $0 = $0.suffix(8_192) } } }
        }
        process.terminationHandler = { _ in done.leave() }
        done.notify(queue: reader) { [self] in
            onExit(process.terminationStatus, errors.with { String(decoding: $0, as: UTF8.self) }.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        do { try process.run() } catch {
            stdout.fileHandleForReading.readabilityHandler = nil; stderr.fileHandleForReading.readabilityHandler = nil
            done.leave(); done.leave()
            throw error
        }
    }
    private func take(_ d: Data, _ onLine: (JSONValue) -> Void) {
        var from = buffer.count
        buffer.append(d)
        var start = 0
        while let nl = buffer[from...].firstIndex(of: 10) {
            if let v = try? JSONValue.parse(buffer.subdata(in: start..<nl)) { onLine(v) }
            start = nl + 1; from = start
        }
        if start > 0 { buffer = buffer.subdata(in: start..<buffer.count) }
    }
    func send(_ m: JSONValue) {
        let d = m.data() + Data([10])
        writer.async { [stdin] in try? stdin.fileHandleForWriting.write(contentsOf: d) }
    }
    /// Closing its input lets the program finish by itself; it is ended if it doesn't.
    func close() {
        writer.async { [stdin] in try? stdin.fileHandleForWriting.close() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [process] in if process.isRunning { process.terminate() } }
    }
}

/// JSON-RPC client for `codex app-server`, OpenAI's interface for local apps.
final class CodexServer: @unchecked Sendable {
    private struct State { var next = 0; var waiting: [Int: CheckedContinuation<JSONValue, Error>] = [:]; var ended: String? }
    private let state = Locked(State())
    private var process: LineProcess!
    private let onNotice: @Sendable (String, JSONValue) -> Void

    /// `onRequest` answers calls the server makes; anything it returns nil for is refused.
    init(program: URL, environment: [String: String] = [:], onNotice: @escaping @Sendable (String, JSONValue) -> Void = { _, _ in }, onRequest: @escaping @Sendable (String, JSONValue) async -> JSONValue? = { _, _ in nil }, onExit: @escaping @Sendable (String) -> Void = { _ in }) async throws {
        self.onNotice = onNotice
        process = try LineProcess(program, ["app-server"], environment: environment, onLine: { [weak self] m in
            guard let self else { return }
            let params = m["params"] ?? [:]
            if let method = m["method"]?.string {
                guard let id = m["id"] else { return onNotice(method, params) }
                Task {
                    if let r = await onRequest(method, params) { self.process.send(["id": id, "result": r]) }
                    else { self.process.send(["id": id, "error": ["code": -32601, "message": "Not available in Reverie"]]) }
                }
            } else if let id = m["id"]?.int, let c = state.with({ $0.waiting.removeValue(forKey: id) }) {
                if let e = m["error"] { c.resume(throwing: ReverieError(e["message"]?.string ?? "ChatGPT sign-in returned an error")) } else { c.resume(returning: m["result"] ?? [:]) }
            }
        }, onExit: { [state] _, text in
            let why = "Codex stopped unexpectedly." + (text.isEmpty ? "" : " " + text.suffix(300))
            let left = state.with { s in s.ended = why; let w = s.waiting; s.waiting = [:]; return w }
            for c in left.values { c.resume(throwing: ReverieError(why)) }
            onExit(why)
        })
        _ = try await request("initialize", ["clientInfo": ["name": "reverie", "title": "Reverie", "version": "1.0.0"], "capabilities": ["experimentalApi": true, "requestAttestation": false]])
        process.send(["method": "initialized", "params": [:]])
    }
    func request(_ method: String, _ params: JSONValue = [:]) async throws -> JSONValue {
        try await withCheckedThrowingContinuation { c in
            let (id, ended) = state.with { s -> (Int, String?) in
                s.next += 1
                if s.ended == nil { s.waiting[s.next] = c }
                return (s.next, s.ended)
            }
            if let ended { c.resume(throwing: ReverieError(ended)) } else { process.send(["id": .int(id), "method": .string(method), "params": params]) }
        }
    }
    func close() { process.close() }
}

/// Sign-in state for both providers, and the browser sign-in itself.
@MainActor @Observable
public final class Accounts {
    public private(set) var status: [AIProviderKind: AccountStatus] = [:]
    public private(set) var signingIn: AIProviderKind?
    public private(set) var error: String?
    @ObservationIgnored private var attempt: Task<Void, Never>?
    @ObservationIgnored private let programs: [AIProviderKind: URL]?
    @ObservationIgnored private let openURL: @MainActor (URL) -> Void

    /// `programs` replaces the search for installed programs in tests.
    public init(programs: [AIProviderKind: URL]? = nil, openURL: @escaping @MainActor (URL) -> Void) { self.programs = programs; self.openURL = openURL }
    func program(_ p: AIProviderKind) -> URL? { programs.map { $0[p] } ?? VendorApp.find(p) }

    @discardableResult public func refresh(_ p: AIProviderKind) async -> AccountStatus {
        let s = await read(p)
        status[p] = s
        return s
    }
    private func read(_ p: AIProviderKind) async -> AccountStatus {
        var s = AccountStatus()
        guard let app = program(p) else { return s }
        s.installed = true
        switch p {
        case .claude:
            guard let r = try? await Self.run(app, ["auth", "status"]).output, let v = try? JSONValue.parse(Data(r.utf8)) else { return s }
            s.signedIn = v["loggedIn"]?.bool ?? false
            s.email = v["email"]?.string; s.plan = v["subscriptionType"]?.string
        case .openAI:
            guard let c = try? await CodexServer(program: app) else { return s }
            defer { c.close() }
            guard let a = try? await c.request("account/read", ["refreshToken": false])["account"], a["type"]?.string == "chatgpt" else { return s }
            s.signedIn = true; s.email = a["email"]?.string; s.plan = a["planType"]?.string
        }
        return s
    }

    /// Opens the provider's own sign-in page. `done` runs only after a successful sign-in.
    public func signIn(_ p: AIProviderKind, done: @escaping @MainActor () -> Void) {
        guard signingIn == nil, let app = program(p) else { return }
        signingIn = p; error = nil
        attempt = Task {
            do {
                try await p == .claude ? signInToClaude(app) : signInToChatGPT(app)
                let s = await refresh(p)
                signingIn = nil
                if s.signedIn { done() } else { error = "The sign-in didn’t finish. Try again." }
            } catch {
                signingIn = nil
                if !Task.isCancelled, !(error is CancellationError) { self.error = error.localizedDescription }
            }
        }
    }
    public func cancelSignIn() { attempt?.cancel() }

    private func signInToClaude(_ app: URL) async throws {
        let r = try await Self.run(app, ["auth", "login"])
        try Task.checkCancellation()
        guard r.status == 0 else { throw ReverieError("Claude sign-in failed. " + r.output.split(separator: "\n").suffix(2).joined(separator: " ").suffix(300)) }
    }
    private func signInToChatGPT(_ app: URL) async throws {
        let (results, feed) = AsyncStream.makeStream(of: Result<Void, ReverieError>.self)
        let c = try await CodexServer(program: app, onNotice: { m, p in
            guard m == "account/login/completed" else { return }
            feed.yield(p["success"]?.bool == true ? .success(()) : .failure(ReverieError("ChatGPT sign-in failed. \(p["error"]?.string ?? "")")))
        }, onExit: { feed.yield(.failure(ReverieError($0))) })
        defer { c.close() }
        let r = try await c.request("account/login/start", ["type": "chatgpt"])
        guard let u = r["authUrl"]?.string.flatMap(URL.init), u.scheme == "https" else { throw ReverieError("ChatGPT sign-in returned no page to open.") }
        openURL(u)
        for await x in results { return try x.get() }
        if let id = r["loginId"] { _ = try? await c.request("account/login/cancel", ["loginId": id]) }
        throw CancellationError()
    }

    /// Runs a program to its end and returns what it printed. Cancelling the task ends the program.
    static func run(_ app: URL, _ args: [String]) async throws -> (status: Int32, output: String) {
        let p = Process(), out = Pipe(), input = Pipe(), text = Locked(Data())
        p.executableURL = app; p.arguments = args; p.environment = VendorApp.environment(); p.currentDirectoryURL = VendorApp.workFolder()
        p.standardOutput = out; p.standardError = out; p.standardInput = input   // left open: a closed input would read as an empty answer
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                let done = DispatchGroup()
                done.enter(); done.enter()
                out.fileHandleForReading.readabilityHandler = { h in let d = h.availableData; if d.isEmpty { h.readabilityHandler = nil; done.leave() } else { text.with { $0.append(d) } } }
                p.terminationHandler = { _ in done.leave() }
                do { try p.run() } catch { out.fileHandleForReading.readabilityHandler = nil; p.terminationHandler = nil; return c.resume(throwing: error) }
                done.notify(queue: .global()) { _ = input; c.resume(returning: (p.terminationStatus, text.with { String(decoding: $0, as: UTF8.self) })) }
                if Task.isCancelled { p.terminate() }
            }
        } onCancel: { if p.isRunning { p.terminate() } }
    }

    /// Models the signed-in account can use. An empty id means the plan's own default.
    public func models(_ p: AIProviderKind) async -> [String] {
        guard p == .openAI else { return [""] + p.defaultModels }
        guard let app = program(p), let c = try? await CodexServer(program: app) else { return [""] }
        defer { c.close() }
        let list = (try? await c.request("model/list"))?["data"]?.array ?? []
        return [""] + list.filter { $0["hidden"]?.bool != true }.compactMap { $0["model"]?.string }
    }
}
