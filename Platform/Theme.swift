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

/// Near-black with a faint lavender cast; lavender only marks focus, selection and the one main
/// action on screen. Flat: no gradients or glows. Mint and rose are for pass/fail, orchid for
/// warnings. Never gold.
///
/// The system accent colour is the user's choice (it can be blue), and macOS ignores an app's
/// AccentColor when the user picked one. So checkboxes, pickers, spinners, tabs and dialogs here
/// are drawn by the app instead of AppKit, and the window chrome is painted to match.
enum Palette {
    /// Title bar, activity bar and status bar: the blackest layer.
    static let chrome = Color(hex: 0x050507)
    /// The main editor/chat area.
    static let base = Color(hex: 0x08080B)
    /// Side bar.
    static let raised = Color(hex: 0x0B0A0F)
    static let card = Color(hex: 0x111017)
    /// Inset surfaces: code blocks and command output.
    static let well = Color(hex: 0x0C0B10)
    static let cardHover = Color(hex: 0x18161F)
    /// Dividers inside a surface: barely there.
    static let hairline = Color(hex: 0xB9A5FF, opacity: 0.075)
    /// Structural lavender lines: the side panel's edge, cards and the composer at rest.
    static let edge = Color(hex: 0xB9A5FF, opacity: 0.17)
    /// Borders and text of the black buttons, and small labels that shouldn't glare.
    static let lavenderGray = Color(hex: 0xA59FC2)

    static let accent = Color(hex: 0xB9A5FF)
    static let accentBright = Color(hex: 0xDCD0FF)
    static let accentDeep = Color(hex: 0x9479F5)
    /// Fill behind selected rows, tabs and highlighted cards.
    static let accentWash = Color(hex: 0xB9A5FF, opacity: 0.11)
    /// Text and icons drawn on a lavender fill.
    static let onAccent = Color(hex: 0x1A1430)

    static let text = Color(hex: 0xECE9F6)
    /// Body copy that sits under a title: softer than `text` so long replies don't glare.
    static let textSoft = Color(hex: 0xCAC5DC)
    static let textMuted = Color(hex: 0x9791B0)
    static let textFaint = Color(hex: 0x7A7492)   // 4.5:1 on the base, still well under textMuted

    static let pass = Color(hex: 0x6CC79A)
    static let fail = Color(hex: 0xEE6E7E)
    static let warn = Color(hex: 0xE59ACB)
    /// Information: reports, charts, links, and a file changed in the working tree (VS Code colours these blue-ish).
    static let sky = Color(hex: 0x89B4FA)
    /// The status bar's place block at its left end, like VS Code's remote indicator: the one solid fill in the chrome.
    static let statusBlock = Color(hex: 0x6E58D6)

    static let mono = Font.system(size: 12, design: .monospaced)
    static let monoSmall = Font.system(size: 11, design: .monospaced)

    static let baseNS = NSColor(srgbRed: 0x05 / 255, green: 0x05 / 255, blue: 0x07 / 255, alpha: 1)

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

/// A multi-line editor that matches `inputField()`: no scroller, lavender border while focused.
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
        self.font(.system(size: 10.5, weight: .semibold)).tracking(0.7).textCase(.uppercase).foregroundStyle(Palette.lavenderGray.opacity(0.75))
    }
}

// MARK: - Button styles

/// The main action: black with a lavender-gray outline and text. Brightens on hover; no glow.
struct PrimaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Styled(configuration: configuration) }

    private struct Styled: View {
        let configuration: Configuration
        @Environment(\.isEnabled) private var enabled
        @State private var hovered = false
        var body: some View {
            let active = enabled && (hovered || configuration.isPressed)
            configuration.label
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(enabled ? (active ? Palette.accentBright : Color(hex: 0xD8CEFA)) : Palette.textFaint)
                .padding(.horizontal, 12).padding(.vertical, 5.5)
                .background(configuration.isPressed ? Palette.chrome : (active ? Color(hex: 0x15131D) : Color(hex: 0x0D0C12)),
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(enabled ? (active ? Palette.accent.opacity(0.85) : Palette.accent.opacity(0.48)) : Palette.hairline, lineWidth: 1))
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .onHover { hovered = $0 }
                .animation(.easeOut(duration: 0.1), value: hovered)
        }
    }
}

/// Everything else: black with a hairline border.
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
                .background(configuration.isPressed ? Palette.chrome : (active ? Palette.cardHover : Palette.card),
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(active ? (destructive ? Palette.fail.opacity(0.45) : Palette.lavenderGray.opacity(0.45)) : Palette.lavenderGray.opacity(0.16), lineWidth: 1))
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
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
                .foregroundStyle(enabled ? (hovered ? Palette.accentBright : Palette.lavenderGray) : Palette.textFaint.opacity(0.6))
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

/// Sidebar rows: lavender wash when selected, a faint lift on hover.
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
                .background(selected ? Palette.accentWash : (hovered ? Palette.card.opacity(0.7) : .clear),
                            in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(selected ? Palette.accent.opacity(0.28) : .clear, lineWidth: 1))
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

// MARK: - Controls drawn in lavender

/// A checkbox in the app's colours. Used instead of the system one, which follows the user's accent.
struct LavenderCheckboxStyle: ToggleStyle {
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

extension ToggleStyle where Self == LavenderCheckboxStyle { static var lavender: LavenderCheckboxStyle { .init() } }

/// A spinning lavender arc. The system spinner ignores `.tint` on macOS.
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

/// A pop-up picker drawn like `inputField()` with a lavender chevron.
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

/// A confirmation drawn inside the window, so its buttons are lavender rather than the system accent.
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
                        Text(r.message).font(.system(size: 12.5)).foregroundStyle(Palette.lavenderGray)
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
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Palette.accent.opacity(0.4), lineWidth: 1))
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

/// Paints the hosting window: lavender-gray background and a transparent title bar.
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
