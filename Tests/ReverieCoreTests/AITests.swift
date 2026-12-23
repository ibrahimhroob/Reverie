import Testing
import Foundation
import Network
@testable import ReverieCore

/// Local stand-in for a provider: replays scripted responses and records what the app sent.
final class MockAPI: @unchecked Sendable {
    struct Request { var path: String; var headers: String; var body: JSONValue }
    let listener: NWListener, script: Locked<[(status: Int, body: String)]>, requests = Locked<[Request]>([])
    init(_ script: [(Int, String)]) async throws {
        self.script = Locked(script.map { (status: $0.0, body: $0.1) })
        listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { [unowned self] c in c.start(queue: .global()); read(c, Data()) }
        await withCheckedContinuation { (k: CheckedContinuation<Void, Never>) in listener.stateUpdateHandler = { if case .ready = $0 { k.resume() } }; listener.start(queue: .global()) }
    }
    var url: URL { URL(string: "http://127.0.0.1:\(listener.port!.rawValue)")! }
    private func read(_ c: NWConnection, _ b: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 22) { [self] d, _, _, _ in
            guard let d else { return c.cancel() }
            let all = b + d
            guard let s = all.range(of: Data("\r\n\r\n".utf8)) else { return read(c, all) }
            let head = String(decoding: all[..<s.lowerBound], as: UTF8.self)
            let n = head.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("content-length:") }.flatMap { Int($0.split(separator: ":")[1].trimmingCharacters(in: .whitespaces)) } ?? 0
            guard all.count - s.upperBound >= n else { return read(c, all) }
            requests.with { $0.append(Request(path: head.split(separator: " ")[1].description, headers: head.lowercased(), body: (try? JSONValue.parse(Data(all[s.upperBound...]))) ?? .null)) }
            let r = script.with { $0.isEmpty ? (status: 500, body: "{}") : $0.removeFirst() }
            c.send(content: Data("HTTP/1.1 \(r.status) X\r\nretry-after: 0\r\nContent-Type: text/event-stream\r\nContent-Length: \(r.body.utf8.count)\r\nConnection: close\r\n\r\n\(r.body)".utf8), completion: .contentProcessed { _ in c.cancel() })
        }
    }
}

func sse(_ events: [JSONValue]) -> String { events.map { "event: \($0["type"]!.string!)\ndata: \($0.text())\n\n" }.joined() }

@MainActor @Suite struct AITests {
    func session() async throws -> (EditorSession, MediaAsset) {
        let s = EditorSession(); s.autosave = false
        return (s, try await s.importMedia([Fixtures.url("a30.mp4")])[0])
    }
    func claudeTool(_ i: Int, _ id: String, _ name: String, _ json: String) -> [JSONValue] {
        let mid = json.index(json.startIndex, offsetBy: json.count / 2)
        return [["type": "content_block_start", "index": .int(i), "content_block": ["type": "tool_use", "id": .string(id), "name": .string(name), "input": [:]]],
                ["type": "content_block_delta", "index": .int(i), "delta": ["type": "input_json_delta", "partial_json": .string(String(json[..<mid]))]],
                ["type": "content_block_delta", "index": .int(i), "delta": ["type": "input_json_delta", "partial_json": .string(String(json[mid...]))]],
                ["type": "content_block_stop", "index": .int(i)]]
    }
    func claudeEnd(_ stop: String) -> [JSONValue] { [["type": "message_delta", "delta": ["stop_reason": .string(stop)], "usage": ["output_tokens": 9]], ["type": "message_stop"]] }
    let claudeStart: JSONValue = ["type": "message_start", "message": ["id": "m", "usage": ["input_tokens": 5, "cache_read_input_tokens": 100]]]

