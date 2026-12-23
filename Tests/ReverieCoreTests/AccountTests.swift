import Testing
import Foundation
@testable import ReverieCore

/// Stand-ins for the providers' programs. They speak the same protocols and log how they were started.
private let fakeClaude = #"""
#!/usr/bin/env python3
import sys,json,os,time,urllib.request,threading
D=os.path.dirname(os.path.abspath(__file__)); a=sys.argv[1:]
def log(o): open(D+'/log','a').write(json.dumps(o)+'\n')
def out(o): sys.stdout.write(json.dumps(o)+'\n'); sys.stdout.flush()
if a[:2]==['auth','status']:
    print(json.dumps({"loggedIn":os.path.exists(D+'/signed'),"email":"me@example.com","subscriptionType":"pro"} if os.path.exists(D+'/signed') else {"loggedIn":False})); sys.exit(0)
if a[:2]==['auth','login']:
    mode=open(D+'/login').read()
    if mode=='wait': time.sleep(30)
    if mode=='fail': print('Login failed: access denied'); sys.exit(1)
    open(D+'/signed','w').write(''); sys.exit(0)
cfg=json.load(open(a[a.index('--mcp-config')+1]))['mcpServers']['reverie']; log({"args":a,"env":sorted(os.environ),"cfg":cfg,"cwd":os.listdir('.')})
def rpc(m,p,token=os.environ['REVERIE_TOKEN']):
    r=urllib.request.Request(cfg['url'],json.dumps({"jsonrpc":"2.0","id":1,"method":m,"params":p}).encode(),{"Authorization":"Bearer "+token,"Content-Type":"application/json"})
    return json.load(urllib.request.urlopen(r))['result']
def text(t): out({"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":t}}})
def result(**k): out({"type":"result","subtype":"success","is_error":False,"result":"ok","usage":{"input_tokens":3,"cache_read_input_tokens":100,"output_tokens":7},**k})
stop=threading.Event(); n=0
def turn(t):
    global n; n+=1
    if 'signed out' in t: return result(is_error=True,result="Not logged in · Please run /login")
    if 'crash' in t: sys.stderr.write('boom'); sys.stderr.flush(); os._exit(3)
    if 'hang' in t: return
    if 'story' in t:
        text('Once'); stop.wait(10); log({"stopped":stop.is_set()}); r=rpc('tools/call',{"name":"add_text","arguments":{"text":"late","start":0}}); log({"late":r}); return result(is_error=True,subtype="error_during_execution",result=None)
    tools=[x['name'] for x in rpc('tools/list',{})['tools']]; log({"tools":len(tools),"turn":n})
    text('Adding '); text('it.')
    for c in json.loads(t.split('CALLS')[1].split('END')[0]): log({"call":rpc('tools/call',{"name":c[0],"arguments":c[1]})['content'][0]['text'][:200]})
    text('Done.'); result()
for l in sys.stdin:
    m=json.loads(l)
    if m['type']=='control_request': stop.set(); log({"interrupt":m['request']['subtype']})
    else: stop.clear(); threading.Thread(target=turn,args=(m['message']['content'][0]['text'],),daemon=True).start()
"""#

private let fakeCodex = #"""
#!/usr/bin/env python3
import sys,json,os,threading,time
D=os.path.dirname(os.path.abspath(__file__)); replies={}; ev=threading.Event(); stop=threading.Event(); lock=threading.Lock()
def log(o): open(D+'/log','a').write(json.dumps(o)+'\n')
def out(o):
    with lock: sys.stdout.write(json.dumps(o)+'\n'); sys.stdout.flush()
def note(m,p): out({"method":m,"params":p})
def ask(m,p):
    ev.clear(); out({"id":900,"method":m,"params":p}); ev.wait(10); return replies.pop(900)
def turn(t):
    note('turn/started',{})
    if 'limit' in t: return note('turn/completed',{"turn":{"id":"t1","status":"failed","error":{"message":"Resets at 5pm.","codexErrorInfo":"usageLimitExceeded"}}})
    if 'story' in t:
        note('item/agentMessage/delta',{"delta":"Once"}); stop.wait(10); log({"stopped":stop.is_set()}); return note('turn/completed',{"turn":{"id":"t1","status":"interrupted","error":None}})
    log({"shell":ask('item/commandExecution/requestApproval',{"command":"rm"})})
    note('item/started',{"item":{"type":"agentMessage"}}); note('item/agentMessage/delta',{"delta":"Working on it."})
    for c in json.loads(t.split('CALLS')[1].split('END')[0]): log({"call":str(ask('item/tool/call',{"callId":"c%d"%time.time_ns(),"tool":c[0],"arguments":c[1]}))[:300]})
    note('item/started',{"item":{"type":"agentMessage"}}); note('item/agentMessage/delta',{"delta":"Done."})
    note('thread/tokenUsage/updated',{"tokenUsage":{"total":{"inputTokens":50,"cachedInputTokens":20,"outputTokens":5}}}); note('turn/completed',{"turn":{"id":"t1","status":"completed","error":None}})
