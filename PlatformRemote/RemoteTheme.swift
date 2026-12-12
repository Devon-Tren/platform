import SwiftUI

/// The Mac app's look on the phone: black surfaces, lavender for structure and the main action, lavender-gray
/// small text. No gradients, no gold.
enum Tone {
    static let base = Color(hex: 0x050507)
    static let raised = Color(hex: 0x0E0D12)
    static let card = Color(hex: 0x111016)
    static let edge = Color(hex: 0xB9A5FF, opacity: 0.17)
    static let hairline = Color(hex: 0xB9A5FF, opacity: 0.08)
    static let accent = Color(hex: 0xB9A5FF)
    static let accentBright = Color(hex: 0xDCD0FF)
    static let accentWash = Color(hex: 0xB9A5FF, opacity: 0.11)
    static let onAccent = Color(hex: 0x1A1430)
    static let lavenderGray = Color(hex: 0xA59FC2)
    static let text = Color(hex: 0xECE9F6)
    static let textSoft = Color(hex: 0xCAC5DC)
    static let textMuted = Color(hex: 0x9791B0)
    static let textFaint = Color(hex: 0x7A7492)
    static let pass = Color(hex: 0x6CC79A)
    static let fail = Color(hex: 0xEE6E7E)
    static let warn = Color(hex: 0xE59ACB)
}

extension Color {
    init(hex: UInt32, opacity: Double = 1) {
        self.init(.sRGB, red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255, opacity: opacity)
    }
}

extension View {
    /// A black card with a faint lavender edge.
    func card(tint: Color? = nil) -> some View {
        padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Tone.card, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(tint?.opacity(0.55) ?? Tone.edge, lineWidth: 1))
    }

    func sectionLabel() -> some View {
        font(.system(size: 11.5, weight: .semibold)).tracking(0.8).textCase(.uppercase).foregroundStyle(Tone.textFaint)
    }
}

/// Black with a lavender outline: the main action.
struct PrimaryButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 15, weight: .semibold)).foregroundStyle(Tone.accentBright)
            .padding(.horizontal, 16).padding(.vertical, 10)
            .background(configuration.isPressed ? Tone.accentWash : Tone.raised, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Tone.accent.opacity(0.8), lineWidth: 1))
    }
}

/// Black with a lavender-gray outline (red text for something destructive).
struct SecondaryButton: ButtonStyle {
    var destructive = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 15, weight: .medium)).foregroundStyle(destructive ? Tone.fail : Tone.textSoft)
            .padding(.horizontal, 14).padding(.vertical, 10)
            .background(configuration.isPressed ? Tone.accentWash : Tone.raised, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Tone.lavenderGray.opacity(0.45), lineWidth: 1))
    }
}

extension ButtonStyle where Self == PrimaryButton { static var primary: PrimaryButton { PrimaryButton() } }
extension ButtonStyle where Self == SecondaryButton {
    static var secondary: SecondaryButton { SecondaryButton() }
    static var destructive: SecondaryButton { SecondaryButton(destructive: true) }
}
