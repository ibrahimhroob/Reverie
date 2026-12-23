import Foundation
import ReverieCore

enum CLI {
    static func main() async {
        var args = Array(CommandLine.arguments.dropFirst())
        guard let command = args.first else { return usage() }
        args.removeFirst()
        do {
            switch command {
            case "bench": try await Bench.run(args)
            case "tools": for t in EditorTools.all { print("\(t.name.padding(toLength: 22, withPad: " ", startingAt: 0)) \(t.description.prefix { $0 != "." }).") }
            case "tool": try await tool(args)
            case "export": try await export(args)
            case "ask": try await ask(args)
            case "mcp": try await StdioMCP.run(args)
            default: usage()
            }
        } catch { FileHandle.standardError.write(Data("error: \(error.localizedDescription)\n".utf8)); exit(1) }
    }
    static func usage() {
        print("""
        usage: reverie-cli <command>
          tools                                      list the editing tools
          tool <project.reverie> <name> [json]       run one tool; creates the project if it doesn't exist
          ask <project.reverie> [options] <request>   have Claude or ChatGPT edit the project; use - to read the request from stdin
              --with claude|chatgpt   --model <id>   --effort low|medium|high   --api-key (use a saved key instead of your account)
          export <project.reverie> <output> [options]
              --format hevc|h264|hevc10|proRes422|proRes422HQ|gif|audioM4A|audioWAV
              --quality small|balanced|high|max   --height <pixels>   --best
          mcp [--project <project.reverie>]          MCP server on stdin/stdout; without --project it edits the open app
          bench <video> [seconds]                    measure export speed
        """)
    }