for l in sys.stdin:
    m=json.loads(l); k=m.get('method'); p=m.get('params') or {}
    if k is None: replies[m['id']]=m.get('result',m.get('error')); ev.set(); continue
    if 'id' not in m: continue
    r={}
    if k=='account/read': r={"account":{"type":"chatgpt","email":"me@example.com","planType":"plus"} if os.path.exists(D+'/signed') else None}
    if k=='account/login/start':
        r={"type":"chatgpt","loginId":"L1","authUrl":"https://auth.example.com/x"}; mode=open(D+'/login').read()
        def finish():
            time.sleep(.1)
            if mode=='ok': open(D+'/signed','w').write('')
            note('account/login/completed',{"loginId":"L1","success":mode=='ok',"error":None if mode=='ok' else 'access denied'})
        if mode!='wait': threading.Thread(target=finish).start()
    if k=='account/login/cancel': log({"cancel":p['loginId']})
    if k=='model/list': r={"data":[{"model":"gpt-a","hidden":False},{"model":"gpt-b","hidden":True}]}
    if k=='thread/start': log({"thread":{x:p[x] for x in p if x not in('dynamicTools','baseInstructions')},"tools":len(p['dynamicTools']),"env":sorted(os.environ)}); r={"thread":{"id":"T"},**({} if os.path.exists(D+'/old') else {"isolatedDynamicTools":True})}
    if k=='turn/start': stop.clear(); r={"turn":{"id":"t1"}}; threading.Thread(target=turn,args=(p['input'][0]['text'],),daemon=True).start()
    if k=='turn/interrupt': log({"interrupt":p['turnId']}); stop.set()
    out({"id":m['id'],"result":r})
