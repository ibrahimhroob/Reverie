import SwiftUI
import AppKit
import ReverieCore

/// Chat with Claude or ChatGPT. Every step it takes is shown and the whole request is one undo.
struct Assistant: View {
    let model: AppModel
    @UIState private var draft = ""
    @UIState private var ready: Bool?
    @UIState private var models: [String] = []
    @FocusState private var focus: Bool

    private let ideas = ["Cut the pauses and filler words, then add bold captions", "Make a punchy 30 second version", "Give everything a warm cinematic look", "Turn this into a vertical video and keep people in frame"]

    var body: some View {
        @Bindable var agent = model.agent
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Picker("", selection: $agent.provider) { ForEach(AIProviderKind.allCases) { Text($0.title).tag($0) } }.pickerStyle(.segmented).labelsHidden().controlSize(.small).fixedSize().disabled(agent.isRunning)
                Spacer()
                Menu {
                    Section("Model") { ForEach(models.contains(agent.model) ? models : [agent.model] + models, id: \.self) { m in Button { agent.model = m } label: { if agent.model == m { Label(Self.name(m), systemImage: "checkmark") } else { Text(Self.name(m)) } } } }
                    Section("Thinking") { ForEach(Agent.efforts, id: \.self) { f in Button { agent.effort = f } label: { if agent.effort == f { Label(f.capitalized, systemImage: "checkmark") } else { Text(f.capitalized) } } } }
                } label: { Text(Self.name(agent.model)).font(.system(size: 11)).lineLimit(1) }.menuStyle(.borderlessButton).tint(Theme.dim).frame(maxWidth: 130).disabled(agent.isRunning).help("Changing the model starts a new chat")
                IconButton("square.and.pencil", "New chat") { agent.reset() }.disabled(agent.entries.isEmpty)
            }.padding(.horizontal, 10).frame(height: 44)
            Rectangle().fill(Theme.line).frame(height: 1)
            if ready == false, agent.entries.isEmpty { ScrollView { ConnectCard(agent: agent, provider: agent.provider) } } else { chat }
        }
        .background(Theme.panel)
        .task(id: agent.provider) { check() }
        .onReceive(NotificationCenter.default.publisher(for: .keysChanged)) { _ in agent.reset(); check() }
    }
    private func check() {
        let p = model.agent.provider
        ready = nil
        Task {
            let ok = await model.agent.isConnected()
            guard p == model.agent.provider else { return }
            ready = ok
            if ok { let m = await model.agent.availableModels(); if p == model.agent.provider { models = m } } else { models = [] }
        }
    }
    static func name(_ m: String) -> String {
        if m.isEmpty { return "Plan default" }
        var s = m
        for (a, b) in [("claude-", ""), ("gpt-", "GPT-")] where s.hasPrefix(a) { s = b + s.dropFirst(a.count) }
        guard m.hasPrefix("claude-") else { return s.replacingOccurrences(of: "([a-z]+)$", with: "$1", options: .regularExpression).split(separator: "-").enumerated().map { $0.offset < 2 ? String($0.element) : String($0.element).capitalized }.joined(separator: "-").replacingOccurrences(of: "(GPT-[0-9.]+)-", with: "$1 ", options: .regularExpression) }
        let p = s.split(separator: "-").map(String.init)
        return p.first!.capitalized + " " + p.dropFirst().filter { $0.count < 5 }.joined(separator: ".")
    }

    private var account: String {
        let a = model.agent
        guard a.method == .account, let s = a.accounts.status[a.provider], s.signedIn, !s.summary.isEmpty else { return "" }
        return " Using \(s.summary)."
    }

    @ViewBuilder private var chat: some View {
        let agent = model.agent
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if agent.entries.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Describe the edit you want").font(.system(size: 14, weight: .semibold))
                            Text("\(agent.provider.title) works on your timeline directly. You can watch each step, and undo the whole request at once.").font(.system(size: 12)).foregroundStyle(Theme.dim).fixedSize(horizontal: false, vertical: true)
                            ForEach(ideas, id: \.self) { i in
                                Button { draft = i; focus = true } label: { Text(i).font(.system(size: 12)).foregroundStyle(Theme.text).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading).padding(10).background(RoundedRectangle(cornerRadius: 8).fill(Theme.raised.opacity(0.7))).contentShape(Rectangle()) }.buttonStyle(.plain)
                            }
                            Text("Your messages, the project’s structure and transcripts, and any frames the assistant looks at are sent to \(agent.provider.company). Media files stay on this Mac.\(account)").font(.system(size: 10.5)).foregroundStyle(Theme.faint).fixedSize(horizontal: false, vertical: true).padding(.top, 4)
                        }.padding(.top, 6)
                    }
                    ForEach(agent.entries) { e in EntryView(entry: e, live: agent.isRunning && e.id == agent.entries.last?.id).id(e.id) }
                    if agent.isRunning { HStack(spacing: 7) { ProgressView().controlSize(.mini); Text(agent.status).font(.system(size: 11.5)).foregroundStyle(Theme.dim).lineLimit(2) } }
                    Color.clear.frame(height: 1).id("end")
                }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
            }
            .onChange(of: agent.entries.last?.parts.count) { _, _ in withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo("end") } }
            .onChange(of: agent.entries.last?.text.count) { _, _ in proxy.scrollTo("end") }
            .onChange(of: agent.isRunning) { _, _ in proxy.scrollTo("end") }
        }
        HStack(alignment: .bottom, spacing: 8) {
            TextField("Ask for an edit", text: $draft, axis: .vertical).textFieldStyle(.plain).font(.system(size: 13)).lineLimit(1...6).focused($focus).onSubmit(send)
            if agent.isRunning { Button { agent.stop() } label: { Image(systemName: "stop.fill").font(.system(size: 11)).foregroundStyle(.black.opacity(0.85)).frame(width: 26, height: 26).background(Circle().fill(Color(white: 0.92))) }.buttonStyle(.plain).help("Stop").accessibilityLabel("Stop") }
            else { Button(action: send) { Image(systemName: "arrow.up").font(.system(size: 12, weight: .bold)).foregroundStyle(.black.opacity(0.85)).frame(width: 26, height: 26).background(Circle().fill(Theme.accent)) }.buttonStyle(.plain).disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty).opacity(draft.isEmpty ? 0.45 : 1).help("Send").accessibilityLabel("Send") }
        }.padding(10).background(RoundedRectangle(cornerRadius: 12).fill(Theme.raised)).padding(10)
    }
    private func send() { guard !model.agent.isRunning, !draft.trimmingCharacters(in: .whitespaces).isEmpty else { return }; model.agent.send(draft); draft = "" }
}

