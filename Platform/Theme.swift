import AppKit
import SwiftUI
import PlatformKit

extension Color {
    init(hex: UInt32, opacity: Double = 1) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255,
                  opacity: opacity)
    }
}

/// Every colour the app draws with comes from the live theme (`ThemeStore`, Settings › Appearance): dark slate islands,
/// spruce for structure, sea grass for focus and the main action by default. Surfaces are flat; the only gradients are
/// the moving ones that mark work in progress (the thinking shimmer, the composer's travelling edge). Never gold.
///
/// The system accent colour is the user's choice (it can be blue), and macOS ignores an app's
/// AccentColor when the user picked one. So checkboxes, pickers, spinners, tabs and dialogs here
/// are drawn by the app instead of AppKit, and the window chrome is painted to match.
@MainActor
enum Palette {
    private static var theme: ThemePalette { ThemeStore.shared.palette }

    /// The window behind the islands: title bar and the team rail.
    static var chrome: Color { theme.chrome }
    /// The islands: the main editor/chat area and the side bar.
    static var base: Color { theme.base }
    static var raised: Color { theme.raised }
    static var card: Color { theme.card }
    /// Inset surfaces: code blocks and command output.
    static var well: Color { theme.well }
    static var cardHover: Color { theme.cardHover }
    /// Dividers inside a surface: barely there.
    static var hairline: Color { theme.hairline }
    /// Structural lines: cards and the composer at rest.
    static var edge: Color { theme.edge }
    /// The structure colour itself (spruce by default): an edge that should be seen.
    static var structure: Color { theme.structure }
    /// Fill behind the selected row or tab.
    static var selection: Color { theme.selection }
    /// Small labels and secondary text that shouldn't glare.
    static var sage: Color { theme.sage }

    static var accent: Color { theme.accent }
    static var accentBright: Color { theme.accentBright }
    static var accentDeep: Color { theme.accentDeep }
    /// A faint wash of the accent behind highlighted cards.
    static var accentWash: Color { theme.accentWash }
    /// Text and icons drawn on an accent fill.
    static var onAccent: Color { theme.onAccent }

    static var text: Color { theme.text }
    /// Body copy that sits under a title: softer than `text` so long replies don't glare.
    static var textSoft: Color { theme.textSoft }
    static var textMuted: Color { theme.textMuted }
    /// At least 4.5:1 on a card whatever the theme.
    static var textFaint: Color { theme.textFaint }

    nonisolated static let pass = Color(hex: 0x8EDDB0)
    nonisolated static let fail = Color(hex: 0xEE8A84)
    /// Waiting on you, and warnings: apricot, never gold.
    nonisolated static let warn = Color(hex: 0xF2BB8C)
    /// Information: reports, charts, links, and a file changed in the working tree.
    nonisolated static let sky = Color(hex: 0x92BEEE)

    nonisolated static let mono = Font.system(size: 12, design: .monospaced)
    nonisolated static let monoSmall = Font.system(size: 11, design: .monospaced)

    static var baseNS: NSColor { theme.chromeNS }

    /// Each AI's own soft colour, the same everywhere: its badge in the team rail, its avatar in the chat.
    static func agent(_ provider: AgentProvider?) -> Color {
        guard let provider else { return accent }
        switch provider {
        case .claude: return Color(hex: 0xC9B6F2)
        case .codex: return Color(hex: 0x9DB8F5)
        case .kimi: return Color(hex: 0xEBA9C8)
        default:
            let others: [UInt32] = [0xA9DCC9, 0xE9C6A0, 0xB9C8D8, 0xD9B3E6, 0xA8D3EC]
            let sum = provider.rawValue.unicodeScalars.reduce(0) { $0 + Int($1.value) }
            return Color(hex: others[sum % others.count])
        }
    }

    static func color(for status: TaskStatus) -> Color {
        switch status {
        case .queued: textMuted
        case .running: accent
        case .verifying: accentBright
        case .failed: fail
        case .readyToMerge: accentBright
        case .merged: pass
        }
    }
}

// MARK: - Modifiers

struct CardModifier: ViewModifier {
    var padding: CGFloat = 14
    var tint: Color? = nil
    func body(content: Content) -> some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Palette.card, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder((tint ?? Palette.edge).opacity(tint == nil ? 1 : 0.5), lineWidth: 1)
            )
    }
}

struct InputFieldModifier: ViewModifier {
    @FocusState private var focused: Bool
    func body(content: Content) -> some View {
        content
            .textFieldStyle(.plain)
            .focused($focused)
            .foregroundStyle(Palette.text)
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(Palette.base, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(focused ? Palette.accent.opacity(0.75) : Palette.edge, lineWidth: 1))
            .animation(.easeOut(duration: 0.12), value: focused)
    }
}

