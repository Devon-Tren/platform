import AppKit
import Observation
import SwiftUI

/// A colour as three sRGB channels from 0 to 1, saved with the theme.
struct ThemeRGB: Codable, Hashable, Sendable {
    var r: Double
    var g: Double
    var b: Double

    init(r: Double, g: Double, b: Double) { self.r = r; self.g = g; self.b = b }
    init(hex: UInt32) {
        r = Double((hex >> 16) & 0xFF) / 255
        g = Double((hex >> 8) & 0xFF) / 255
        b = Double(hex & 0xFF) / 255
    }
    init(_ color: Color) {
        let ns = NSColor(color).usingColorSpace(.sRGB) ?? .black
        r = Double(ns.redComponent); g = Double(ns.greenComponent); b = Double(ns.blueComponent)
    }

    var color: Color { Color(.sRGB, red: r, green: g, blue: b) }
    var nsColor: NSColor { NSColor(srgbRed: r, green: g, blue: b, alpha: 1) }
    var hex: String {
        String(format: "#%02X%02X%02X", Int((r * 255).rounded()), Int((g * 255).rounded()), Int((b * 255).rounded()))
    }

    /// WCAG relative luminance.
    var luminance: Double {
        func lin(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        return 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b)
    }

    func contrast(with other: ThemeRGB) -> Double {
        let a = luminance, b = other.luminance
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }
}

/// A colour in OKLCH: perceptual lightness (0…1), chroma and hue in degrees. Lightness steps look even whatever the hue,
/// which is what lets three picked colours become a whole palette.
struct OKLCH: Sendable {
    var l: Double
    var c: Double
    var h: Double

    init(l: Double, c: Double, h: Double) { self.l = l; self.c = c; self.h = h }

    init(_ rgb: ThemeRGB) {
        func lin(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        let r = lin(rgb.r), g = lin(rgb.g), b = lin(rgb.b)
        let l_ = cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b)
        let m_ = cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b)
        let s_ = cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b)
        let L = 0.2104542553 * l_ + 0.7936177850 * m_ - 0.0040720468 * s_
        let A = 1.9779984951 * l_ - 2.4285922050 * m_ + 0.4505937099 * s_
        let B = 0.0259040371 * l_ + 0.7827717662 * m_ - 0.8086757660 * s_
        l = L
        c = (A * A + B * B).squareRoot()
        h = (atan2(B, A) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360)
    }

    /// Back to sRGB, lowering chroma until the colour fits.
    var rgb: ThemeRGB {
        var chroma = c
        for _ in 0..<24 {
            if let fit = Self.convert(l: l, c: chroma, h: h) { return fit }
            chroma *= 0.88
        }
        return Self.convert(l: l, c: 0, h: h) ?? ThemeRGB(r: l, g: l, b: l)
    }

    private static func convert(l: Double, c: Double, h: Double) -> ThemeRGB? {
        let A = c * cos(h * .pi / 180), B = c * sin(h * .pi / 180)
        let l_ = l + 0.3963377774 * A + 0.2158037573 * B
        let m_ = l - 0.1055613458 * A - 0.0638541728 * B
        let s_ = l - 0.0894841775 * A - 1.2914855480 * B
        let L = l_ * l_ * l_, M = m_ * m_ * m_, S = s_ * s_ * s_
        let r = 4.0767416621 * L - 3.3077115913 * M + 0.2309699292 * S
        let g = -1.2684380046 * L + 2.6097574011 * M - 0.3413193965 * S
        let b = -0.0041960863 * L - 0.7034186147 * M + 1.7076147010 * S
        func gamma(_ x: Double) -> Double { x <= 0.0031308 ? 12.92 * x : 1.055 * pow(x, 1 / 2.4) - 0.055 }
        let out = [gamma(r), gamma(g), gamma(b)]
        guard out.allSatisfy({ $0 >= -0.002 && $0 <= 1.002 }) else { return nil }
        return ThemeRGB(r: min(1, max(0, out[0])), g: min(1, max(0, out[1])), b: min(1, max(0, out[2])))
    }

    func with(l: Double? = nil, c: Double? = nil) -> OKLCH { OKLCH(l: l ?? self.l, c: c ?? self.c, h: h) }
}