private struct EntryView: View {
    let entry: ChatEntry, live: Bool
    var body: some View {
        if entry.isUser { Text(entry.text).font(.system(size: 12.5)).textSelection(.enabled).padding(.horizontal, 11).padding(.vertical, 8).background(RoundedRectangle(cornerRadius: 11).fill(Theme.hover)).frame(maxWidth: .infinity, alignment: .trailing) }
        else {
            VStack(alignment: .leading, spacing: 7) {
                ForEach(entry.parts) { p in
                    switch p {
                    case .text(_, let t): Text(Self.markdown(t)).font(.system(size: 12.5)).lineSpacing(2).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    case .step(let s): Step(s: s)
                    }
                }
                if let e = entry.error { Label(e, systemImage: "exclamationmark.triangle.fill").font(.system(size: 12)).foregroundStyle(Theme.accent).fixedSize(horizontal: false, vertical: true).textSelection(.enabled) }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
    static func markdown(_ t: String) -> AttributedString { (try? AttributedString(markdown: t, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(t) }
    private struct Step: View {
        let s: AgentStep
        @UIState private var open = false
        var body: some View {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    switch s.state { case .running: ProgressView().controlSize(.mini).frame(width: 12); case .done: Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).foregroundStyle(Color(nsColor: Theme.NS.wave)).frame(width: 12); case .failed: Image(systemName: "arrow.uturn.backward").font(.system(size: 9, weight: .bold)).foregroundStyle(Theme.faint).frame(width: 12) }
                    Text(EditorTools.title(s.tool)).font(.system(size: 11.5)).foregroundStyle(Theme.dim)
                    Spacer(minLength: 0)
                }
                if open { Text([s.detail, s.result].filter { !$0.isEmpty }.joined(separator: "\n")).font(.system(size: 10.5)).foregroundStyle(Theme.faint).textSelection(.enabled).padding(.leading, 18) }
            }.contentShape(Rectangle()).onTapGesture { open.toggle() }.help("Show details")
        }
    }
}

extension Notification.Name { static let keysChanged = Notification.Name("ReverieKeysChanged") }

/// Shown until a provider is connected: sign in with an account, or paste an API key.
struct ConnectCard: View {
    let agent: Agent, provider: AIProviderKind
    @UIState private var key = ""
    @UIState private var error: String?
    @UIState private var showKey = false
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Connect \(provider.title)").font(.system(size: 14, weight: .semibold))
            AccountControls(agent: agent, provider: provider)
            Rectangle().fill(Theme.line).frame(height: 1).padding(.vertical, 2)
            Button { showKey.toggle() } label: { HStack(spacing: 5) { Image(systemName: "chevron.right").font(.system(size: 9, weight: .bold)).rotationEffect(.degrees(showKey ? 90 : 0)); Text("Use an API key instead").font(.system(size: 12)) }.foregroundStyle(Theme.dim).contentShape(Rectangle()) }.buttonStyle(.plain)
            if showKey {
                Text("Usage is billed to your \(provider.company) API account, separately from any plan. The key is stored in your Mac’s keychain.").font(.system(size: 12)).foregroundStyle(Theme.dim).fixedSize(horizontal: false, vertical: true)
                SecureField("API key", text: $key).textFieldStyle(.roundedBorder).onSubmit(save)
                HStack { Button("Save key", action: save).buttonStyle(PillStyle()).disabled(key.trimmingCharacters(in: .whitespaces).isEmpty); Link("Get a key", destination: provider.keyPage).font(.system(size: 12)) }
                if let error { Text(error).font(.system(size: 11.5)).foregroundStyle(Theme.accent) }
            }
        }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
    }
    private func save() { do { try Credentials.store(key, for: provider); key = ""; agent.use(.apiKey, for: provider); NotificationCenter.default.post(name: .keysChanged, object: nil) } catch { self.error = error.localizedDescription } }
}