/// A multi-line editor that matches `inputField()`: no scroller, accent border while focused.
struct EditorBox: View {
    @Binding var text: String
    var height: CGFloat = 100
    var font: Font = .system(size: 13)
    @FocusState private var focused: Bool

    var body: some View {
        TextEditor(text: $text)
            .focused($focused)
            .font(font)
            .scrollContentBackground(.hidden)
            .scrollIndicators(.never)
            .foregroundStyle(Palette.text)
            .padding(6)
            .frame(height: height)
            .background(Palette.base, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(focused ? Palette.accent.opacity(0.75) : Palette.edge, lineWidth: 1))
    }
}

extension View {
    func card(padding: CGFloat = 14, tint: Color? = nil) -> some View { modifier(CardModifier(padding: padding, tint: tint)) }
    func inputField() -> some View { modifier(InputFieldModifier()) }
    func sectionLabel() -> some View {
        self.font(.system(size: 10.5, weight: .semibold)).tracking(0.7).textCase(.uppercase).foregroundStyle(Palette.sage.opacity(0.75))
    }
}

// MARK: - Button styles

/// The main action: filled with the accent, dark ink on it. One per view; brightens on hover, no glow.
struct PrimaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Styled(configuration: configuration) }

    private struct Styled: View {
        let configuration: Configuration
        @Environment(\.isEnabled) private var enabled
        @State private var hovered = false
        var body: some View {
            let fill = !enabled ? Palette.card : configuration.isPressed ? Palette.accentDeep : hovered ? Palette.accentBright : Palette.accent
            configuration.label
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(enabled ? Palette.onAccent : Palette.textFaint)
                .padding(.horizontal, 12).padding(.vertical, 5.5)
                .background(fill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(enabled ? .clear : Palette.hairline, lineWidth: 1))
                .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .onHover { hovered = $0 }
                .animation(.easeOut(duration: 0.12), value: hovered)
        }
    }
}

/// Everything else: a card-coloured button with a quiet border.
struct SecondaryButtonStyle: ButtonStyle {
    var role: ButtonRole? = nil
    func makeBody(configuration: Configuration) -> some View { Styled(configuration: configuration, destructive: role == .destructive) }

    private struct Styled: View {
        let configuration: Configuration
        let destructive: Bool
        @Environment(\.isEnabled) private var enabled
        @State private var hovered = false
        var body: some View {
            let active = enabled && (hovered || configuration.isPressed)
            let tint = destructive ? Palette.fail : (active ? Palette.text : Palette.textSoft)
            configuration.label
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(tint.opacity(enabled ? 1 : 0.4))
                .padding(.horizontal, 11).padding(.vertical, 5.5)
                .background(configuration.isPressed ? Palette.well : (active ? Palette.cardHover : Palette.card),
                            in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(active ? (destructive ? Palette.fail.opacity(0.45) : Palette.structure.opacity(0.7)) : Palette.sage.opacity(0.14), lineWidth: 1))
                .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .onHover { hovered = $0 }
                .animation(.easeOut(duration: 0.1), value: hovered)
        }
    }
}

/// Square icon buttons in bars and headers (VS Code style).
struct IconButtonStyle: ButtonStyle {
    var size: CGFloat = 26
    func makeBody(configuration: Configuration) -> some View { Styled(configuration: configuration, size: size) }

    private struct Styled: View {
        let configuration: Configuration
        let size: CGFloat
        @Environment(\.isEnabled) private var enabled
        @State private var hovered = false
        var body: some View {
            configuration.label
                .font(.system(size: 13))
                .foregroundStyle(enabled ? (hovered ? Palette.accentBright : Palette.sage) : Palette.textFaint.opacity(0.6))
                .frame(width: size, height: size)
                .background(configuration.isPressed ? Palette.cardHover : (hovered && enabled ? Palette.card : .clear),
                            in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                .contentShape(Rectangle())
                .onHover { hovered = $0 }
        }
    }
}

extension ButtonStyle where Self == IconButtonStyle {
    static var icon: IconButtonStyle { .init() }
}

struct GhostButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Styled(configuration: configuration) }

    private struct Styled: View {
        let configuration: Configuration
        @Environment(\.isEnabled) private var enabled
        @State private var hovered = false
        var body: some View {
            configuration.label
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle((configuration.isPressed || hovered ? Palette.accentBright : Palette.accent).opacity(enabled ? 1 : 0.35))
                .contentShape(Rectangle())
                .onHover { hovered = enabled && $0 }
        }
    }
}

/// Sidebar rows: the selection fill when selected, a faint lift on hover.
struct RowButtonStyle: ButtonStyle {
    var selected: Bool
    var cornerRadius: CGFloat = 8
    func makeBody(configuration: Configuration) -> some View { Styled(configuration: configuration, selected: selected, cornerRadius: cornerRadius) }