/// What the user picks in Settings › Appearance: three colours and how much contrast. Everything else is worked out.
struct ThemeChoice: Codable, Hashable, Sendable {
    enum Contrast: String, Codable, CaseIterable, Sendable {
        case soft, standard, high
        var title: String {
            switch self {
            case .soft: "Soft"
            case .standard: "Standard"
            case .high: "High"
            }
        }
    }

    /// The surfaces: the islands the work sits on. Kept dark: lighter picks are deepened.
    var base: ThemeRGB
    /// Lines and selection: the edges of cards, the selected row.
    var structure: ThemeRGB
    /// Focus, the main button, what's working: used sparingly.
    var accent: ThemeRGB
    var contrast: Contrast = .standard
}

struct ThemePreset: Identifiable, Sendable {
    let id: String
    let name: String
    let choice: ThemeChoice

    static let all: [ThemePreset] = [
        ThemePreset(id: "spruce", name: "Spruce and sea grass",
                    choice: ThemeChoice(base: ThemeRGB(hex: 0x1E262E), structure: ThemeRGB(hex: 0x4C7A72), accent: ThemeRGB(hex: 0x62CBC4))),
        ThemePreset(id: "harbor", name: "Harbor",
                    choice: ThemeChoice(base: ThemeRGB(hex: 0x1B2230), structure: ThemeRGB(hex: 0x4A5F86), accent: ThemeRGB(hex: 0x8DB8F5))),
        ThemePreset(id: "lavender", name: "Midnight lavender",
                    choice: ThemeChoice(base: ThemeRGB(hex: 0x14121A), structure: ThemeRGB(hex: 0x4E4470), accent: ThemeRGB(hex: 0xB9A5FF))),
        ThemePreset(id: "rose", name: "Plum and rose",
                    choice: ThemeChoice(base: ThemeRGB(hex: 0x221C25), structure: ThemeRGB(hex: 0x6C4C66), accent: ThemeRGB(hex: 0xEBA9C8))),
        ThemePreset(id: "graphite", name: "Graphite and mint",
                    choice: ThemeChoice(base: ThemeRGB(hex: 0x1C1E20), structure: ThemeRGB(hex: 0x4B5055), accent: ThemeRGB(hex: 0x8EDDB0))),
    ]
    static let standard = all[0]
}

/// Every colour the app draws with, worked out from a `ThemeChoice`.
struct ThemePalette {
    var chrome, base, raised, card, well, cardHover: Color
    var hairline, edge, structure, selection: Color
    var sage, accent, accentBright, accentDeep, accentWash, onAccent: Color
    var text, textSoft, textMuted, textFaint: Color
    var chromeNS: NSColor
    /// The picked colours as worked out, for the icon and Settings' contrast notes.
    var accentRGB, baseRGB, cardRGB, textFaintRGB: ThemeRGB