    @MainActor static func open(_ path: String, create: Bool) throws -> EditorSession {
        let url = URL(fileURLWithPath: path)
        if FileManager.default.fileExists(atPath: path) { let s = EditorSession(); s.autosave = false; try s.open(url); s.autosave = true; return s }
        guard create else { throw ReverieError("No project at \(path)") }
        return EditorSession(Project(name: url.deletingPathExtension().lastPathComponent), fileURL: url)
    }
    @MainActor static func tool(_ a: [String]) async throws {
        guard a.count >= 2 else { return usage() }
        let s = try open(a[0], create: true)
        let args = a.count > 2 ? try JSONValue.parse(a[2]) : [:]
        let r = await EditorTools.run(a[1], args, in: s)
        await s.waitForExport()
        s.saveNow()
        print(r.text)
        for (i, d) in r.images.enumerated() {
            let u = Paths.unused(FileManager.default.temporaryDirectory.appendingPathComponent("reverie-frame-\(i).jpg"))
            try d.write(to: u); print("image: \(u.path)")
        }
        if r.isError { exit(1) }
    }
    @MainActor static func ask(_ a: [String]) async throws {
        var provider = AIProviderKind.claude, method = ConnectionMethod.account, model: String?, effort = "medium", words: [String] = [], i = 1
        guard a.count >= 2 else { return usage() }
        func value() throws -> String { i += 1; guard i < a.count else { throw ReverieError("\(a[i - 1]) needs a value") }; return a[i] }
        while i < a.count {
            switch a[i] {
            case "--with": let v = try value(); guard let p = ["claude": AIProviderKind.claude, "chatgpt": .openAI][v] else { throw ReverieError("Choose claude or chatgpt") }; provider = p
            case "--model": model = try value()
            case "--effort": effort = try value(); guard Agent.efforts.contains(effort) else { throw ReverieError("Effort is \(Agent.efforts.joined(separator: ", "))") }
            case "--api-key": method = .apiKey
            default: words.append(a[i])
            }
            i += 1
        }
        let request = words == ["-"] ? String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self) : words.joined(separator: " ")
        guard !request.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ReverieError("What should it do? Put the request after the project.") }
        let s = try open(a[0], create: true), agent = Agent(session: s, accounts: Accounts { _ in }, provider: provider, method: method, model: model, effort: effort)
        guard await agent.isConnected() else { throw ReverieError("Not signed in to \(provider.title). Open Reverie and connect it in Settings.") }
        agent.send(request)
        // Prints each part as it completes: text once the next part begins, steps once they finish.
        var shown = 0
        func flush(_ all: Bool) {
            guard let e = agent.entries.last else { return }
            while shown < e.parts.count {
                switch e.parts[shown] {
                case .text(_, let t): guard all || shown + 1 < e.parts.count else { return }; print("\n\(t)\n")
                case .step(let q): guard all || q.state != .running else { return }; print("  \(q.state == .failed ? "✗" : "✓") \(EditorTools.title(q.tool)) \(q.detail)\(q.state == .failed ? "\n      " + q.result : "")")
                }
                shown += 1; fflush(stdout)
            }
        }
        while agent.isRunning { flush(false); try await Task.sleep(for: .milliseconds(200)) }
        flush(true)
        await s.waitForExport(); s.saveNow()
        let failure = agent.entries.last?.error; agent.reset()
        if let failure { throw ReverieError(failure) }
    }
    @MainActor static func export(_ a: [String]) async throws {
        guard a.count >= 2 else { return usage() }
        let p = try open(a[0], create: false).project
        var s = ExportSettings(), i = 2
        func value() throws -> String { i += 1; guard i < a.count else { throw ReverieError("\(a[i - 1]) needs a value") }; return a[i] }
        while i < a.count {
            switch a[i] {
            case "--format": let v = try value(); guard let f = ExportSettings.Format(rawValue: v) else { throw ReverieError("Unknown format '\(v)'") }; s.format = f
            case "--quality": let v = try value(); guard let q = ExportSettings.Quality(rawValue: v) else { throw ReverieError("Unknown quality '\(v)'") }; s.quality = q
            case "--height": let v = try value(); guard let n = Int(v), (64...8192).contains(n) else { throw ReverieError("Height must be 64 to 8192") }; s.resolution = n
            case "--best": s.bestCompression = true
            default: throw ReverieError("Unknown option \(a[i])")
            }
            i += 1
        }
        let out = Paths.unused(URL(fileURLWithPath: a[1]))
        let shown = Locked(-10)
        let r = try await Exporter.export(p, to: out, settings: s) { q in
            let n = Int(q.fraction * 100)
            if shown.with({ if n >= $0 + 10 { $0 = n; return true }; return false }) { FileHandle.standardError.write(Data("\(n)%\n".utf8)) }
        }
        print("\(r.url.path)  \(r.frames) frames in \(String(format: "%.1f", r.seconds))s (\(Int(r.fps)) fps, \(String(format: "%.1f", Double(r.bytes) / 1e6)) MB)")
    }
}