    private struct Styled: View {
        let configuration: Configuration
        let selected: Bool
        let cornerRadius: CGFloat
        @State private var hovered = false
        var body: some View {
            configuration.label
                .background(selected ? Palette.selection : (hovered ? Palette.card.opacity(0.7) : .clear),
                            in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .onHover { hovered = $0 }
        }
    }
}

extension ButtonStyle where Self == PrimaryButtonStyle { static var primary: PrimaryButtonStyle { .init() } }
extension ButtonStyle where Self == GhostButtonStyle { static var ghost: GhostButtonStyle { .init() } }
extension ButtonStyle where Self == SecondaryButtonStyle {
    static var secondary: SecondaryButtonStyle { .init() }
    static var secondaryDestructive: SecondaryButtonStyle { .init(role: .destructive) }
}

// MARK: - Controls drawn in the theme

/// A checkbox in the theme's colours. Used instead of the system one, which follows the user's accent.
struct ThemedCheckboxStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            HStack(spacing: 9) {
                ZStack {
                    RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                        .fill(configuration.isOn ? Palette.accent : Palette.base)
                    RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                        .strokeBorder(configuration.isOn ? Palette.accentBright.opacity(0.6) : Palette.textFaint.opacity(0.7), lineWidth: 1)
                    if configuration.isOn {
                        Image(systemName: "checkmark").font(.system(size: 9.5, weight: .heavy)).foregroundStyle(Palette.onAccent)
                    }
                }
                .frame(width: 16, height: 16)
                configuration.label.font(.system(size: 13)).foregroundStyle(Palette.text)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .animation(.easeOut(duration: 0.12), value: configuration.isOn)
    }
}

extension ToggleStyle where Self == ThemedCheckboxStyle { static var themed: ThemedCheckboxStyle { .init() } }

/// A spinning accent arc. The system spinner ignores `.tint` on macOS.
struct Spinner: View {
    var size: CGFloat = 12
    var lineWidth: CGFloat? = nil
    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 45)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            Circle()
                .trim(from: 0, to: 0.72)
                .stroke(AngularGradient(colors: [Palette.accent.opacity(0.05), Palette.accent], center: .center,
                                        startAngle: .degrees(0), endAngle: .degrees(260)),
                        style: StrokeStyle(lineWidth: lineWidth ?? max(1.5, size / 7), lineCap: .round))
                .rotationEffect(.degrees(t.truncatingRemainder(dividingBy: 0.9) / 0.9 * 360))
        }
        .frame(width: size, height: size)
        .accessibilityLabel("Working")
    }
}

/// A pop-up picker drawn like `inputField()` with an accent chevron.
struct MenuPicker<Value: Hashable>: View {
    @Binding var selection: Value
    let options: [Value]
    let title: (Value) -> String
    var mono = false

    var body: some View {
        Menu {
            ForEach(options, id: \.self) { option in
                Button { selection = option } label: {
                    if option == selection { Label(title(option), systemImage: "checkmark") } else { Text(title(option)) }
                }
            }
        } label: {
            HStack(spacing: 8) {
                Text(title(selection))
                    .font(mono ? .system(size: 12.5, design: .monospaced) : .system(size: 13, weight: .medium))
                    .foregroundStyle(Palette.text).lineLimit(1)
                Spacer(minLength: 4)
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 9.5, weight: .bold)).foregroundStyle(Palette.accent)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Palette.base, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Palette.edge, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
    }
}

/// A confirmation drawn inside the window, so its buttons follow the theme rather than the system accent.
struct ConfirmRequest: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    let actionTitle: String
    var destructive = true
    let action: () -> Void
}

struct ConfirmOverlay: ViewModifier {
    @Binding var request: ConfirmRequest?

    func body(content: Content) -> some View {
        content.overlay {
            if let r = request {
                ZStack {
                    Color.black.opacity(0.45).ignoresSafeArea().onTapGesture { request = nil }
                    VStack(alignment: .leading, spacing: 10) {
                        Text(r.title).font(.system(size: 15, weight: .semibold)).foregroundStyle(Palette.text)
                        Text(r.message).font(.system(size: 12.5)).foregroundStyle(Palette.sage)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 10) {
                            Spacer()
                            Button("Cancel") { request = nil }.buttonStyle(.secondary).keyboardShortcut(.cancelAction)
                            if r.destructive {
                                Button(r.actionTitle) { request = nil; r.action() }.buttonStyle(.secondaryDestructive)
                            } else {
                                Button(r.actionTitle) { request = nil; r.action() }.buttonStyle(.primary).keyboardShortcut(.defaultAction)
                            }
                        }
                        .padding(.top, 6)
                    }
                    .padding(20)
                    .frame(width: 380)
                    .background(Palette.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Palette.structure.opacity(0.8), lineWidth: 1))
                    .shadow(color: .black.opacity(0.55), radius: 24, y: 8)
                }
                .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.15), value: request?.id)
    }
}