    init(_ choice: ThemeChoice) {
        let b = OKLCH(choice.base)
        let s = OKLCH(choice.structure)
        let a = OKLCH(choice.accent)
        // Platform stays dark: the islands sit between these lightnesses whatever is picked.
        let islandL = min(0.36, max(0.17, b.l))
        let tint = min(b.c, 0.045)
        func surface(_ dl: Double, _ cScale: Double = 1) -> ThemeRGB { OKLCH(l: islandL + dl, c: tint * cScale, h: b.h).rgb }

        let chromeRGB = surface(-0.045, 0.9)
        let baseRGB = surface(0)
        let cardRGB = surface(0.04)
        chrome = chromeRGB.color
        base = baseRGB.color
        raised = baseRGB.color
        well = surface(-0.02).color
        card = cardRGB.color
        cardHover = surface(0.07).color
        chromeNS = chromeRGB.nsColor

        let structureL = min(0.66, max(0.42, s.l))
        let structureRGB = OKLCH(l: structureL, c: min(s.c, 0.12), h: s.h).rgb
        structure = structureRGB.color
        selection = OKLCH(l: islandL + 0.075, c: min(0.06, (tint + min(s.c, 0.12)) * 0.5), h: s.h).rgb.color
        edge = structureRGB.color.opacity(0.45)

        let accentL = min(0.9, max(0.66, a.l))
        let accentLCH = OKLCH(l: accentL, c: a.c, h: a.h)
        let accentRGB = accentLCH.rgb
        accent = accentRGB.color
        accentBright = accentLCH.with(l: min(0.95, accentL + 0.1), c: a.c * 0.75).rgb.color
        accentDeep = accentLCH.with(l: max(0.45, accentL - 0.13)).rgb.color
        accentWash = accentRGB.color.opacity(0.12)
        onAccent = OKLCH(l: 0.25, c: min(a.c, 0.05), h: a.h).rgb.color

        // Text: a little of the base's hue, and each step dark enough to be calm but still readable on a card.
        let steps: (text: Double, soft: Double, sage: Double, muted: Double, faint: Double) = switch choice.contrast {
        case .soft: (0.91, 0.84, 0.74, 0.7, 0.66)
        case .standard: (0.95, 0.88, 0.78, 0.74, 0.69)
        case .high: (0.985, 0.93, 0.86, 0.82, 0.77)
        }
        let minimum: (sage: Double, muted: Double, faint: Double) = switch choice.contrast {
        case .soft: (5, 4.6, 4.5)
        case .standard: (5.6, 5, 4.6)
        case .high: (7, 6.2, 5.2)
        }
        func ink(_ l: Double, _ c: Double, atLeast ratio: Double = 0) -> ThemeRGB {
            var lch = OKLCH(l: l, c: c, h: b.h)
            while lch.rgb.contrast(with: cardRGB) < ratio, lch.l < 0.98 { lch.l += 0.01 }
            return lch.rgb
        }
        text = ink(steps.text, 0.008).color
        textSoft = ink(steps.soft, 0.012).color
        sage = ink(steps.sage, 0.02, atLeast: minimum.sage).color
        textMuted = ink(steps.muted, 0.018, atLeast: minimum.muted).color
        let faint = ink(steps.faint, 0.016, atLeast: minimum.faint)
        textFaint = faint.color

        hairline = ink(steps.text, 0.008).color.opacity(0.07)
        self.accentRGB = accentRGB
        self.baseRGB = baseRGB
        self.cardRGB = cardRGB
        self.textFaintRGB = faint
    }
}

/// The live theme. Views read their colours through `Palette`, which reads this, so changing it in Settings repaints
/// every window at once (Observation tracks the reads).
@MainActor @Observable
final class ThemeStore {
    static let shared = ThemeStore()

    private(set) var choice: ThemeChoice
    private(set) var palette: ThemePalette

    private init() {
        let saved = UserDefaults.standard.data(forKey: "theme").flatMap { try? JSONDecoder().decode(ThemeChoice.self, from: $0) }
        // Screenshots always use the standard look unless they ask for another.
        let snapshot = ProcessInfo.processInfo.environment["PLATFORM_SNAPSHOT_DIR"] != nil
        let presetID = ProcessInfo.processInfo.environment["PLATFORM_THEME"]
        let start = presetID.flatMap { id in ThemePreset.all.first { $0.id == id }?.choice }
            ?? (snapshot ? ThemePreset.standard.choice : saved ?? ThemePreset.standard.choice)
        choice = start
        palette = ThemePalette(start)
    }

    var presetID: String? { ThemePreset.all.first { $0.choice == choice }?.id }

    func apply(_ next: ThemeChoice) {
        guard next != choice else { return }
        choice = next
        palette = ThemePalette(next)
        // Screenshots try schemes without keeping them.
        if !DebugSnapshots.isSnapshotting, let data = try? JSONEncoder().encode(next) { UserDefaults.standard.set(data, forKey: "theme") }
        for window in NSApp.windows where window.styleMask.contains(.fullSizeContentView) {
            window.backgroundColor = palette.chromeNS
        }
        AppIconPainter.apply(next)
    }

