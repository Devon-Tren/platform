import AppKit
import SwiftUI
import PlatformKit

/// What a page artifact is shown in: the tab itself, or a device the way a simulator shows an app. An AI picks one
/// with `<meta name="platform-device" content="phone">` in a mockup's head; you can switch it in the artifact's tab.
enum ArtifactDevice: String, CaseIterable, Identifiable {
    case fill, phone, tablet, mac, browser

    var id: String { rawValue }

    var label: String {
        switch self {
        case .fill: "Fill the tab"
        case .phone: "iPhone"
        case .tablet: "iPad"
        case .mac: "Mac window"
        case .browser: "Browser"
        }
    }

    var icon: String {
        switch self {
        case .fill: "rectangle.inset.filled"
        case .phone: "iphone"
        case .tablet: "ipad"
        case .mac: "macwindow"
        case .browser: "globe"
        }
    }

    /// The page's own size, in CSS pixels at 100%.
    var screen: CGSize {
        switch self {
        case .fill: .zero
        case .phone: CGSize(width: 393, height: 852)
        case .tablet: CGSize(width: 820, height: 1180)
        case .mac, .browser: CGSize(width: 1280, height: 800)
        }
    }

    /// The bezel around a phone or tablet's screen, or the title bar above a window's page.
    var bezel: CGFloat {
        switch self {
        case .phone: 13
        case .tablet: 18
        default: 0
        }
    }

    var bar: CGFloat {
        switch self {
        case .phone: 54
        case .tablet: 26
        case .mac: 30
        case .browser: 44
        case .fill: 0
        }
    }

    /// The whole device at 100%: screen, status or title bar, and bezel.
    var outer: CGSize {
        switch self {
        case .phone, .tablet: CGSize(width: screen.width + bezel * 2, height: screen.height + bar + bezel * 2)
        case .mac, .browser: CGSize(width: screen.width, height: screen.height + bar)
        case .fill: .zero
        }
    }