    @Test func claudeEditsTheTimeline() async throws {
        let (s, a) = try await session()
        let first = sse([claudeStart, ["type": "content_block_start", "index": 0, "content_block": ["type": "thinking", "thinking": "", "signature": ""]],
                         ["type": "content_block_delta", "index": 0, "delta": ["type": "thinking_delta", "thinking": "Placing the clip"]], ["type": "content_block_delta", "index": 0, "delta": ["type": "signature_delta", "signature": "sig=="]], ["type": "content_block_stop", "index": 0]]
            + claudeTool(1, "t1", "add_clips", #"{"clips":[{"asset_id":"\#(a.id)","source_in":1,"source_out":4}]}"#) + claudeTool(2, "t2", "set_canvas", #"{"aspect":"2:7"}"#) + claudeTool(3, "t3", "split", #"{"times":[1"#) + claudeEnd("tool_use"))
        let second = sse([claudeStart, ["type": "content_block_start", "index": 0, "content_block": ["type": "text", "text": ""]], ["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": "Added "]], ["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": "it."]], ["type": "content_block_stop", "index": 0]] + claudeEnd("end_turn"))
        let api = try await MockAPI([(529, #"{"error":{"message":"overloaded"}}"#), (200, first), (200, second), (200, second)])
        let agent = Agent(session: s)
        agent.makeProvider = { ClaudeProvider(model: "claude-opus-5-6", effort: "medium", credential: .apiKey("k"), system: EditorTools.instructions, tools: EditorTools.all, base: api.url) }
        agent.send("Add seconds 1 to 4"); await agent.wait()
        #expect(agent.entries.last?.error == nil && agent.entries.last?.text == "Added it.", "\(agent.entries)")
        #expect(abs(s.project.duration - 3) < 0.001 && s.project.allClips.count == 2)

        let r = api.requests.current
        #expect(r.count == 3 && r[1].path == "/v1/messages" && r[1].headers.contains("x-api-key: k") && r[1].headers.contains("anthropic-version: 2026-10-21"))
        #expect(r[1].body["tools"]?.array?.count == EditorTools.all.count && r[1].body["temperature"] == nil)
        let m = r[2].body["messages"]!.array!
        #expect(m.count == 3 && m[1]["content"]?[0] == ["type": "thinking", "thinking": "Placing the clip", "signature": "sig=="], "reasoning goes back unchanged")
        let res = m[2]["content"]!.array!
        #expect(res.count == 3 && res[0]["is_error"] == nil && res[1]["is_error"] == true && res[2]["content"]?[0]?["text"]?.string?.contains("INVALID_JSON") == true)
        agent.send("Thanks"); await agent.wait()
        let last = api.requests.current[3].body
        #expect(Array(last["messages"]!.array!.prefix(3)) == m && last["system"] == r[2].body["system"] && last["tools"] == r[2].body["tools"], "history is append-only")
        #expect(s.undo() == "AI: Add seconds 1 to 4" && s.project.allClips.isEmpty, "a whole request is one undo step")
    }

    @Test func chatGPTEditsTheTimeline() async throws {
        let (s, a) = try await session()
        func call(_ i: Int, _ id: String, _ name: String, _ args: String) -> [JSONValue] {
            let item: JSONValue = ["type": "function_call", "id": .string("fc_\(id)"), "call_id": .string(id), "name": .string(name), "arguments": .string(args)]
            return [["type": "response.output_item.added", "output_index": .int(i), "item": item], ["type": "response.function_call_arguments.delta", "output_index": .int(i), "delta": .string(args)], ["type": "response.output_item.done", "output_index": .int(i), "item": item]]
        }
        let reasoning: JSONValue = ["type": "reasoning", "id": "rs_1", "summary": [], "encrypted_content": "abc"]
        let done: JSONValue = ["type": "response.completed", "response": ["usage": ["input_tokens": 10, "output_tokens": 3, "input_tokens_details": ["cached_tokens": 4]]]]
        let one = sse([["type": "response.output_item.done", "output_index": 0, "item": reasoning]] + call(1, "c1", "add_clips", #"{"clips":[{"asset_id":"\#(a.id)","source_out":2}]}"#) + call(2, "c2", "view_timeline", #"{"times":[0.5]}"#) + [done])
        let msg: JSONValue = ["type": "message", "role": "assistant", "phase": "final_answer", "content": [["type": "output_text", "text": "Done."]]]
        let two = sse([["type": "response.output_text.delta", "delta": "Done."], ["type": "response.output_item.done", "output_index": 0, "item": msg], done])
        let api = try await MockAPI([(200, one), (200, two)])
        let agent = Agent(session: s)
        agent.makeProvider = { OpenAIProvider(model: "gpt-6.3-astra", effort: "medium", key: "k", system: EditorTools.instructions, tools: EditorTools.all, base: api.url) }
        agent.send("Add the first two seconds"); await agent.wait()
        #expect(agent.entries.last?.error == nil && agent.entries.last?.text == "Done.", "\(agent.entries)")
        #expect(abs(s.project.duration - 2) < 0.001)
        let r = api.requests.current, input = r[1].body["input"]!.array!
        #expect(r[0].path == "/v1/responses" && r[0].body["store"] == false && r[0].headers.contains("authorization: bearer k"))
        #expect(input[1] == reasoning && input.filter { $0["type"] == "function_call_output" }.count == 2)
        #expect(input.last?["output"]?[1]?["image_url"]?.string?.hasPrefix("data:image/jpeg;base64,") == true, "the model can see frames")
    }

    @Test func apiProblemsAreExplained() async throws {
        let (s, _) = try await session()
        for (script, expect) in [([(401, #"{"error":{"message":"invalid x-api-key"}}"#)], "API key"), ([(200, sse([claudeStart] + claudeEnd("refusal")))], "declined"), ([(200, sse([claudeStart]))], "dropped")] as [([(Int, String)], String)] {
            let api = try await MockAPI(script), agent = Agent(session: s)
            agent.makeProvider = { ClaudeProvider(model: "claude-opus-5-6", effort: "low", credential: .apiKey("k"), system: "s", tools: [], base: api.url) }
            agent.send("hi"); await agent.wait()
            #expect(agent.entries.last?.error?.contains(expect) == true, "\(agent.entries.last?.error ?? "none")")
        }
    }

    @Test func mcpServerIsLockedDownAndWorks() async throws {
        let (s, _) = try await session()
        let server = MCPServer(session: s, port: UInt16.random(in: 20000...50000), token: String(repeating: "x", count: 48))
        try await server.start(); defer { server.stop() }
        func post(_ m: JSONValue, _ headers: [String: String]) async throws -> (Int, JSONValue?) {
            let (d, r) = try await URLSession.shared.data(for: HTTP.request(URL(string: server.url)!, headers, m))
            return ((r as! HTTPURLResponse).statusCode, try? JSONValue.parse(d))
        }
        let auth = ["Authorization": "Bearer \(server.token)"], list: JSONValue = ["jsonrpc": "2.0", "id": 1, "method": "tools/list"]
        #expect(try await post(list, [:]).0 == 401)
        #expect(try await post(list, auth.merging(["Origin": "https://evil.example"]) { $1 }).0 == 403)
        #expect(try await post(["jsonrpc": "2.0", "method": "notifications/initialized"], auth).0 == 202)
        #expect(try await post(list, auth).1?["result"]?["tools"]?.array?.count == EditorTools.all.count)
        let call = try await post(["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": "get_project", "arguments": [:]]], auth).1
        #expect(call?["result"]?["isError"] == false && call?["result"]?["content"]?[0]?["text"]?.string?.contains("a30.mp4") == true)
    }

    /// Calls every tool with realistic arguments on real media.
    @Test func everyToolWorks() async throws {
        let s = EditorSession(); s.autosave = false
        var used = Set<String>()
        @discardableResult func call(_ n: String, _ a: JSONValue = [:], fails: Bool = false) async -> JSONValue {
            used.insert(n)
            let o = await EditorTools.run(n, a, in: s)
            #expect(o.isError == fails, "\(n): \(o.text)"); #expect(s.project.problems().isEmpty, "\(n): \(s.project.problems())")
            return (try? JSONValue.parse(o.text)) ?? ["images": .int(o.images.count)]
        }
        let m = await call("import_media", ["paths": .array(["a30.mp4", "b30.mp4", "green.mp4", "still.png", "voice.wav", "beat.m4a"].map { .string(Fixtures.url($0).path) })])
        let ids = Dictionary(uniqueKeysWithValues: m["media"]!.array!.map { ($0["name"]!.string!, $0["asset_id"]!) })
        #expect(await call("view_media", ["asset_id": ids["a30.mp4"]!, "count": 3])["images"] == 3)
        let c = await call("add_clips", ["clips": [["asset_id": ids["a30.mp4"]!, "source_out": 6, "with_audio": false], ["asset_id": ids["b30.mp4"]!, "with_audio": false], ["asset_id": ids["still.png"]!, "duration": 3]]])
        let v = c["clips"]!.array!.map { $0["clip_id"]! }
        let voice = await call("add_clips", ["clips": [["asset_id": ids["voice.wav"]!, "start": 0]]])["clips"]![0]!["clip_id"]!
        let mt = await call("manage_track", ["action": "add", "kind": "audio", "name": "Music", "sync_lock": false])["track_id"]!
        let music = await call("add_clips", ["clips": [["asset_id": ids["beat.m4a"]!, "start": 0, "track_id": mt]]])["clips"]![0]!["clip_id"]!
        await call("transcribe"); #expect(await call("get_transcript", ["words": true])["sentences"]!.array!.count >= 2)
        let before = s.project.duration
        #expect(await call("correct_transcript", ["asset_id": ids["voice.wav"]!, "corrections": [["find": "not said", "text": "x"]]])["not_applied"]?.array?.count == 1)
        await call("correct_transcript", ["asset_id": ids["voice.wav"]!, "corrections": [["text": "x"]]], fails: true)
        await call("add_sounds", ["sounds": [["sound": "pop", "start": 1]]]); await call("add_sounds", ["sounds": [["sound": "trumpet", "start": 1]]], fails: true)
        await call("undo")
        await call("remove_silences", ["min_silence": 0.8]); #expect(s.project.audioTracks[0].end < before && s.project.clip(music.string!)!.duration > 19)
        await call("remove_filler_words"); await call("duck_music", ["clip_ids": [music]]); await call("normalize_loudness", ["target_lufs": -16])
        await call("set_audio", ["clip_ids": [voice], "voice_isolation": 0.8, "eq": "voice", "fade_in": 0.1])
        await call("set_layout", ["clip_ids": [v[2]], "fit": "fill", "opacity": 0.9]); await call("set_color", ["clip_ids": [v[0], v[1]], "look": "cinematic", "exposure": 0.2]); await call("set_effects", ["clip_ids": [v[0]], "vignette": 0.3, "chroma_key": ["enabled": false]])
        await call("set_transition", ["all_cuts": true, "kind": "crossfade"]); await call("animate", ["clip_ids": [v[2]], "preset": "zoomIn"]); await call("animate", ["clip_ids": [v[0]], "property": "opacity", "keyframes": [["time": 0, "value": 0], ["time": 0.5, "value": 1]]])
        let t = await call("add_text", ["text": "Hello", "start": 0.5, "preset": "lowerThird"])["clip_id"]!
        await call("edit_text", ["clip_ids": [t], "text": "Hi there", "style": ["color": "#FFCC00"]]); await call("add_captions", ["preset": "bold"])
        await call("add_layer", ["kind": "adjustment", "start": 0, "duration": 2]); await call("detect_beats", ["clip_id": music, "add_markers": true, "every": 4]); await call("detect_scenes", ["clip_id": v[1]])
        await call("get_clip", ["clip_id": v[0]]); await call("trim_clip", ["clip_id": v[2], "end": .number(s.project.clip(v[2].string!)!.end - 0.5)]); await call("slip_clip", ["clip_id": v[0], "seconds": 0.5])
        await call("split", ["times": [1.0, 1.5], "clip_id": v[0]]); await call("freeze_frame", ["clip_id": v[0], "time": 0.5, "duration": 1]); await call("set_speed", ["clip_ids": [v[2]], "speed": 2], fails: true); await call("set_speed", ["clip_ids": [v[1]], "speed": 1.5])
        await call("move_clips", ["clip_ids": [t], "by": 0.5]); await call("cut_ranges", ["ranges": [["start": 1, "end": 1.4]]]); await call("set_markers", ["markers": [["time": 1, "label": "Here"]]])
        await call("set_canvas", ["aspect": "9:16", "fps": 24]); #expect(s.project.settings.width == 1080 && s.project.settings.height == 1920)
        await call("auto_reframe", ["clip_ids": [v[1]]]); await call("stabilize", ["clip_ids": [v[1]]]); #expect(await call("view_timeline", ["times": [0.5, 2]])["images"] == 2)
        await call("delete_clips", ["clip_ids": [t]]); await call("undo"); await call("get_project")
        await call("delete_clips", ["clip_ids": ["nope"]], fails: true); await call("set_color", ["clip_ids": [v[0]], "contrast": 9], fails: true)
        used.insert("export_video"); used.insert("get_export_status")   // these write to ~/Movies; ExportTests covers the exporter
        let u = Fixtures.out("mp4"); _ = try s.startExport(ExportSettings(resolution: 360), to: u); await s.waitForExport()
        guard case .finished = s.export else { Issue.record("export: \(s.export)"); return }
        #expect(Set(EditorTools.all.map(\.name)).subtracting(used).isEmpty, "untested: \(Set(EditorTools.all.map(\.name)).subtracting(used))")
    }
}
