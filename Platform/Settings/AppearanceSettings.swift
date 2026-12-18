import AppKit
import SwiftUI

/// Settings › Appearance: pick a scheme, or three colours of your own (base, structure, accent) and how much contrast.
/// Everything else (every surface, line, label and the Dock icon) is worked out from them, and the whole app repaints
/// as you change them. Saved as you go.
struct AppearanceSettings: View {
    @State private var store = ThemeStore.shared
    @State private var icon: NSImage?

    var body: some View {
        SettingsPage {
            VStack(alignment: .leading, spacing: 4) {
                Text("Colours").font(.system(size: 15, weight: .semibold)).foregroundStyle(Palette.text)
                Text("Pick a scheme, or your own three colours. The rest of the app, and its Dock icon, follow them.")
                    .font(.system(size: 12)).foregroundStyle(Palette.textMuted)
            }

            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 3), spacing: 12) {
                ForEach(ThemePreset.all) { preset in
                    SchemeBlock(name: preset.name, choice: preset.choice, selected: store.choice == preset.choice) {
                        withAnimation(.easeInOut(duration: 0.35)) { store.apply(preset.choice.with(contrast: store.choice.contrast)) }
                    }
                }
                if store.presetID == nil, !ThemePreset.all.contains(where: { $0.choice.sameColours(store.choice) }) {
                    SchemeBlock(name: "Your colours", choice: store.choice, selected: true) {}
                }
            }

            HStack(alignment: .top, spacing: 22) {
                VStack(alignment: .leading, spacing: 14) {
                    ColourRow(title: "Base", note: "The islands everything sits on. Kept dark.",
                              colour: binding(\.base))
                    ColourRow(title: "Structure", note: "Edges, the selected row and tab.",
                              colour: binding(\.structure))
                    ColourRow(title: "Accent", note: "Focus, the main button and what's working.",
                              colour: binding(\.accent))
                    VStack(alignment: .leading, spacing: 7) {
                        Text("Contrast").sectionLabel()
                        Segmented(options: ThemeChoice.Contrast.allCases, title: \.title,
                                  selection: Binding(get: { store.choice.contrast },
                                                     set: { c in withAnimation(.easeInOut(duration: 0.25)) { store.apply(store.choice.with(contrast: c)) } }))
                        Text("Small text stays readable on every surface: at least 4.5:1, more on High.")
                            .font(.system(size: 11)).foregroundStyle(Palette.textFaint)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                VStack(spacing: 10) {
                    ZStack {
                        if let icon {
                            Image(nsImage: icon).resizable().interpolation(.high).frame(width: 112, height: 112)
                                .transition(.opacity)
                        } else {
                            RoundedRectangle(cornerRadius: 24, style: .continuous).fill(Palette.card).frame(width: 90, height: 90)
                        }
                    }
                    .frame(width: 120, height: 120)
                    .animation(.easeInOut(duration: 0.3), value: icon?.hash)
                    Text("Dock icon").font(.system(size: 11.5, weight: .medium)).foregroundStyle(Palette.textSoft)
                    Text("In the Dock, open or closed").font(.system(size: 10.5)).foregroundStyle(Palette.textFaint)
                }
                .frame(width: 160)
                .padding(.vertical, 14)
                .background(Palette.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Palette.sage.opacity(0.1), lineWidth: 1))
            }

            HStack {
                Text("Status colours (passed, waiting, failed) stay the same in every scheme, so they always mean the same thing.")
                    .font(.system(size: 11)).foregroundStyle(Palette.textFaint)
                Spacer(minLength: 12)
                Button("Reset to Spruce and Sea Grass") { withAnimation(.easeInOut(duration: 0.35)) { store.reset() } }
                    .buttonStyle(.secondary)
                    .disabled(store.choice == ThemePreset.standard.choice)
            }
        }
        .task(id: store.choice) {
            // The icon preview follows the picks once they settle.
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            icon = await AppIconPainter.preview(store.choice)
        }
    }

    private func binding(_ key: WritableKeyPath<ThemeChoice, ThemeRGB>) -> Binding<Color> {
        Binding(get: { store.choice[keyPath: key].color },
                set: { colour in
                    var next = store.choice
                    next[keyPath: key] = ThemeRGB(colour)
                    store.apply(next)
                })
    }
}

extension ThemeChoice {
    func with(contrast: Contrast) -> ThemeChoice {
        var copy = self
        copy.contrast = contrast
        return copy
    }

    func sameColours(_ other: ThemeChoice) -> Bool { base == other.base && structure == other.structure && accent == other.accent }
}