"""#

@MainActor @Suite(.serialized) struct AccountTests {
    struct Bench { var agent: Agent, session: EditorSession, asset: MediaAsset, dir: URL
        func log() -> [JSONValue] { ((try? String(contentsOf: dir.appendingPathComponent("log"), encoding: .utf8)) ?? "").split(separator: "\n").compactMap { try? JSONValue.parse(Data($0.utf8)) } }
        func put(_ n: String, _ t: String = "") { try? Data(t.utf8).write(to: dir.appendingPathComponent(n)) }
    }
    func bench(_ p: AIProviderKind, opened: Locked<[URL]> = Locked([])) async throws -> Bench {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fake-\(UUID().uuidString)"); try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let app = dir.appendingPathComponent("program"); FileManager.default.createFile(atPath: app.path, contents: Data((p == .claude ? fakeClaude : fakeCodex).utf8), attributes: [.posixPermissions: 0o755])
        let s = EditorSession(); s.autosave = false
        let a = try await s.importMedia([Fixtures.url("a30.mp4")])[0], agent = Agent(session: s, accounts: Accounts(programs: [p: app]) { u in opened.with { $0.append(u) } })
        agent.provider = p; agent.use(.account, for: p)
        return Bench(agent: agent, session: s, asset: a, dir: dir)
    }
    func done(_ b: Bench) { b.agent.reset(); for p in AIProviderKind.allCases { UserDefaults.standard.removeObject(forKey: "connection.\(p.rawValue)") }; UserDefaults.standard.removeObject(forKey: "provider"); try? FileManager.default.removeItem(at: b.dir) }
    func until(_ what: String, _ ok: () -> Bool) async { for _ in 0..<400 where !ok() { try? await Task.sleep(for: .milliseconds(20)) }; #expect(ok(), "\(what)") }

    @Test(arguments: AIProviderKind.allCases) func accountChatEdits(_ p: AIProviderKind) async throws {
        setenv("ANTHROPIC_API_KEY", "should-not-leak", 1); defer { unsetenv("ANTHROPIC_API_KEY") }
        let b = try await bench(p); defer { done(b) }
        let ask = #"Go CALLS[["add_clips",{"clips":[{"asset_id":"\#(b.asset.id)","source_out":3}]}],["split",{"times":[1.5]}],["split",{"times":[1],"clip_id":"nope"}],["view_timeline",{"times":[1]}]]END"#
        b.agent.send(ask); await b.agent.wait()
        let e = b.agent.entries.last!
        #expect(e.error == nil && e.text.hasSuffix("Done."), "\(e)")
        #expect(b.session.project.duration == 3 && b.session.project.tracks[0].clips.count == 2)
        let steps = e.parts.compactMap { if case .step(let s) = $0 { s } else { nil } }
        #expect(steps.map(\.state) == [.done, .done, .failed, .done] && steps.map(\.tool) == ["add_clips", "split", "split", "view_timeline"], "\(steps.map { "\($0.tool) \($0.state) \($0.result)" })")
        #expect(b.agent.usage.output > 0 && !b.agent.isRunning)
        #expect(b.session.undo()?.hasPrefix("AI:") == true && b.session.project.allClips.isEmpty, "the whole request is one undo")
        b.agent.send("Again CALLS[]END"); await b.agent.wait(); #expect(b.agent.entries.last?.error == nil)

        let log = b.log(), start = log[0], env = start["env"]!.array!.compactMap(\.string)
        #expect(!env.contains("ANTHROPIC_API_KEY"), "an exported key must not replace the account")
        if p == .claude {
            let args = start["args"]!.array!.compactMap(\.string)
            #expect(args[args.firstIndex(of: "--tools")! + 1] == "" && args.contains("--strict-mcp-config") && args.contains("dontAsk") && !args.contains("--model"))
            #expect(start["cfg"]?["headers"]?["Authorization"]?.string == "Bearer ${REVERIE_TOKEN}" && start["cwd"]?.array?.isEmpty == true)
            #expect(log.filter { $0["args"] != nil }.count == 1 && log.compactMap { $0["turn"]?.int } == [1, 2], "one process holds the conversation")
        } else {
            let t = start["thread"]!
            #expect(t["isolatedDynamicTools"]?.bool == true && t["environments"]?.array?.isEmpty == true && t["ephemeral"]?.bool == true && t["model"] == nil)
            #expect(start["tools"]?.int == EditorTools.all.count)
            #expect(log.first { $0["shell"] != nil }?["shell"]?["code"]?.int == -32601, "a request to run a command is refused")
        }
    }

    @Test(arguments: AIProviderKind.allCases) func stopEndsTheRequestAndKeepsTheChat(_ p: AIProviderKind) async throws {
        let b = try await bench(p); defer { done(b) }
        b.agent.send("Tell a story"); await until("text arrives") { b.agent.entries.last?.text == "Once" }
        let t = ContinuousClock.now
        b.agent.stop(); await b.agent.wait()
        #expect(ContinuousClock.now - t < .seconds(2) && b.agent.entries.last?.error == nil && !b.agent.isRunning)
        #expect(b.session.project.allClips.isEmpty, "nothing is edited after Stop")
        let log = b.log(); #expect(log.contains { $0["interrupt"] != nil } && log.contains { $0["stopped"]?.bool == true })
        b.agent.send("Next CALLS[]END"); await b.agent.wait(); #expect(b.agent.entries.last?.error == nil && b.agent.entries.last?.text.hasSuffix("Done.") == true)
    }

    @Test func problemsAreExplained() async throws {
        let c = try await bench(.claude); defer { done(c) }
        c.agent.send("signed out"); await c.agent.wait(); #expect(c.agent.entries.last?.error?.contains("Sign in again") == true)
        c.agent.send("crash"); await c.agent.wait(); #expect(c.agent.entries.last?.error?.contains("boom") == true)
        c.agent.send("Back CALLS[]END"); await c.agent.wait(); #expect(c.agent.entries.last?.error == nil, "a new process is started after a crash")
        c.agent.send("hang"); try await Task.sleep(for: .milliseconds(200)); c.agent.stop(); await c.agent.wait()
        #expect(c.agent.entries.last?.error == nil && !c.agent.isRunning, "a program that ignores Stop is ended")
        done(c)
        let g = try await bench(.openAI)
        g.agent.send("limit"); await g.agent.wait(); #expect(g.agent.entries.last?.error?.contains("plan’s limit") == true)
        g.agent.reset(); g.put("old"); g.agent.send("Hi CALLS[]END"); await g.agent.wait(); #expect(g.agent.entries.last?.error?.contains("too old") == true)
        done(g)
    }

    @Test(arguments: AIProviderKind.allCases) func signingIn(_ p: AIProviderKind) async throws {
        let opened = Locked<[URL]>([]), b = try await bench(p, opened: opened); defer { done(b) }
        let acc = b.agent.accounts, ok = Locked(0)
        #expect(await acc.refresh(p).signedIn == false && acc.status[p]?.installed == true)
        b.put("login", "fail"); acc.signIn(p) { ok.with { $0 += 1 } }; #expect(acc.signingIn == p)
        await until("failure shown") { acc.signingIn == nil }; #expect(acc.error?.contains("access denied") == true, "\(acc.error ?? "none")")
        b.put("login", "wait"); acc.signIn(p) { ok.with { $0 += 1 } }; try await Task.sleep(for: .milliseconds(500)); acc.cancelSignIn()
        await until("cancelled") { acc.signingIn == nil }; #expect(acc.error == nil && ok.with { $0 } == 0)
        b.put("login", "ok"); acc.signIn(p) { ok.with { $0 += 1 } }
        await until("signed in") { acc.signingIn == nil }
        #expect(ok.with { $0 } == 1 && acc.status[p]?.signedIn == true && acc.status[p]?.email == "me@example.com")
        #expect(await b.agent.isConnected()); if p == .openAI { #expect(opened.with { $0.count } == 3); #expect(await b.agent.availableModels() == ["", "gpt-a"]) }
        let none = Accounts(programs: [:]) { _ in }; #expect(await none.refresh(p) == AccountStatus())
    }
}

/// Real requests with the accounts signed in on this Mac. They use a little of each plan, so they run only with REVERIE_LIVE=1.
@MainActor @Suite(.enabled(if: ProcessInfo.processInfo.environment["REVERIE_LIVE"] == "1")) struct LiveTests {
    @Test(arguments: AIProviderKind.allCases) func realModelEditsRealFootage(_ p: AIProviderKind) async throws {
        let s = EditorSession(); s.autosave = false; _ = try await s.importMedia([Fixtures.url("a30.mp4"), Fixtures.url("b30.mp4")])
        let accounts = Accounts { _ in }, app = try #require(accounts.program(p)), agent = Agent(session: s, accounts: accounts)
        let models = await accounts.models(p); print("LIVE \(p.title) models: \(models)")
        // The smallest model is enough to prove the whole path.
        let model = p == .claude ? "claude-haiku-5-5" : ""
        agent.makeHosted = { run in p == .claude ? ClaudeAccountChat(program: app, model: model, effort: "low", session: s, run: run) as any HostedChat : ChatGPTAccountChat(program: app, model: model, effort: "low", run: run) }
        defer { agent.reset() }
        let t = ContinuousClock.now
        agent.send("Put the first 3 seconds of a30.mp4 on the timeline, then the first 2 seconds of b30.mp4 right after it, with a crossfade between them. Add the title “Hello” at the start. Look at the frame at 1 second to check it, then tell me in one sentence what you see.")
        await agent.wait()
        let e = agent.entries.last!, steps = e.parts.compactMap { if case .step(let x) = $0 { "\(x.tool):\(x.state)" } else { nil } }
        print("LIVE \(p.title) \(ContinuousClock.now - t) steps \(steps) usage \(agent.usage) said: \(e.text.suffix(300)) error: \(e.error ?? "none")")
        #expect(e.error == nil && steps.contains("view_timeline:done"))
        #expect(abs(s.project.duration - 5) < 0.6 && s.project.tracks.filter { $0.kind == .video }.flatMap(\.clips).count >= 3, "\(s.project.duration)")
        agent.send("Write a 500 word story about rain. Don’t use tools."); for _ in 0..<600 where (agent.entries.last?.text.count ?? 0) < 20 && agent.isRunning { try await Task.sleep(for: .milliseconds(50)) }
        let stop = ContinuousClock.now; agent.stop(); await agent.wait(); print("LIVE \(p.title) stopped in \(ContinuousClock.now - stop)")
        #expect(agent.entries.last?.error == nil && ContinuousClock.now - stop < .seconds(4))
        agent.send("What was the title I asked for? One word, no tools."); await agent.wait(); #expect(agent.entries.last?.text.contains("Hello") == true, "\(agent.entries.last!)")
        #expect(s.undo()?.hasPrefix("AI:") == true && s.project.allClips.isEmpty)
    }
    /// Transcribing or exporting can take longer than the usual one-minute limit on a tool call.
    @Test func claudeWaitsForSlowEdits() async throws {
        let s = EditorSession(); s.autosave = false
        let app = try #require(VendorApp.find(.claude)), calls = Locked(0)
        let chat = ClaudeAccountChat(program: app, model: "claude-haiku-5-5", effort: "low", session: s) { _ in calls.with { $0 += 1 }; try? await Task.sleep(for: .seconds(70)); return ToolOutput("The project is called Zebra") }
        defer { chat.close() }
        let said = Locked("")
        _ = try await chat.send("Call get_project once and tell me the project's name.") { e in if case .text(let t) = e { said.with { $0 += t } } }
        #expect(said.with { $0 }.contains("Zebra") && calls.with { $0 } == 1, "\(said.with { $0 })")
    }
}