    /// At launch: the Dock icon in the saved colours, the standard ones too (the Dock may remember an older icon).
    func paintIconAtLaunch() {
        AppIconPainter.apply(choice, delay: .zero)
    }

    func reset() { apply(ThemePreset.standard.choice) }
}

/// Paints the Dock icon in the theme's colours: the shipped icon (sea grass glass on a slate tile) with its glass
/// turned to the accent's hue and its tile to the base's, as `scripts/recolor-icon.swift` made it. While Platform runs
/// it is the app's Dock icon; while Platform is closed and kept in the Dock, its Dock tile plug-in
/// (`PlatformDockTile`) shows the same picture. The app's bundle is never changed (that would break its signature), so
/// Finder and Launchpad show the shipped icon.
@MainActor
enum AppIconPainter {
    private static var pending: Task<Void, Never>?

    /// Repaints after the picks settle (a colour wheel sends a stream of changes while it's dragged), and leaves the
    /// picture for the Dock tile plug-in, which shows it while Platform is closed.
    static func apply(_ choice: ThemeChoice, delay: Duration = .milliseconds(250)) {
        pending?.cancel()
        pending = Task { @MainActor in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let icon = await painted(choice, priority: .utility), !Task.isCancelled else { return }
            // Always set, the standard colours too: left to itself the Dock shows the icon it remembers for the app,
            // which can be one from an older install.
            NSApp.applicationIconImage = NSImage(cgImage: icon, size: NSSize(width: 512, height: 512))
            guard !DebugSnapshots.isSnapshotting, let hostID = Bundle.main.bundleIdentifier else { return }
            let saved = await Task.detached(priority: .utility) { save(icon, hostID: hostID) }.value
            if saved {
                DistributedNotificationCenter.default().postNotificationName(DockIcon.changed(hostID: hostID), object: nil,
                                                                             userInfo: nil, deliverImmediately: true)
            }
        }
    }

    /// What the Dock would show for these picks, for Settings' preview.
    static func preview(_ choice: ThemeChoice) async -> NSImage? {
        await painted(choice, priority: .userInitiated).map { NSImage(cgImage: $0, size: NSSize(width: 512, height: 512)) }
    }

    /// The shipped icon (sea grass glass on a slate tile) in these colours.
    private static func painted(_ choice: ThemeChoice, priority: TaskPriority) async -> CGImage? {
        guard let icon = bundleIcon() else { return nil }
        let standard = ThemePreset.standard.choice
        if standard.accent == choice.accent && standard.base == choice.base { return icon }
        let accent = ThemePalette(choice).accentRGB
        let base = ThemePalette(choice).baseRGB
        return await Task.detached(priority: priority) {
            IconTint.recolor(icon, accent: accent, base: base, from: standard.accent, fromBase: ThemePalette(standard).baseRGB)
        }.value
    }

    /// The icon in the app's bundle at 512 px, read from the bundle itself: Finder and the Dock may hand back one
    /// they remember from an older install (Platform's icon was lavender before).
    private static func bundleIcon() -> CGImage? {
        let image = Bundle.main.url(forResource: "AppIcon", withExtension: "icns").flatMap(NSImage.init(contentsOf:))
            ?? NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath)
        var rect = CGRect(x: 0, y: 0, width: 512, height: 512)
        return image.cgImage(forProposedRect: &rect, context: nil, hints: [.ctm: AffineTransform.identity])
    }

    /// Writes the picture where the Dock tile plug-in reads it (`DockIcon`).
    nonisolated private static func save(_ icon: CGImage, hostID: String) -> Bool {
        let url = DockIcon.url(hostID: hostID)
        guard let data = NSBitmapImageRep(cgImage: icon).representation(using: .png, properties: [:]) else { return false }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }
}

