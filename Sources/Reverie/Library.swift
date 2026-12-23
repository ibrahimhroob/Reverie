import SwiftUI
import AppKit
import ReverieCore

struct Library: View {
    @Bindable var model: AppModel
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 2) {
                ForEach(AppModel.LeftTab.allCases, id: \.self) { t in
                    let on = model.leftTab == t
                    Button { model.leftTab = t } label: {
                        VStack(spacing: 3) { Image(systemName: t.icon).font(.system(size: 13)); Text(t.rawValue).font(.system(size: 10, weight: .medium)) }
                            .foregroundStyle(on ? Theme.text : Theme.faint).frame(maxWidth: .infinity).padding(.vertical, 7)
                            .background(RoundedRectangle(cornerRadius: 7).fill(on ? Theme.raised : .clear)).contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityAddTraits(on ? .isSelected : [])
                }
            }.padding(8)
            Rectangle().fill(Theme.line).frame(height: 1)
            switch model.leftTab {
            case .media: MediaBin(model: model)
            case .titles: TitlesTab(model: model)
            case .sounds: SoundsTab(model: model)
            case .effects: EffectsTab(model: model)
            case .words: TranscriptTab(model: model)
            }
        }.background(Theme.panel)
    }
}

private struct Heading: View {
    let text: String
    init(_ t: String) { text = t }
    var body: some View { Text(text).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(Theme.dim).frame(maxWidth: .infinity, alignment: .leading).padding(.top, 4) }
}

struct MediaBin: View {
    let model: AppModel
    var body: some View {
        let p = model.project
        VStack(spacing: 0) {
            HStack {
                Button { model.importPanel() } label: { Label("Import", systemImage: "plus") }.buttonStyle(PillStyle())
                Button { model.toggleRecording() } label: { Label(model.recording == nil ? "Voiceover" : "Stop", systemImage: model.recording == nil ? "mic" : "stop.fill") }.buttonStyle(PillStyle(primary: model.recording != nil)).help("Record your voice at the playhead")
                Spacer()
            }.padding(10)
            if p.assets.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "square.and.arrow.down").font(.system(size: 24, weight: .light)).foregroundStyle(Theme.faint)
                    Text("Drop videos, photos or music here").font(.system(size: 12)).foregroundStyle(Theme.dim).multilineTextAlignment(.center)
                }.frame(maxWidth: .infinity, maxHeight: .infinity).padding(20).contentShape(Rectangle()).onTapGesture { model.importPanel() }
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 104, maximum: 180), spacing: 10)], spacing: 12) { ForEach(p.assets) { AssetCell(model: model, asset: $0) } }.padding(.horizontal, 10).padding(.bottom, 14)
                }
            }
        }
        .dropDestination(for: URL.self) { urls, _ in model.importFiles(urls); return true }
    }
}