extension View {
    func confirmOverlay(_ request: Binding<ConfirmRequest?>) -> some View { modifier(ConfirmOverlay(request: request)) }
}

/// Paints the hosting window: the theme's chrome behind a transparent title bar.
struct WindowChrome: NSViewRepresentable {
    var hideTitle = false
    func makeNSView(context: Context) -> NSView { ChromeView(hideTitle: hideTitle) }
    func updateNSView(_ nsView: NSView, context: Context) {}

    final class ChromeView: NSView {
        let hideTitle: Bool
        init(hideTitle: Bool) { self.hideTitle = hideTitle; super.init(frame: .zero) }
        required init?(coder: NSCoder) { nil }
        private var observation: NSKeyValueObservation?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
            // SwiftUI turns the Settings window's title bar opaque again after showing it; turn it back.
            observation = window?.observe(\.titlebarAppearsTransparent, options: [.new]) { window, _ in
                MainActor.assumeIsolated {
                    if !window.titlebarAppearsTransparent { window.titlebarAppearsTransparent = true }
                }
            }
            // SwiftUI can configure the window again after it is shown (the Settings window does), so apply twice more.
            Task { @MainActor [weak self] in
                self?.apply()
                try? await Task.sleep(for: .milliseconds(300))
                self?.apply()
            }
        }

        private func apply() {
            guard let window else { return }
            window.titlebarAppearsTransparent = true
            window.backgroundColor = Palette.baseNS
            window.styleMask.insert(.fullSizeContentView)
            if hideTitle { window.titleVisibility = .hidden }
        }
    }
}

// MARK: - Small components

struct StatusPill: View {
    let status: TaskStatus
    var body: some View {
        let c = Palette.color(for: status)
        HStack(spacing: 5) {
            Circle().fill(c).frame(width: 6, height: 6)
            Text(status.label).font(.system(size: 11, weight: .semibold))
        }
        .foregroundStyle(c)
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(c.opacity(0.13), in: Capsule())
        .overlay(Capsule().strokeBorder(c.opacity(0.35), lineWidth: 0.5))
    }
}

struct Badge: View {
    let text: String
    var tint: Color = Palette.textMuted
    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(tint)
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
    }
}

struct Callout: View {
    let text: String
    var tint: Color = Palette.fail
    var icon: String = "exclamationmark.triangle.fill"
    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon).foregroundStyle(tint)
            Text(text).foregroundStyle(Palette.text).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.system(size: 12.5))
        .padding(10)
        .background(tint.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(tint.opacity(0.35), lineWidth: 1))
    }
}

enum Format {
    static func duration(_ seconds: TimeInterval) -> String {
        if seconds < 60 { return String(format: "%.1fs", seconds) }
        let s = Int(seconds)
        if s < 3600 { return "\(s / 60)m \(s % 60)s" }
        return "\(s / 3600)h \((s % 3600) / 60)m"
    }
    static func number(_ n: Int?) -> String {
        guard let n else { return "—" }
        return n.formatted(.number)
    }
    static func time(_ d: Date) -> String { d.formatted(date: .omitted, time: .standard) }
    /// "3:40 PM", or "Fri 3:40 PM" when it isn't today.
    static func clock(_ d: Date) -> String {
        Calendar.current.isDateInToday(d) ? d.formatted(date: .omitted, time: .shortened)
            : d.formatted(.dateTime.weekday(.abbreviated).hour().minute())
    }
    /// "in 40m", "in 3h", "in 2d"; "now" once it's passed.
    static func relative(_ d: Date, now: Date = Date()) -> String {
        let s = d.timeIntervalSince(now)
        if s < 60 { return "now" }
        if s < 3600 { return "in \(Int(s / 60))m" }
        if s < 86_400 { return "in \(Int(s / 3600))h" }
        return "in \(Int((s / 86_400).rounded()))d"
    }
    /// "now", "5m", "3h", "2d", or a date — for dense lists.
    static func ago(_ d: Date, now: Date = Date()) -> String {
        let s = max(0, now.timeIntervalSince(d))
        if s < 60 { return "now" }
        if s < 3600 { return "\(Int(s / 60))m" }
        if s < 86_400 { return "\(Int(s / 3600))h" }
        if s < 7 * 86_400 { return "\(Int(s / 86_400))d" }
        return d.formatted(.dateTime.month(.abbreviated).day())
    }
    static func bytes(_ n: Int) -> String { ByteCountFormatter.string(fromByteCount: Int64(n), countStyle: .file) }
}