    /// The device a page asks for in `<meta name="platform-device" content="…">`, by the names an AI might use.
    static func hinted(in source: String) -> ArtifactDevice? {
        let head = source.prefix(4_000)
        guard let tag = head.range(of: #"<meta[^>]+name=["']platform-device["'][^>]*>"#, options: [.regularExpression, .caseInsensitive]),
              let content = head[tag].range(of: #"content=["']([^"']+)["']"#, options: [.regularExpression, .caseInsensitive])
        else { return nil }
        let value = head[content].dropFirst("content=".count).trimmingCharacters(in: CharacterSet(charactersIn: "\"' ")).lowercased()
        switch value {
        case "phone", "iphone", "mobile", "android", "ios": return .phone
        case "tablet", "ipad": return .tablet
        case "desktop", "mac", "macos", "window", "app", "windows", "pc": return .mac
        case "browser", "web", "website", "site": return .browser
        case "fill", "none", "full": return .fill
        default: return nil
        }
    }
}

/// A page shown in a device frame, scaled to fit the tab, like a simulator: a phone or iPad with its status bar,
/// or a Mac window or browser with its title bar. The page keeps its real size (393 CSS pixels wide on a phone) and
/// is zoomed to fit, so it lays out as it would on the device.
struct DevicePreview: View {
    let device: ArtifactDevice
    let html: String
    let title: String
    /// The colour at the top of the page, for the status bar to sit on; black until the page has loaded.
    @State private var top: NSColor?
    /// The device settles in when it first shows (and when you pick another one).
    @State private var arrived = DebugSnapshots.stillFrames
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geo in
            let outer = device.outer
            let scale = max(0.2, min(1, (geo.size.width - 48) / outer.width, (geo.size.height - 70) / outer.height))
            VStack(spacing: 12) {
                frame(scale)
                    .scaleEffect(arrived || reduceMotion ? 1 : 0.95)
                    .opacity(arrived ? 1 : 0)
                    .onAppear { withAnimation(.spring(response: 0.5, dampingFraction: 0.8)) { arrived = true } }
                Text("\(device.label) · \(Int(device.screen.width)) × \(Int(device.screen.height)) · \(Int((scale * 100).rounded()))%")
                    .font(.system(size: 10.5)).foregroundStyle(Palette.textFaint).monospacedDigit()
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .background(Palette.base)
    }

    @ViewBuilder private func frame(_ s: CGFloat) -> some View {
        switch device {
        case .phone, .tablet: handheld(s)
        case .mac, .browser: window(s)
        case .fill: EmptyView()
        }
    }

    private var screenColor: Color { top.map(Color.init(nsColor:)) ?? .black }

    /// Dark text on a light page, light text on a dark one.
    private var barInk: Color {
        guard let c = top?.usingColorSpace(.sRGB) else { return .white }
        let luminance = 0.2126 * c.redComponent + 0.7152 * c.greenComponent + 0.0722 * c.blueComponent
        return luminance > 0.6 ? .black : .white
    }

    private func page(_ s: CGFloat) -> some View {
        SandboxedPage(html: html, zoom: s) { color in top = color }
    }

    // MARK: Phone and iPad

    private func handheld(_ s: CGFloat) -> some View {
        let phone = device == .phone
        let outerRadius: CGFloat = phone ? 64 : 34
        let screenRadius: CGFloat = phone ? 51 : 18
        return ZStack {
            RoundedRectangle(cornerRadius: outerRadius * s, style: .continuous).fill(Color(hex: 0x12171C))
            RoundedRectangle(cornerRadius: outerRadius * s, style: .continuous)
                .strokeBorder(Color(hex: 0x2C3640), lineWidth: max(1, 2.5 * s))
            VStack(spacing: 0) {
                statusBar(s, phone: phone).frame(height: device.bar * s)
                page(s)
            }
            .frame(width: device.screen.width * s, height: (device.screen.height + device.bar) * s)
            .background(screenColor)
            .overlay(alignment: .bottom) {
                Capsule().fill(barInk.opacity(0.55)).frame(width: (phone ? 134 : 200) * s, height: max(2, 5 * s))
                    .padding(.bottom, 8 * s).allowsHitTesting(false)
            }
            .clipShape(RoundedRectangle(cornerRadius: screenRadius * s, style: .continuous))
        }
        .frame(width: device.outer.width * s, height: device.outer.height * s)
    }

    private func statusBar(_ s: CGFloat, phone: Bool) -> some View {
        HStack(spacing: 5 * s) {
            Text("9:41").font(.system(size: (phone ? 16 : 13) * s, weight: .semibold))
            Spacer(minLength: 0)
            Image(systemName: "cellularbars")
            Image(systemName: "wifi")
            Image(systemName: "battery.100").font(.system(size: (phone ? 17 : 14) * s))
        }
        .font(.system(size: (phone ? 13 : 11) * s, weight: .semibold))
        .foregroundStyle(barInk)
        .padding(.horizontal, (phone ? 34 : 22) * s)
        .padding(.top, (phone ? 6 : 0) * s)
        .overlay {
            if phone {
                Capsule().fill(.black).frame(width: 124 * s, height: 36 * s).padding(.top, 1 * s)
            }
        }
        .allowsHitTesting(false)
    }

    // MARK: Mac window and browser

    private func window(_ s: CGFloat) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8 * s) {
                HStack(spacing: 8 * s) {
                    ForEach(0..<3, id: \.self) { _ in Circle().fill(Color(hex: 0x3A4651)).frame(width: 12 * s, height: 12 * s) }
                }
                if device == .browser {
                    Image(systemName: "chevron.left").padding(.leading, 10 * s)
                    Image(systemName: "chevron.right").opacity(0.4)
                    HStack(spacing: 6 * s) {
                        Image(systemName: "globe")
                        Text(title).lineLimit(1)
                    }
                    .font(.system(size: 12 * s))
                    .padding(.horizontal, 10 * s)
                    .frame(maxWidth: 520 * s, minHeight: 26 * s)
                    .background(Color(hex: 0x151A1F), in: RoundedRectangle(cornerRadius: 7 * s, style: .continuous))
                    .frame(maxWidth: .infinity)
                    Spacer().frame(width: 60 * s)
                } else {
                    Spacer(minLength: 0)
                }
            }
            .font(.system(size: 13 * s, weight: .medium))
            .foregroundStyle(Palette.sage)
            .padding(.horizontal, 12 * s)
            .frame(height: device.bar * s)
            .frame(maxWidth: .infinity)
            .overlay {
                if device == .mac {
                    Text(title).font(.system(size: 13 * s, weight: .semibold)).foregroundStyle(Palette.textSoft).lineLimit(1)
                        .padding(.horizontal, 90 * s)
                }
            }
            .background(Color(hex: 0x1E262E))
            .overlay(alignment: .bottom) { Rectangle().fill(Color.black.opacity(0.6)).frame(height: 1) }
            page(s).background(screenColor)
        }
        .frame(width: device.outer.width * s, height: device.outer.height * s)
        .clipShape(RoundedRectangle(cornerRadius: 11 * s, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 11 * s, style: .continuous).strokeBorder(Color(hex: 0x2C3843), lineWidth: 1))
    }
}

/// Picks the device a page artifact is shown in.
struct DevicePicker: View {
    @Binding var device: ArtifactDevice

    var body: some View {
        Menu {
            ForEach(ArtifactDevice.allCases) { option in
                Button { device = option } label: {
                    Label(option.label + (option == device ? "  ✓" : ""), systemImage: option.icon)
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: device.icon).font(.system(size: 12))
                Image(systemName: "chevron.down").font(.system(size: 7.5, weight: .bold))
            }
            .foregroundStyle(device == .fill ? Palette.sage : Palette.accentBright)
            .frame(width: 38, height: 26).contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .help("Show it as: \(device.label)")
    }
}
