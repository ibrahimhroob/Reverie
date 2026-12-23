import SwiftUI
import AppKit
import ReverieCore

/// `@State` is a macro in current SDKs and its plugin ships only with Xcode. The property wrapper itself works everywhere.
typealias UIState = SwiftUI.State
typealias Transition = ReverieCore.Transition

enum Theme {
    static let window = Color(red: 0.075, green: 0.078, blue: 0.086)
    static let panel = Color(red: 0.106, green: 0.110, blue: 0.122)
    static let raised = Color(red: 0.153, green: 0.159, blue: 0.176)
    static let hover = Color(red: 0.196, green: 0.204, blue: 0.225)
    static let line = Color.white.opacity(0.075)
    static let text = Color.white.opacity(0.92), dim = Color.white.opacity(0.62), faint = Color.white.opacity(0.42)
    static let accent = Color(red: 1, green: 0.45, blue: 0.32)

    enum NS {
        static let window = NSColor(srgbRed: 0.075, green: 0.078, blue: 0.086, alpha: 1)
        static let panel = NSColor(srgbRed: 0.106, green: 0.110, blue: 0.122, alpha: 1)
        static let row = NSColor(srgbRed: 0.090, green: 0.094, blue: 0.104, alpha: 1)
        static let raised = NSColor(srgbRed: 0.153, green: 0.159, blue: 0.176, alpha: 1)
        static let line = NSColor.white.withAlphaComponent(0.075)
        static let accent = NSColor(srgbRed: 1, green: 0.45, blue: 0.32, alpha: 1)
        static let video = NSColor(srgbRed: 0.20, green: 0.32, blue: 0.47, alpha: 1), videoTop = NSColor(srgbRed: 0.31, green: 0.49, blue: 0.70, alpha: 1)
        static let audio = NSColor(srgbRed: 0.12, green: 0.31, blue: 0.29, alpha: 1), wave = NSColor(srgbRed: 0.36, green: 0.76, blue: 0.67, alpha: 1)
        static let title = NSColor(srgbRed: 0.45, green: 0.29, blue: 0.50, alpha: 1), caption = NSColor(srgbRed: 0.52, green: 0.36, blue: 0.20, alpha: 1)
        static let solid = NSColor(srgbRed: 0.36, green: 0.37, blue: 0.24, alpha: 1), adjust = NSColor(srgbRed: 0.30, green: 0.31, blue: 0.42, alpha: 1)
    }
}

struct IconButton: View {
    let icon: String, help: String
    var active = false, size: CGFloat = 13
    let action: () -> Void
    @UIState private var over = false
    @Environment(\.isEnabled) private var enabled
    init(_ icon: String, _ help: String, active: Bool = false, size: CGFloat = 13, action: @escaping () -> Void) { self.icon = icon; self.help = help; self.active = active; self.size = size; self.action = action }
    var body: some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: size, weight: .medium))
                .foregroundStyle(active ? Theme.accent : enabled ? Theme.text.opacity(0.85) : Theme.faint.opacity(0.5))
                .frame(width: size + 15, height: size + 13)
                .background(RoundedRectangle(cornerRadius: 6).fill(active ? Theme.accent.opacity(0.16) : over && enabled ? Theme.hover : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).onHover { over = $0 }.help(help).accessibilityLabel(help)
    }
}

struct PillStyle: ButtonStyle {
    var primary = false
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration c: Configuration) -> some View {
        c.label.font(.system(size: 12, weight: .semibold))
            .foregroundStyle(primary ? Color.black.opacity(0.85) : Theme.text)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 7).fill(primary ? Theme.accent : Theme.raised))
            .brightness(c.isPressed ? -0.1 : 0).opacity(enabled ? 1 : 0.4).contentShape(Rectangle())
    }
}

/// Collapsible inspector group with an optional reset.
struct Group2<Content: View>: View {
    let title: String
    var reset: (() -> Void)?
    @ViewBuilder var content: Content
    @UIState private var open = true
    init(_ title: String, reset: (() -> Void)? = nil, @ViewBuilder content: () -> Content) { self.title = title; self.reset = reset; self.content = content() }
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                Button { withAnimation(.easeOut(duration: 0.15)) { open.toggle() } } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.right").font(.system(size: 8, weight: .bold)).rotationEffect(.degrees(open ? 90 : 0)).foregroundStyle(Theme.faint)
                        Text(title).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(Theme.text)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
                Spacer()
                if let reset { Button("Reset", action: reset).buttonStyle(.plain).font(.system(size: 10.5)).foregroundStyle(Theme.faint) }
            }
            if open { content }
        }
        .padding(.horizontal, 14).padding(.vertical, 11)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.line).frame(height: 1) }
    }
}