private struct AssetCell: View {
    let model: AppModel, asset: MediaAsset
    @UIState private var over: Double?
    @UIState private var tick = 0
    @UIState private var wave: [Float] = []
    var body: some View {
        let used = model.project.allClips.contains { $0.assetID == asset.id }, _ = tick   // redraws when a thumbnail arrives
        VStack(alignment: .leading, spacing: 4) {
            ZStack {
                RoundedRectangle(cornerRadius: 6).fill(Theme.raised)
                if asset.kind == .audio {
                    Canvas { g, s in
                        let n = max(1, wave.count), w = s.width / CGFloat(n)
                        for (i, v) in wave.enumerated() { let h = max(1.5, CGFloat(v) * s.height * 0.8); g.fill(Path(CGRect(x: CGFloat(i) * w, y: (s.height - h) / 2, width: max(1, w - 1), height: h)), with: .color(Color(nsColor: Theme.NS.wave))) }
                    }.padding(6)
                } else if let img = Thumbnails.shared.image(asset, at: over.map { $0 * asset.duration } ?? min(1, asset.duration / 3), ready: { DispatchQueue.main.async { tick += 1 } }) {
                    Image(decorative: img, scale: 1).resizable().aspectRatio(contentMode: .fit)
                }
                if !asset.exists { VStack(spacing: 2) { Image(systemName: "exclamationmark.triangle.fill"); Text("Missing").font(.system(size: 10, weight: .semibold)) }.foregroundStyle(.yellow).frame(maxWidth: .infinity, maxHeight: .infinity).background(.black.opacity(0.6)) }
                if let o = over, asset.kind == .video { GeometryReader { g in Rectangle().fill(Theme.accent).frame(width: 1.5).offset(x: g.size.width * o) } }
            }
            .aspectRatio(16 / 9, contentMode: .fit).clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(alignment: .bottomTrailing) { if asset.kind != .image { Text(formatClock(asset.duration)).font(.system(size: 9.5, weight: .medium).monospacedDigit()).padding(.horizontal, 4).padding(.vertical, 1.5).background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 3)).padding(4) } }
            .overlay(alignment: .topLeading) { if used { Circle().fill(Theme.accent).frame(width: 6, height: 6).padding(6).help("Used in the timeline") } }
            .overlay(alignment: .topTrailing) { if over != nil { Button { model.add(asset) } label: { Image(systemName: "plus.circle.fill").font(.system(size: 18)).symbolRenderingMode(.palette).foregroundStyle(.black.opacity(0.8), Theme.accent) }.buttonStyle(.plain).padding(4).help("Add at the playhead").accessibilityLabel("Add \(asset.name) to timeline") } }
            .onContinuousHover { ph in switch ph { case .active(let q): over = Double(q.x / 120).clamped(0, 1); case .ended: over = nil } }
            Text(asset.name).font(.system(size: 10.5)).foregroundStyle(Theme.dim).lineLimit(1).truncationMode(.middle)
        }
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { model.add(asset) }
        .onDrag { NSItemProvider(object: "reverie:asset:\(asset.id)" as NSString) }
        .help(asset.kind == .audio ? asset.name : "\(asset.name)\n\(asset.width)×\(asset.height)\(asset.kind == .video ? String(format: ", %.4g fps", asset.fps) : "")")
        .contextMenu {
            Button("Add at playhead") { model.add(asset) }
            if asset.hasAudio || asset.kind == .audio { Button("Transcribe") { model.job { try await model.session.transcribe(asset.id); model.leftTab = .words } } }
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([asset.url]) }
            Button("Locate file…") { model.relink(asset) }
            Divider()
            Button("Remove from project", role: .destructive) { model.removeAsset(asset) }
        }
        .task(id: asset.id) {
            guard asset.kind == .audio, let w = try? await AudioAnalysis.waveform(asset.url), !w.peaks.isEmpty else { return }
            let n = 48; wave = (0..<n).map { i in w.peaks[(i * w.peaks.count / n)..<max(i * w.peaks.count / n + 1, (i + 1) * w.peaks.count / n)].max() ?? 0 }
        }
    }
}