/// MCP over stdin/stdout, for apps that launch their servers as a command.
enum StdioMCP {
    static func run(_ a: [String]) async throws {
        var reply: (JSONValue) async -> JSONValue?
        if let i = a.firstIndex(of: "--project") {
            guard i + 1 < a.count else { return CLI.usage() }
            let s = try await CLI.open(a[i + 1], create: true), h = await MCPHandler(s)
            reply = { m in let r = await h.handle(m); await s.saveNow(); return r }
        } else {
            let url = URL(string: "http://127.0.0.1:\(MCPServer.defaultPort)/mcp")!, token = MCPServer.savedToken()
            reply = { m in
                var q = URLRequest(url: url, timeoutInterval: 3600)
                q.httpMethod = "POST"; q.httpBody = m.data()
                q.setValue("application/json", forHTTPHeaderField: "Content-Type"); q.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                do {
                    let (d, r) = try await URLSession.shared.data(for: q)
                    if (r as? HTTPURLResponse)?.statusCode == 202 { return nil }
                    return try JSONValue.parse(d)
                } catch {
                    guard let id = m["id"] else { return nil }
                    return ["jsonrpc": "2.0", "id": id, "error": ["code": -32000, "message": "Reverie isn't reachable. Open the app and turn on Settings > Connections > Local AI apps."]]
                }
            }
        }
        while let line = readLine() {
            guard !line.isEmpty else { continue }
            guard let m = try? JSONValue.parse(line) else { print(#"{"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"Invalid JSON"}}"#); fflush(stdout); continue }
            if let r = await reply(m) { print(r.text()); fflush(stdout) }
        }
    }
}

enum Bench {
    static func project(_ a: MediaAsset, _ seconds: Double, w: Int, h: Int, fps: Double, _ level: String) throws -> Project {
        var p = Project(name: "bench")
        p.settings.width = w; p.settings.height = h; p.settings.fps = fps
        p.assets = [a]
        var t = 0.0
        while t < seconds - 0.01 { let d = min(a.duration, seconds - t); try p.place(asset: a, at: t, track: p.tracks[0].id, duration: d); t += d }
        guard level != "plain" else { return p }
        for i in p.tracks[0].clips.indices { p.tracks[0].clips[i].grade = Looks.find("cinematic")!.grade; p.tracks[0].clips[i].effects.vignette = 0.3; p.tracks[0].clips[i].effects.sharpen = 0.3 }
        let v2 = p.addTrack(.video), v3 = p.addTrack(.video)
        var pip = Clip(.media(a.id), start: 0, duration: min(seconds, a.duration - 1))
        pip.sourceIn = 1; pip.transform.scale = 0.3; pip.transform.x = 0.3; pip.transform.y = -0.3; pip.effects.cornerRadius = 0.2; pip.effects.shadow = 0.6
        try p.insert(pip, track: v2)
        var title = TitlePresets.find("lowerThird")!.content; title.text = "Benchmark\nReverie"
        try p.insert(Clip(.text(title), start: 0, duration: seconds), track: v3)
        if level == "heavy" {
            for i in p.tracks[0].clips.indices { p.tracks[0].clips[i].effects.glow = 0.5; p.tracks[0].clips[i].effects.grain = 0.2 }
            var adj = Clip(.adjustment, start: 0, duration: seconds); adj.grade.contrast = 0.1; adj.effects.vignette = 0.2
            try p.insert(adj, track: p.addTrack(.video))
        }
        return p
    }
    static func run(_ args: [String]) async throws {
        guard let path = args.first else { return CLI.usage() }
        let a = try await MediaStore.shared.probe(URL(fileURLWithPath: path)), seconds = args.count > 1 ? Double(args[1]) ?? 10 : 10
        print("source: \(a.name) \(a.width)x\(a.height) \(Int(a.fps.rounded()))fps \(a.codec)")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("reverie-bench-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        func row(_ name: String, _ p: Project, _ s: ExportSettings) async throws {
            let r = try await Exporter.export(p, to: dir.appendingPathComponent(UUID().uuidString + "." + s.format.fileExtension), settings: s)
            print(name.padding(toLength: 34, withPad: " ", startingAt: 0) + String(format: "%6.0f fps  %5.1fx real time  %5.2fs  %6.1f MB", r.fps, p.duration / r.seconds, r.seconds, Double(r.bytes) / 1e6))
        }
        // First export pays for shader and pipeline warm-up, so it isn't reported.
        _ = try await Exporter.export(project(a, 1, w: 1920, h: 1080, fps: 30, "heavy"), to: dir.appendingPathComponent("warm.mp4"), settings: ExportSettings())
        for level in ["plain", "styled", "heavy"] {
            try await row("4K60 HEVC, \(level)", project(a, seconds, w: 3840, h: 2160, fps: 60, level), ExportSettings(format: .hevc))
        }
        try await row("4K60 HEVC, best compression", project(a, seconds, w: 3840, h: 2160, fps: 60, "styled"), ExportSettings(format: .hevc, bestCompression: true))
        try await row("4K60 ProRes 422, styled", project(a, seconds, w: 3840, h: 2160, fps: 60, "styled"), ExportSettings(format: .proRes422))
        try await row("1080p60 HEVC, styled", project(a, seconds, w: 1920, h: 1080, fps: 60, "styled"), ExportSettings(format: .hevc))
        try await row("1080p60 H.264, styled", project(a, seconds, w: 1920, h: 1080, fps: 60, "styled"), ExportSettings(format: .h264))
    }
}