/// Slider with a number field. Drag either; double-click the label to reset.
struct ParamRow: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var neutral = 0.0, scale = 1.0, unit = "", digits = 0
    var keyed: Bool?            // nil: can't be animated; true: a keyframe sits at the playhead
    var animated = false
    var toggleKey: (() -> Void)?
    @UIState private var draft = ""
    @FocusState private var editing: Bool

    private var shown: String { String(format: "%.\(digits)f", value * scale) }
    private func commit() { if let v = Double(draft.replacingOccurrences(of: unit, with: "").replacingOccurrences(of: ",", with: ".").trimmingCharacters(in: .whitespaces)) { value = (v / scale).clamped(range.lowerBound, range.upperBound) } }

    var body: some View {
        HStack(spacing: 8) {
            Text(title).font(.system(size: 11)).foregroundStyle(Theme.dim).frame(width: 74, alignment: .leading).lineLimit(1)
                .contentShape(Rectangle()).onTapGesture(count: 2) { value = neutral }.help("Double-click to reset")
            GeometryReader { g in
                let w = g.size.width, span = range.upperBound - range.lowerBound
                let x = (value.clamped(range.lowerBound, range.upperBound) - range.lowerBound) / span * w, n = (neutral.clamped(range.lowerBound, range.upperBound) - range.lowerBound) / span * w
                ZStack(alignment: .leading) {
                    Capsule().fill(Theme.raised).frame(height: 4)
                    Capsule().fill(Theme.accent.opacity(0.85)).frame(width: max(2, abs(x - n)), height: 4).offset(x: min(x, n))
                    Circle().fill(Color(white: 0.93)).frame(width: 11, height: 11).offset(x: x - 5.5).shadow(color: .black.opacity(0.4), radius: 1, y: 0.5)
                }
                .frame(maxHeight: .infinity).contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { d in
                    editing = false
                    var v = range.lowerBound + (d.location.x / max(1, w)).clamped(0, 1) * span
                    if abs((v - neutral) / span) < 0.012 { v = neutral }
                    value = v
                })
            }
            .frame(height: 16)
            .accessibilityElement().accessibilityLabel(title).accessibilityValue(shown + unit)
            .accessibilityAdjustableAction { value = (value + ($0 == .increment ? 1 : -1) * (range.upperBound - range.lowerBound) / 50).clamped(range.lowerBound, range.upperBound) }
            TextField("", text: editing ? $draft : .constant(shown + unit)).textFieldStyle(.plain).focused($editing)
                .font(.system(size: 11).monospacedDigit()).multilineTextAlignment(.trailing).foregroundStyle(Theme.text)
                .frame(width: 46).padding(.vertical, 2).padding(.horizontal, 4).background(RoundedRectangle(cornerRadius: 4).fill(editing ? Theme.hover : Theme.raised.opacity(0.6)))
                .onChange(of: editing) { _, on in if on { draft = shown } else { commit() } }
                .onSubmit { editing = false }
            if let keyed {
                Button { toggleKey?() } label: { Image(systemName: keyed ? "diamond.fill" : "diamond").font(.system(size: 9)).foregroundStyle(animated ? Theme.accent : Theme.faint).frame(width: 14, height: 16).contentShape(Rectangle()) }
                    .buttonStyle(.plain).help(keyed ? "Remove this keyframe" : "Add a keyframe at the playhead").accessibilityLabel("\(title) keyframe")
            }
        }
    }
}

struct PickRow<T: Hashable>: View {
    let title: String
    @Binding var value: T
    let options: [(T, String)]
    var body: some View {
        HStack(spacing: 8) {
            Text(title).font(.system(size: 11)).foregroundStyle(Theme.dim).frame(width: 74, alignment: .leading)
            Picker("", selection: $value) { ForEach(options, id: \.0) { Text($0.1).tag($0.0) } }.labelsHidden().controlSize(.small)
            Spacer(minLength: 0)
        }
    }
}

struct ToggleRow: View {
    let title: String
    @Binding var value: Bool
    var body: some View {
        HStack { Text(title).font(.system(size: 11)).foregroundStyle(Theme.dim); Spacer(); Toggle("", isOn: $value).labelsHidden().toggleStyle(.switch).controlSize(.mini) }
    }
}

struct ColorRow: View {
    let title: String
    @Binding var value: RGBA
    var opacity = true
    var body: some View {
        HStack { Text(title).font(.system(size: 11)).foregroundStyle(Theme.dim).frame(width: 74, alignment: .leading); ColorPicker("", selection: Binding(get: { value.color }, set: { value = RGBA($0) }), supportsOpacity: opacity).labelsHidden().controlSize(.small); Spacer() }
    }
}

extension RGBA {
    var color: Color { Color(.sRGB, red: r, green: g, blue: b, opacity: a) }
    init(_ c: Color) { let n = NSColor(c).usingColorSpace(.sRGB) ?? .white; self.init(n.redComponent, n.greenComponent, n.blueComponent, n.alphaComponent) }
}

func spaced(_ s: String) -> String {
    let t = s.replacingOccurrences(of: "([a-z])([A-Z])", with: "$1 $2", options: .regularExpression)
    return t.prefix(1).uppercased() + t.dropFirst().lowercased()
}