struct TitlesTab: View {
    let model: AppModel
    private let solids: [(String, SolidContent)] = {
        func s(_ a: RGBA, _ b: RGBA? = nil) -> SolidContent { var s = SolidContent(); s.color = a; s.color2 = b; return s }
        return [("Black", s(.black)), ("White", s(.white)), ("Coral", s(RGBA(1, 0.45, 0.32))), ("Dusk", s(RGBA(0.98, 0.55, 0.38), RGBA(0.22, 0.15, 0.4))), ("Sea", s(RGBA(0.1, 0.55, 0.6), RGBA(0.05, 0.12, 0.3))), ("Slate", s(RGBA(0.28, 0.3, 0.34), RGBA(0.1, 0.11, 0.13)))]
    }()
    var body: some View {
        ScrollView {
            VStack(spacing: 10) {
                Heading("Text")
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 8)], spacing: 8) {
                    ForEach(TitlePresets.all) { t in
                        Button { model.addTitle(t) } label: {
                            VStack(spacing: 5) {
                                ZStack {
                                    RoundedRectangle(cornerRadius: 6).fill(Theme.raised)
                                    Text(t.content.text).font(.system(size: 11 + t.content.style.size / 28, weight: t.content.style.weight >= 800 ? .heavy : t.content.style.weight >= 600 ? .bold : .regular, design: t.content.style.font == "New York" ? .serif : t.content.style.font == "Menlo" ? .monospaced : .default))
                                        .italic(t.content.style.italic).multilineTextAlignment(.center).lineLimit(2).minimumScaleFactor(0.5)
                                        .foregroundStyle(t.content.style.color.a < 0.1 ? Color.white.opacity(0.35) : t.content.style.color.color)
                                        .padding(.horizontal, 6).padding(.vertical, 2).background(t.content.style.background?.color ?? .clear, in: RoundedRectangle(cornerRadius: 3)).padding(5)
                                }.frame(height: 58)
                                Text(t.title).font(.system(size: 10.5)).foregroundStyle(Theme.dim)
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain).onDrag { NSItemProvider(object: "reverie:title:\(t.id)" as NSString) }.help("Add at the playhead, or drag to the timeline")
                    }
                }
                Heading("Backgrounds")
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 56), spacing: 8)], spacing: 8) {
                    ForEach(solids, id: \.0) { n, s in
                        Button { model.addSolid(s) } label: {
                            VStack(spacing: 4) { RoundedRectangle(cornerRadius: 6).fill(LinearGradient(colors: [s.color.color, (s.color2 ?? s.color).color], startPoint: .top, endPoint: .bottom)).frame(height: 36).overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.line)); Text(n).font(.system(size: 10)).foregroundStyle(Theme.dim) }
                        }.buttonStyle(.plain)
                    }
                }
                Heading("Layers")
                Button { model.addAdjustment() } label: { Label("Adjustment layer", systemImage: "square.stack.3d.up").frame(maxWidth: .infinity) }.buttonStyle(PillStyle()).help("Colour and effects on this layer change everything below it")
            }.padding(10)
        }
    }
}

struct SoundsTab: View {
    let model: AppModel
    var body: some View {
        ScrollView {
            VStack(spacing: 6) {
                Heading("Music")
                ForEach(SoundLibrary.music) { row($0) }
                Heading("Sound effects").padding(.top, 6)
                ForEach(SoundLibrary.effects) { row($0) }
                Text("Made on this Mac by Reverie, so they are free to use anywhere, including YouTube. Music is composed to fit your video.").font(.system(size: 11)).foregroundStyle(Theme.faint).fixedSize(horizontal: false, vertical: true).padding(.top, 6)
            }.padding(10)
        }
    }
    private func row(_ s: SoundLibrary.Sound) -> some View {
        let on = model.previewing == s.id
        return HStack(spacing: 9) {
            Button { model.preview(s) } label: { Image(systemName: on ? "stop.fill" : "play.fill").font(.system(size: 10)).foregroundStyle(on ? Theme.accent : Theme.text).frame(width: 26, height: 26).background(Circle().fill(Theme.panel)) }
                .buttonStyle(.plain).help(on ? "Stop" : "Listen").accessibilityLabel(on ? "Stop \(s.title)" : "Listen to \(s.title)")
            VStack(alignment: .leading, spacing: 1) {
                Text(s.title).font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.text)
                Text(s.detail).font(.system(size: 10.5)).foregroundStyle(Theme.faint).lineLimit(2)
            }.frame(maxWidth: .infinity, alignment: .leading)
            Button { model.add(s) } label: { Image(systemName: "plus").font(.system(size: 11, weight: .semibold)).frame(width: 24, height: 24).contentShape(Rectangle()) }
                .buttonStyle(.plain).foregroundStyle(Theme.dim).help(s.isMusic ? "Add under the whole video" : "Add at the playhead").accessibilityLabel("Add \(s.title)")
        }
        .padding(7).background(RoundedRectangle(cornerRadius: 7).fill(Theme.raised)).contentShape(Rectangle())
        .onDrag { NSItemProvider(object: "reverie:sound:\(s.id)" as NSString) }
    }
}