/// Sign-in with the provider's own page and program. Used in the chat panel and in Settings.
struct AccountControls: View {
    let agent: Agent, provider: AIProviderKind
    private var program: String { provider == .claude ? "Claude Code" : "Codex" }
    private var signInTitle: String { provider == .claude ? "Sign in to Claude" : "Sign in with ChatGPT" }
    private var getPage: URL { URL(string: provider == .claude ? "https://code.claude.com/docs/en/setup" : "https://learn.chatgpt.com/docs/cli")! }
    var body: some View {
        let accounts = agent.accounts, active = agent.accounts.status[provider], inUse = Agent.method(for: provider) == .account
        VStack(alignment: .leading, spacing: 10) {
            if accounts.signingIn == provider {
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Finish signing in in your browser").font(.system(size: 12.5)); Spacer(minLength: 0); Button("Cancel") { accounts.cancelSignIn() }.buttonStyle(PillStyle()) }
            } else if let s = active {
                if s.signedIn {
                    Text(s.summary.isEmpty ? "Signed in on this Mac" : "Signed in on this Mac as \(s.summary)").font(.system(size: 12.5)).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    HStack {
                        if !(inUse && agent.provider == provider && agent.method == .account) { Button("Use this account") { connected() }.buttonStyle(PillStyle(primary: true)) }
                        Button("Switch account") { accounts.signIn(provider) { connected() } }.buttonStyle(PillStyle())
                    }
                    Text("This sign-in belongs to \(program) and is shared with it, so switching changes the account there too.").note()
                } else if s.installed {
                    Button(signInTitle) { accounts.signIn(provider) { connected() } }.buttonStyle(PillStyle(primary: true))
                    Text("Opens \(provider.company)’s sign-in page in your browser, where you can use your email.").note()
                } else {
                    Text("\(provider.company) handles the sign-in through its \(program) program, which isn’t on this Mac yet.").font(.system(size: 12)).foregroundStyle(Theme.dim).fixedSize(horizontal: false, vertical: true)
                    HStack { Link("Get \(program)", destination: getPage).font(.system(size: 12)); Button("Check again") { Task { await accounts.refresh(provider) } }.buttonStyle(PillStyle()) }
                }
                if let e = accounts.error { Text(e).font(.system(size: 11.5)).foregroundStyle(Theme.accent).fixedSize(horizontal: false, vertical: true).textSelection(.enabled) }
                if s.installed { Text("Requests count toward your \(provider.title) plan’s limits. Reverie never sees your password.").note() }
            } else { HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Checking for a sign-in").font(.system(size: 12.5)).foregroundStyle(Theme.dim) } }
        }
        .task(id: provider) { if accounts.status[provider] == nil { await accounts.refresh(provider) } }
    }
    private func connected() { agent.use(.account, for: provider); NotificationCenter.default.post(name: .keysChanged, object: nil) }
}
private extension Text { func note() -> some View { font(.system(size: 11)).foregroundStyle(Theme.faint).fixedSize(horizontal: false, vertical: true) } }

struct SettingsView: View {
    let model: AppModel
    @UIState private var keys: [AIProviderKind: String] = [:]
    @UIState private var has: [AIProviderKind: Bool] = [:]
    @UIState private var method: [AIProviderKind: ConnectionMethod] = [:]
    @UIState private var note: String?
    @UIState private var copied = false
    @UIState private var cache = ""
    var body: some View {
        Form {
            ForEach(AIProviderKind.allCases) { p in
                Section(p.title) {
                    if Agent.method(for: p) != nil || has[p] == true {
                        Picker("Connect with", selection: Binding(get: { method[p] ?? .apiKey }, set: { choose($0, p) })) { Text("My account").tag(ConnectionMethod.account); Text("API key").tag(ConnectionMethod.apiKey) }
                    }
                    AccountControls(agent: model.agent, provider: p)
                    LabeledContent("API key") {
                        HStack {
                            SecureField("", text: Binding(get: { keys[p] ?? "" }, set: { keys[p] = $0 }), prompt: Text(has[p] == true ? "Saved in your keychain" : "Paste a key")).labelsHidden().textFieldStyle(.roundedBorder).frame(width: 210)
                            if (keys[p] ?? "").isEmpty, has[p] == true { Button("Remove") { save(nil, p) } } else { Button("Save") { save(keys[p], p) }.disabled((keys[p] ?? "").isEmpty) }
                        }
                    }
                }
            }
            if let note { Text(note).foregroundStyle(.secondary).font(.callout) }
            Section {
                Toggle("Let AI apps on this Mac edit the open project", isOn: Binding(get: { UserDefaults.standard.bool(forKey: "mcp") }, set: { model.setServer($0) }))
                if let s = model.server {
                    Text("To connect Claude Code, run this in Terminal:").foregroundStyle(.secondary)
                    HStack(alignment: .top) { Text(s.claudeCommand.replacingOccurrences(of: s.token, with: "••••••••")).font(.system(size: 11, design: .monospaced)).textSelection(.disabled); Spacer(); Button(copied ? "Copied" : "Copy") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(s.claudeCommand, forType: .string); copied = true } }
                    Text("The command contains a private access token. Only this Mac can connect.").font(.callout).foregroundStyle(.secondary)
                }
                if let e = model.serverError { Text(e).foregroundStyle(.red) }
            } header: { Text("Local AI apps (MCP)") }
            Section("Storage") {
                LabeledContent("Cached previews and analysis") { HStack { Text(cache).foregroundStyle(.secondary); Button("Clear") { clear() }.disabled({ if case .running = model.session.export { true } else { false } }()) } }
            }
        }
        .formStyle(.grouped).frame(width: 560, height: 680)
        .onAppear { for p in AIProviderKind.allCases { has[p] = Credentials.storedKey(p) != nil; method[p] = Agent.method(for: p) }; measure() }
        .onReceive(NotificationCenter.default.publisher(for: .keysChanged)) { _ in for p in AIProviderKind.allCases { method[p] = Agent.method(for: p) } }
    }
    private func choose(_ m: ConnectionMethod, _ p: AIProviderKind) { method[p] = m; model.agent.use(m, for: p); NotificationCenter.default.post(name: .keysChanged, object: nil) }
    private func save(_ k: String?, _ p: AIProviderKind) {
        do { try Credentials.store(k, for: p); if k != nil { model.agent.use(.apiKey, for: p) } else if Agent.method(for: p) == .apiKey { model.agent.use(nil, for: p) }; keys[p] = ""; has[p] = k != nil; note = k == nil ? "\(p.title) key removed" : "\(p.title) key saved"; NotificationCenter.default.post(name: .keysChanged, object: nil) } catch { note = error.localizedDescription }
    }
    private func measure() {
        Task.detached {
            var n: Int64 = 0
            if let e = FileManager.default.enumerator(at: Paths.cache, includingPropertiesForKeys: [.fileSizeKey]) { while let u = e.nextObject() as? URL { n += Int64((try? u.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) } }
            let t = ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
            await MainActor.run { cache = t }
        }
    }
    /// Everything here can be rebuilt from the original media.
    private func clear() {
        for u in (try? FileManager.default.contentsOfDirectory(at: Paths.cache, includingPropertiesForKeys: nil)) ?? [] { try? FileManager.default.removeItem(at: u) }
        model.engine.rebuild(); measure()
    }
}

struct ExportSheet: View {
    let model: AppModel
    @UIState private var s = ExportSettings()
    @UIState private var useRange = false
    @UIState private var folder = UserDefaults.standard.string(forKey: "exportFolder").map { URL(fileURLWithPath: $0) } ?? EditorSession.exportFolder
    @UIState private var name = ""
    var body: some View {
        let p = model.project, z = s.size(for: p.settings), short = min(p.settings.width, p.settings.height)
        VStack(alignment: .leading, spacing: 16) {
            Text("Export").font(.system(size: 17, weight: .semibold))
            switch model.session.export {
            case .running(let f, let fps, let n):
                VStack(alignment: .leading, spacing: 10) {
                    Text(n).font(.system(size: 12.5)).foregroundStyle(Theme.dim)
                    ProgressView(value: f).tint(Theme.accent)
                    HStack { Text("\(Int(f * 100))%"); Spacer(); if fps > 1 { Text("\(Int(fps)) frames per second") } }.font(.system(size: 11.5).monospacedDigit()).foregroundStyle(Theme.dim)
                    HStack { Button("Keep editing") { model.showExport = false }.buttonStyle(PillStyle()); Spacer(); Button("Cancel export") { model.session.cancelExport() }.buttonStyle(PillStyle()) }
                }
            case .finished(let u, let sec, _):
                VStack(alignment: .leading, spacing: 10) {
                    Label("Exported in \(String(format: "%.1f", sec)) seconds", systemImage: "checkmark.circle.fill").foregroundStyle(Color(nsColor: Theme.NS.wave)).font(.system(size: 13, weight: .medium))
                    Text(u.path).font(.system(size: 11.5)).foregroundStyle(Theme.dim).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                    HStack { Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([u]) }.buttonStyle(PillStyle(primary: true)); Button("Open") { NSWorkspace.shared.open(u) }.buttonStyle(PillStyle()); Spacer(); Button("Done") { model.session.dismissExport(); model.showExport = false }.buttonStyle(PillStyle()) }
                }
            case .failed(let e):
                VStack(alignment: .leading, spacing: 10) { Label(e, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Theme.accent).font(.system(size: 12.5)).textSelection(.enabled); HStack { Spacer(); Button("Back") { model.session.dismissExport() }.buttonStyle(PillStyle()) } }
            case .idle:
                Form {
                    TextField("Name", text: $name)
                    Picker("Format", selection: $s.format) { ForEach(ExportSettings.Format.allCases, id: \.self) { Text($0.title).tag($0) } }
                    if !s.format.isAudio {
                        Picker("Resolution", selection: $s.resolution) { Text(verbatim: "Project (\(p.settings.width)×\(p.settings.height))").tag(Int?.none); ForEach([2160, 1440, 1080, 720, 480].filter { $0 != short }, id: \.self) { Text($0 == 2160 ? "4K" : "\($0)p").tag(Int?.some($0)) } }
                        if [.hevc, .h264, .hevc10].contains(s.format) {
                            Picker("Quality", selection: $s.quality) { Text("Small file").tag(ExportSettings.Quality.small); Text("Balanced").tag(ExportSettings.Quality.balanced); Text("High").tag(ExportSettings.Quality.high); Text("Maximum").tag(ExportSettings.Quality.max) }
                            Toggle("Slower, slightly better compression", isOn: $s.bestCompression)
                        }
                    }
                    if let r = model.session.range { Toggle("Only \(formatTime(r.start, fps: p.settings.fps)) to \(formatTime(r.end, fps: p.settings.fps))", isOn: $useRange) }
                    LabeledContent("Save in") { HStack { Text(folder.lastPathComponent).lineLimit(1); Button("Change…") { let o = NSOpenPanel(); o.canChooseFiles = false; o.canChooseDirectories = true; o.canCreateDirectories = true; if o.runModal() == .OK, let u = o.url { folder = u; UserDefaults.standard.set(u.path, forKey: "exportFolder") } } } }
                }.formStyle(.columns).controlSize(.regular)
                Text(summary(z, p)).font(.system(size: 11.5)).foregroundStyle(Theme.faint)
                HStack { Spacer(); Button("Cancel") { model.showExport = false }.buttonStyle(PillStyle()).keyboardShortcut(.cancelAction); Button("Export") { start() }.buttonStyle(PillStyle(primary: true)).keyboardShortcut(.defaultAction).disabled(p.duration == 0) }
            }
        }
        .padding(22).frame(width: 460).background(Theme.panel)
        .onAppear { name = p.name; useRange = model.session.range != nil }
    }
    private func summary(_ z: (w: Int, h: Int), _ p: Project) -> String {
        let d = useRange ? model.session.range?.length ?? p.duration : p.duration
        if s.format.isAudio { return formatClock(d) }
        var t = "\(z.w)×\(z.h), \(String(format: "%.4g", p.settings.fps)) fps, \(formatClock(d))"
        if [.hevc, .h264, .hevc10].contains(s.format) { t += ", up to " + ByteCountFormatter.string(fromByteCount: Int64(Double(s.bitrate(for: p.settings)) * d / 8), countStyle: .file) }
        return t
    }
    private func start() {
        var q = s; q.range = useRange ? model.session.range : nil
        let safe = (name.isEmpty ? model.project.name : name).replacingOccurrences(of: "[/:]", with: "-", options: .regularExpression)
        model.engine.pause()
        model.attempt { try model.session.startExport(q, to: folder.appendingPathComponent(safe).appendingPathExtension(q.format.fileExtension)) }
    }
}