/// A scheme as a tiny window: the desk, a side island with its selected row, the main island with a card and the
/// main button.
private struct SchemeBlock: View {
    let name: String
    let choice: ThemeChoice
    let selected: Bool
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        let p = ThemePalette(choice)
        Button(action: action) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 4) {
                    VStack(spacing: 4) {
                        ForEach(0..<3, id: \.self) { i in
                            RoundedRectangle(cornerRadius: 2).fill(i == 0 ? p.selection : p.sage.opacity(0.25)).frame(width: 9, height: 9)
                        }
                        Spacer()
                    }
                    .padding(.top, 6).frame(width: 14)
                    VStack(alignment: .leading, spacing: 4) {
                        RoundedRectangle(cornerRadius: 2).fill(p.selection).frame(height: 7)
                        ForEach(0..<3, id: \.self) { _ in RoundedRectangle(cornerRadius: 2).fill(p.textMuted.opacity(0.35)).frame(height: 4) }
                        Spacer()
                    }
                    .padding(6).frame(width: 40).frame(maxHeight: .infinity)
                    .background(p.base, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                    VStack(alignment: .leading, spacing: 5) {
                        RoundedRectangle(cornerRadius: 2).fill(p.text.opacity(0.8)).frame(width: 40, height: 5)
                        VStack(alignment: .leading, spacing: 3) {
                            RoundedRectangle(cornerRadius: 1.5).fill(p.textSoft.opacity(0.5)).frame(height: 3.5)
                            RoundedRectangle(cornerRadius: 1.5).fill(p.textSoft.opacity(0.5)).frame(width: 34, height: 3.5)
                        }
                        .padding(5)
                        .background(p.card, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous).strokeBorder(p.structure.opacity(0.6), lineWidth: 0.8))
                        Spacer()
                        HStack { Spacer(); Capsule().fill(p.accent).frame(width: 24, height: 7) }
                    }
                    .padding(6).frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(p.base, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                }
                .padding(4)
                .frame(height: 72)
                .background(p.chrome, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                HStack(spacing: 6) {
                    Text(name).font(.system(size: 11.5, weight: selected ? .semibold : .medium))
                        .foregroundStyle(selected ? Palette.text : Palette.textSoft).lineLimit(1)
                    Spacer(minLength: 0)
                    if selected {
                        DrawnCheck(color: Palette.accent, size: 9, lineWidth: 1.7).transition(.tickIn)
                    }
                }
                .padding(.horizontal, 2)
            }
            .padding(8)
            .background(hovered ? Palette.cardHover : Palette.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(selected ? Palette.accent.opacity(0.8) : Palette.sage.opacity(hovered ? 0.25 : 0.1), lineWidth: selected ? 1.5 : 1))
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .animation(.easeOut(duration: 0.12), value: hovered)
        .accessibilityLabel(name)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// One of the three picks: the colour wheel (macOS's colour panel), its hex, and what it colours.
private struct ColourRow: View {
    let title: String
    let note: String
    @Binding var colour: Color
    @State private var hex = ""
    @FocusState private var editing: Bool

    var body: some View {
        HStack(spacing: 12) {
            ColorPicker(title, selection: $colour, supportsOpacity: false)
                .labelsHidden()
                .frame(width: 44, height: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Palette.text)
                Text(note).font(.system(size: 11)).foregroundStyle(Palette.textFaint).lineLimit(2)
            }
            Spacer(minLength: 8)
            TextField("#RRGGBB", text: $hex)
                .focused($editing)
                .font(.system(size: 11.5, design: .monospaced))
                .inputField()
                .frame(width: 92)
                .onSubmit(commit)
                .onChange(of: editing) { _, now in if !now { commit() } }
        }
        .onChange(of: ThemeRGB(colour).hex, initial: true) { _, new in if !editing { hex = new } }
    }

    private func commit() {
        let digits = hex.trimmingCharacters(in: CharacterSet(charactersIn: "# ")).uppercased()
        guard digits.count == 6, let value = UInt32(digits, radix: 16) else { hex = ThemeRGB(colour).hex; return }
        colour = ThemeRGB(hex: value).color
    }
}

/// A row of options drawn by the app (the system's segmented control follows the user's accent colour).
struct Segmented<Value: Hashable>: View {
    let options: [Value]
    let title: (Value) -> String
    @Binding var selection: Value
    @Namespace private var space

    init(options: [Value], title: KeyPath<Value, String>, selection: Binding<Value>) {
        self.options = options
        self.title = { $0[keyPath: title] }
        _selection = selection
    }

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.self) { option in
                let on = option == selection
                Button { withAnimation(.spring(response: 0.3, dampingFraction: 0.82)) { selection = option } } label: {
                    Text(title(option)).font(.system(size: 12, weight: on ? .semibold : .medium))
                        .foregroundStyle(on ? Palette.text : Palette.textMuted)
                        .padding(.horizontal, 14).frame(height: 26)
                        .background {
                            if on {
                                RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Palette.selection)
                                    .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Palette.structure.opacity(0.7), lineWidth: 1))
                                    .matchedGeometryEffect(id: "on", in: space)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(Palette.well, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .fixedSize()
    }
}