struct EffectsTab: View {
    let model: AppModel
    @UIState private var previews: [String: CGImage] = [:]
    private var subject: (asset: MediaAsset, time: Double)? {
        let p = model.project
        guard let id = model.gradable.first, let c = p.clip(id), let a = p.asset(c.assetID), a.kind != .audio, a.exists else { return p.assets.first { $0.kind == .video && $0.exists }.map { ($0, $0.duration / 3) } }
        return (a, a.kind == .image ? 0 : c.sourceTime(at: c.start + c.duration / 2))
    }
    var body: some View {
        let s = subject, current = model.gradable.first.flatMap { model.project.clip($0) }?.look
        ScrollView {
            VStack(spacing: 10) {
                Heading("Transitions")
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 76), spacing: 6)], spacing: 6) {
                    ForEach(TransitionKind.allCases, id: \.self) { k in
                        Button { model.addTransition(k) } label: {
                            VStack(spacing: 5) { Image(systemName: Self.icon(k)).font(.system(size: 15)).foregroundStyle(Theme.text.opacity(0.85)); Text(spaced(k.rawValue)).font(.system(size: 10)).foregroundStyle(Theme.dim).lineLimit(1) }
                                .frame(maxWidth: .infinity).frame(height: 50).background(RoundedRectangle(cornerRadius: 6).fill(Theme.raised)).contentShape(Rectangle())
                        }.buttonStyle(.plain).onDrag { NSItemProvider(object: "reverie:transition:\(k.rawValue)" as NSString) }.help("Click to add at the nearest cut, or drag onto one")
                    }
                }
                Heading("Looks")
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 8)], spacing: 8) {
                    cell("none", "Original", current == nil) { model.apply(nil as Look?) }
                    ForEach(Looks.all) { l in cell(l.id, l.title, current == l.id) { model.apply(l) }.onDrag { NSItemProvider(object: "reverie:look:\(l.id)" as NSString) } }
                }
                Heading("Motion")
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 76), spacing: 6)], spacing: 6) {
                    ForEach(MotionPreset.allCases, id: \.self) { m in Button { model.apply(m) } label: { Text(spaced(m.rawValue)).frame(maxWidth: .infinity) }.buttonStyle(PillStyle()) }
                }
            }.padding(10)
        }
        .task(id: s.map { "\($0.asset.id)@\(Int($0.time))" }) { await render(s) }
    }
    private func cell(_ id: String, _ title: String, _ on: Bool, _ run: @escaping () -> Void) -> some View {
        Button(action: run) {
            VStack(spacing: 4) {
                ZStack { RoundedRectangle(cornerRadius: 6).fill(Theme.raised); if let i = previews[id] { Image(decorative: i, scale: 1).resizable().aspectRatio(contentMode: .fill) } }
                    .frame(height: 60).clipShape(RoundedRectangle(cornerRadius: 6)).overlay(RoundedRectangle(cornerRadius: 6).stroke(on ? Theme.accent : .clear, lineWidth: 2))
                Text(title).font(.system(size: 10.5)).foregroundStyle(on ? Theme.text : Theme.dim)
            }.contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
    /// Shows every look on the user's own footage: one tiny timeline with a frame per look.
    private func render(_ s: (asset: MediaAsset, time: Double)?) async {
        guard let s else { previews = [:]; return }
        var p = Project(); p.settings.width = 320; p.settings.height = 180; p.assets = [s.asset]
        let all: [(String, ColorGrade)] = [("none", ColorGrade())] + Looks.all.map { ($0.id, $0.grade) }
        for (i, l) in all.enumerated() {
            var c = Clip(.media(s.asset.id), start: Double(i), duration: 1)
            c.sourceIn = s.time.clamped(0, max(0, s.asset.duration - 0.1)); c.freeze = true; c.transform.fit = .fill; c.grade = l.1
            p.tracks[0].clips.append(c)
        }
        guard let f = try? await FrameGrabber.frames(p, at: all.indices.map { Double($0) + 0.5 }, maxDimension: 320), !Task.isCancelled else { return }
        previews = Dictionary(uniqueKeysWithValues: zip(all.map(\.0), f))
    }
    static func icon(_ k: TransitionKind) -> String {
        switch k {
        case .crossfade: "circle.lefthalf.filled"; case .dipToBlack: "moon.fill"; case .dipToWhite: "sun.max.fill"
        case .wipeLeft: "rectangle.lefthalf.inset.filled.arrow.left"; case .wipeRight: "rectangle.righthalf.inset.filled.arrow.right"; case .wipeUp: "rectangle.tophalf.inset.filled"; case .wipeDown: "rectangle.bottomhalf.inset.filled"
        case .slideLeft: "arrow.left.square"; case .slideRight: "arrow.right.square"; case .slideUp: "arrow.up.square"; case .slideDown: "arrow.down.square"
        case .zoom: "plus.magnifyingglass"; case .iris: "camera.aperture"; case .whipPan: "wind"; case .glitch: "waveform.path.ecg"; case .blur: "drop.halffull"
        }
    }
}

/// Edit by text: pick words, press Delete, and the footage is cut to match.
struct TranscriptTab: View {
    let model: AppModel
    @UIState private var picked: Set<Int> = []
    @UIState private var anchor: Int?
    @UIState private var search = ""
    /// Text being typed in place of the picked words.
    @UIState private var fix: String?
    @FocusState private var fixing: Bool
    var body: some View {
        let s = model.session, heard = CaptionBuilder.timelineWords(s.project) { s.transcripts[$0.id] }, words = heard.map(\.word)
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 6)], spacing: 6) {
                        Button { model.transcribe() } label: { Label("Transcribe", systemImage: "text.quote").frame(maxWidth: .infinity) }.buttonStyle(PillStyle(primary: words.isEmpty))
                        Button { model.removeSilences() } label: { Label("Cut pauses", systemImage: "scissors").frame(maxWidth: .infinity) }.buttonStyle(PillStyle())
                        Button { model.removeFillers() } label: { Label("Cut “um”s", systemImage: "text.badge.minus").frame(maxWidth: .infinity) }.buttonStyle(PillStyle())
                    }
                    Heading("Captions")
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 6)], spacing: 6) {
                        ForEach(CaptionPresets.all) { c in
                            Button { model.captions(c) } label: {
                                Text(c.style.uppercase ? c.title.uppercased() : c.title).font(.system(size: 11.5, weight: c.style.weight >= 800 ? .heavy : .medium)).italic(c.style.italic).lineLimit(1).minimumScaleFactor(0.7)
                                    .foregroundStyle(c.style.highlight == .color ? c.style.highlightColor.color : c.style.color.color).padding(.horizontal, 5).padding(.vertical, 2)
                                    .background(c.style.background?.color ?? (c.style.highlight == .box ? c.style.highlightColor.color : .clear), in: RoundedRectangle(cornerRadius: 3))
                                    .frame(maxWidth: .infinity).frame(height: 36).background(RoundedRectangle(cornerRadius: 6).fill(Theme.raised))
                            }.buttonStyle(.plain).help("Create captions in this style")
                        }
                    }
                    HStack { Button("Import SRT…") { model.importSRT() }; Button("Export SRT…") { model.exportSRT() } }.buttonStyle(PillStyle())
                    Heading("Transcript")
                    if words.isEmpty {
                        Text("Transcribe the timeline to read it here. Then select words and press Delete to cut them from the video. Speech is recognised on this Mac and never uploaded.").font(.system(size: 11.5)).foregroundStyle(Theme.faint).fixedSize(horizontal: false, vertical: true)
                    } else {
                        TextField("Find a word", text: $search).textFieldStyle(.roundedBorder).controlSize(.small)
                        LazyVStack(alignment: .leading, spacing: 9) { ForEach(Array(paragraphs(words).enumerated()), id: \.offset) { _, r in paragraph(r, words) } }
                    }
                }.padding(10)
            }
            if let text = fix, !picked.isEmpty {
                HStack {
                    TextField("What was really said", text: Binding(get: { text }, set: { fix = $0 })).textFieldStyle(.roundedBorder).focused($fixing).onSubmit { apply(heard) }.onExitCommand { fix = nil }
                    Button("Fix") { apply(heard) }.buttonStyle(PillStyle(primary: true))
                }.padding(10).background(Theme.raised).onAppear { fixing = true }
            } else if !picked.isEmpty {
                HStack { Text("\(picked.count) word\(picked.count == 1 ? "" : "s")").font(.system(size: 11)).foregroundStyle(Theme.dim); Spacer(); Button("Clear") { picked = [] }.buttonStyle(PillStyle()); Button("Fix…") { fix = picked.sorted().map { words[$0].text }.joined(separator: " ") }.buttonStyle(PillStyle()).help("Correct misheard words without changing the video"); Button("Cut from video") { cut(words) }.buttonStyle(PillStyle(primary: true)).keyboardShortcut(.delete, modifiers: []) }.padding(10).background(Theme.raised)
            }
        }
        .onChange(of: words.count) { _, _ in picked = []; anchor = nil; fix = nil }
        .onChange(of: picked) { _, _ in fix = nil }
    }
    private func apply(_ heard: [(word: WordTiming, clipID: String, index: Int)]) {
        guard let t = fix?.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
        model.fixWords(picked.sorted().filter(heard.indices.contains).map { (heard[$0].clipID, heard[$0].index) }, t)
        fix = nil; picked = []
    }
    private func paragraphs(_ w: [WordTiming]) -> [Range<Int>] {
        var out: [Range<Int>] = [], a = 0
        for i in w.indices { if i + 1 == w.count || (".!?".contains(w[i].text.last ?? " ") && i - a > 4) || w[i + 1].start - w[i].end > 1 || i - a > 60 { out.append(a..<(i + 1)); a = i + 1 } }
        return out
    }
    private func paragraph(_ r: Range<Int>, _ words: [WordTiming]) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Button(formatClock(words[r.lowerBound].start)) { model.engine.seek(to: words[r.lowerBound].start) }.buttonStyle(.plain).font(.system(size: 9.5).monospacedDigit()).foregroundStyle(Theme.faint).frame(width: 30, alignment: .leading).padding(.top, 3)
            Flow(spacing: 0) {
                ForEach(r, id: \.self) { i in
                    let on = picked.contains(i), found = !search.isEmpty && words[i].text.localizedCaseInsensitiveContains(search), filler = Transcript.fillers.contains(Transcript.normal(words[i].text))
                    Text(words[i].text).font(.system(size: 12)).foregroundStyle(on ? .black.opacity(0.85) : filler ? Theme.accent : Theme.text)
                        .padding(.horizontal, 2.5).padding(.vertical, 1.5).background(on ? Theme.accent : found ? Color.yellow.opacity(0.35) : .clear, in: RoundedRectangle(cornerRadius: 3)).contentShape(Rectangle())
                        .onTapGesture { tap(i, words) }
                }
            }
        }
    }
    private func tap(_ i: Int, _ words: [WordTiming]) {
        let m = NSEvent.modifierFlags
        if m.contains(.shift), let a = anchor { picked.formUnion(min(a, i)...max(a, i)) }
        else if m.contains(.command) { picked.formSymmetricDifference([i]); anchor = i }
        else { picked = picked == [i] ? [] : [i]; anchor = i; model.engine.seek(to: words[i].start) }
    }
    private func cut(_ words: [WordTiming]) {
        let spans = picked.sorted().map { i -> TimeSpan in
            // Take the gap after a word when the next word goes too, so runs are removed cleanly.
            let end = picked.contains(i + 1) && i + 1 < words.count ? words[i + 1].start : words[i].end
            return TimeSpan(words[i].start, max(end, words[i].end))
        }
        model.session.edit("Cut words") { $0.cutRanges(TimeSpan.merged(spans, gap: 0.03)) }
        picked = []
    }
}

/// Lays children out left to right and wraps, like text.
struct Flow: Layout {
    var spacing: CGFloat = 4
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize { arrange(proposal.width ?? 300, subviews).size }
    func placeSubviews(in b: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) { for (s, p) in zip(subviews, arrange(b.width, subviews).points) { s.place(at: CGPoint(x: b.minX + p.x, y: b.minY + p.y), proposal: .unspecified) } }
    private func arrange(_ w: CGFloat, _ v: Subviews) -> (points: [CGPoint], size: CGSize) {
        var pts: [CGPoint] = [], x: CGFloat = 0, y: CGFloat = 0, line: CGFloat = 0
        for s in v { let z = s.sizeThatFits(.unspecified); if x > 0, x + z.width > w { x = 0; y += line + 1; line = 0 }; pts.append(CGPoint(x: x, y: y)); x += z.width + spacing; line = max(line, z.height) }
        return (pts, CGSize(width: w, height: y + line))
    }
}