/// The colour turn itself, in OKLab: colourful pixels turn from `from`'s hue to the accent's, near-grey ones to the
/// base's, and lightness stays, so the glass keeps its highlights and shadows.
enum IconTint {
    /// `from` and `fromBase`: the accent and base the image is drawn in (the glass's hue and the tile's).
    static func recolor(_ image: CGImage, accent: ThemeRGB, base: ThemeRGB, from: ThemeRGB, fromBase: ThemeRGB) -> CGImage? {
        let w = image.width, h = image.height
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = context.data else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let pixels = data.bindMemory(to: UInt8.self, capacity: w * h * 4)

        func hue(_ c: ThemeRGB) -> (angle: Double, chroma: Double) {
            let lch = OKLCH(c)
            return (lch.h * .pi / 180, lch.c)
        }
        func wrap(_ x: Double) -> Double { atan2(sin(x), cos(x)) }
        let source = hue(from), target = hue(accent), tile = hue(base), sourceTile = hue(fromBase)
        let turn = wrap(target.angle - source.angle)
        let tileTurn = wrap(tile.angle - sourceTile.angle)
        let chromaScale = min(1.5, max(0.3, target.chroma / max(source.chroma, 0.01)))
        // sRGB to linear, by byte.
        let decode = (0..<256).map { i -> Double in
            let c = Double(i) / 255
            return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        func encode(_ x: Double) -> Double { x <= 0.0031308 ? 12.92 * x : 1.055 * pow(x, 1 / 2.4) - 0.055 }

        for i in stride(from: 0, to: w * h * 4, by: 4) {
            let a8 = pixels[i + 3]
            guard a8 > 0 else { continue }
            let alpha = Double(a8) / 255
            func channel(_ v: UInt8) -> Double { decode[Int(min(255, (Double(v) / alpha).rounded()))] }
            let r = channel(pixels[i]), g = channel(pixels[i + 1]), b = channel(pixels[i + 2])
            let l_ = cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b)
            let m_ = cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b)
            let s_ = cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b)
            let L = 0.2104542553 * l_ + 0.7936177850 * m_ - 0.0040720468 * s_
            let A = 1.9779984951 * l_ - 2.4285922050 * m_ + 0.4505937099 * s_
            let B = 0.0259040371 * l_ + 0.7827717662 * m_ - 0.8086757660 * s_
            let c = (A * A + B * B).squareRoot()
            let x = max(0, min(1, (c - 0.02) / 0.05))
            let glass = x * x * (3 - 2 * x)
            let angle = tileTurn + wrap(turn - tileTurn) * glass
            let scale = glass * chromaScale + (1 - glass) * min(1, tile.chroma / max(c, 0.001))
            var na = (A * cos(angle) - B * sin(angle)) * scale
            var nb = (A * sin(angle) + B * cos(angle)) * scale
            var out = (0.0, 0.0, 0.0)
            for _ in 0..<12 {
                let l = L + 0.3963377774 * na + 0.2158037573 * nb
                let m = L - 0.1055613458 * na - 0.0638541728 * nb
                let s = L - 0.0894841775 * na - 1.2914855480 * nb
                let (l3, m3, s3) = (l * l * l, m * m * m, s * s * s)
                out = (4.0767416621 * l3 - 3.3077115913 * m3 + 0.2309699292 * s3,
                       -1.2684380046 * l3 + 2.6097574011 * m3 - 0.3413193965 * s3,
                       -0.0041960863 * l3 - 0.7034186147 * m3 + 1.7076147010 * s3)
                if out.0 >= -0.001, out.0 <= 1.001, out.1 >= -0.001, out.1 <= 1.001, out.2 >= -0.001, out.2 <= 1.001 { break }
                na *= 0.88; nb *= 0.88
            }
            func byte(_ v: Double) -> UInt8 { UInt8(max(0, min(255, (encode(max(0, min(1, v))) * alpha * 255).rounded()))) }
            pixels[i] = byte(out.0); pixels[i + 1] = byte(out.1); pixels[i + 2] = byte(out.2)
        }
        return context.makeImage()
    }
}
