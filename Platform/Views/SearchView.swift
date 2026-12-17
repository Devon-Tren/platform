import SwiftUI
import PlatformKit

/// VS Code's search view (⇧⌘F): text across the repository's files, as you type, with match case, whole word and
/// regular expression toggles. Matches are grouped by file; a click opens the file at that line in the preview tab.
struct SearchSidebar: View {
    @Environment(AppModel.self) private var model
    @State private var collapsed: Set<String> = []
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SideBarHeader(title: "Search") {
                Button { model.runSearch() } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(IconButtonStyle(size: 24)).help("Search again")
                    .disabled(model.search.text.isEmpty)
                Button {
                    let paths = Set(model.searchResults?.hits.map(\.path) ?? [])
                    collapsed = collapsed == paths ? [] : paths
                } label: { Image(systemName: "rectangle.compress.vertical") }
                    .buttonStyle(IconButtonStyle(size: 24)).help("Collapse or expand all")
                    .disabled(model.searchResults?.hits.isEmpty ?? true)
            }
            field
            summary
            results
        }
        .onAppear { DispatchQueue.main.async { focused = true } }
        .onChange(of: model.searchFocusRequest) { _, _ in focused = true }
        // Searches as you type, once typing pauses, as VS Code does.
        .task(id: model.searchDraft) {
            guard model.searchDraft != model.search.text else { return }
            try? await Task.sleep(for: .milliseconds(260))
            guard !Task.isCancelled else { return }
            model.search.text = model.searchDraft
            collapsed = []
            model.runSearch()
        }
    }

    private var field: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").font(.system(size: 10.5)).foregroundStyle(Palette.textFaint)
            TextField("Search", text: Binding(get: { model.searchDraft }, set: { model.searchDraft = $0 }))
                .textFieldStyle(.plain).font(.system(size: 12)).foregroundStyle(Palette.text)
                .focused($focused)
                .onSubmit { model.search.text = model.searchDraft; model.runSearch() }
            toggle("Aa", on: model.search.matchCase, help: "Match case") { model.search.matchCase.toggle() }
            toggle("ab", on: model.search.wholeWord, help: "Whole word", underline: true) { model.search.wholeWord.toggle() }
            toggle(".*", on: model.search.regex, help: "Regular expression") { model.search.regex.toggle() }
        }
        .padding(.leading, 8).padding(.trailing, 3).frame(height: 28)
        .background(Palette.base, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous)
            .strokeBorder(focused ? Palette.accent.opacity(0.6) : Palette.edge, lineWidth: 1))
        .padding(.horizontal, 10).padding(.bottom, 8)
    }

    private func toggle(_ label: String, on: Bool, help: String, underline: Bool = false, _ flip: @escaping () -> Void) -> some View {
        Button {
            flip()
            model.runSearch()
        } label: {
            Text(label).font(.system(size: 10.5, weight: .semibold, design: .monospaced)).underline(underline)
                .foregroundStyle(on ? Palette.accentBright : Palette.textFaint)
                .frame(width: 22, height: 20)
                .background(on ? Palette.accentWash : .clear, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous).strokeBorder(on ? Palette.accent.opacity(0.5) : .clear, lineWidth: 1))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    @ViewBuilder private var summary: some View {
        Group {
            if model.searching {
                HStack(spacing: 7) { Spinner(size: 9); Text("Searching…") }
            } else if let found = model.searchResults {
                if let problem = found.problem {
                    Text(problem).foregroundStyle(Palette.fail).fixedSize(horizontal: false, vertical: true)
                } else if found.hits.isEmpty {
                    Text("No results. Check the spelling, or turn off whole word or match case.")
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    let files = Set(found.hits.map(\.path)).count
                    Text("\(found.hits.count)\(found.truncated ? "+" : "") result\(found.hits.count == 1 ? "" : "s") in \(files) file\(files == 1 ? "" : "s")"
                         + (found.truncated ? ". Only the first are shown: narrow the search to see the rest." : ""))
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else if model.search.text.isEmpty {
                Text("Searches the repository's files as you type. Files git ignores aren't searched.")
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.system(size: 11.5))
        .foregroundStyle(Palette.textFaint)
        .padding(.horizontal, 14).padding(.bottom, 6)
    }

    private var results: some View {
        let groups = Self.grouped(model.searchResults?.hits ?? [])
        let matcher = Matcher(model.searchResults?.query ?? model.search)
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(groups, id: \.path) { group in
                    FileGroupRow(path: group.path, count: group.hits.count, open: !collapsed.contains(group.path)) {
                        if collapsed.contains(group.path) { collapsed.remove(group.path) } else { collapsed.insert(group.path) }
                    }
                    if !collapsed.contains(group.path) {
                        // By path and line: line numbers alone repeat across files, and a lazy stack then skips rows.
                        ForEach(group.hits, id: \.self) { hit in
                            HitRow(hit: hit, matcher: matcher)
                        }
                    }
                }
            }
            .padding(.bottom, 10)
        }
        .scrollIndicators(.automatic)
    }

    static func grouped(_ hits: [FileSearchResults.Hit]) -> [(path: String, hits: [FileSearchResults.Hit])] {
        var order: [String] = []
        var byPath: [String: [FileSearchResults.Hit]] = [:]
        for hit in hits {
            if byPath[hit.path] == nil { order.append(hit.path) }
            byPath[hit.path, default: []].append(hit)
        }
        return order.map { ($0, byPath[$0] ?? []) }
    }
}

/// Finds the query in a result line, to highlight it the way git matched it.
struct Matcher {
    private let regex: NSRegularExpression?

    init(_ query: FileSearchQuery) {
        var pattern = query.regex ? query.text : NSRegularExpression.escapedPattern(for: query.text)
        if query.wholeWord { pattern = "\\b(?:" + pattern + ")\\b" }
        regex = query.text.isEmpty ? nil
            : try? NSRegularExpression(pattern: pattern, options: query.matchCase ? [] : [.caseInsensitive])
    }

    func ranges(in text: String) -> [Range<String.Index>] {
        guard let regex else { return [] }
        let whole = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: whole).compactMap { Range($0.range, in: text) }.filter { !$0.isEmpty }
    }
}

private struct FileGroupRow: View {
    let path: String
    let count: Int
    let open: Bool
    let toggle: () -> Void
    @State private var hovered = false

    var body: some View {
        let name = (path as NSString).lastPathComponent
        let folder = (path as NSString).deletingLastPathComponent
        Button(action: toggle) {
            HStack(spacing: 5) {
                Image(systemName: open ? "chevron.down" : "chevron.right").font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(Palette.lavenderGray).frame(width: 10)
                FileIcon(path: path, size: 11.5)
                Text(name).font(.system(size: 12.5)).foregroundStyle(Palette.text).lineLimit(1).layoutPriority(1)
                Text(folder).font(.system(size: 11)).foregroundStyle(Palette.textFaint).lineLimit(1).truncationMode(.head)
                Spacer(minLength: 4)
                Text("\(count)").font(.system(size: 10, weight: .semibold)).foregroundStyle(Palette.lavenderGray)
                    .padding(.horizontal, 5).frame(minWidth: 18, minHeight: 15)
                    .background(Palette.card, in: Capsule())
            }
            .padding(.leading, 8).padding(.trailing, 10).frame(height: 24)
            .background(hovered ? Palette.cardHover : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(path)
    }
}

private struct HitRow: View {
    @Environment(AppModel.self) private var model
    let hit: FileSearchResults.Hit
    let matcher: Matcher
    @State private var hovered = false

    var body: some View {
        let selected = model.activeTab == .file(hit.path) && model.fileSelection[hit.path] == hit.line...hit.line
        Button { open(pinned: false) } label: {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(preview).font(.system(size: 12, design: .monospaced)).lineLimit(1)
                Spacer(minLength: 0)
                Text("\(hit.line)").font(.system(size: 10.5, design: .monospaced)).foregroundStyle(Palette.textFaint)
                    .opacity(hovered || selected ? 1 : 0)
            }
            .padding(.leading, 34).padding(.trailing, 10).frame(height: 22)
            .background(selected ? Palette.accentWash : hovered ? Palette.cardHover : .clear)
            .overlay(alignment: .leading) {
                if selected { Rectangle().fill(Palette.accent).frame(width: 2) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .simultaneousGesture(TapGesture(count: 2).onEnded { open(pinned: true) })
        .help("\(hit.path):\(hit.line)")
    }

    /// Opens the file at the line: in the preview tab on a click, kept on a double-click, as in VS Code.
    private func open(pinned: Bool) {
        model.openFile(hit.path, pinned: pinned, lines: hit.line...hit.line)
        model.goToLine(hit.line)
    }

    /// The line with its indent trimmed and the matches highlighted, starting a little before the first match when
    /// it sits far along the line.
    private var preview: AttributedString {
        var text = hit.text.drop { $0 == " " }.description
        var ranges = matcher.ranges(in: text)
        if let first = ranges.first, text.distance(from: text.startIndex, to: first.lowerBound) > 28 {
            let start = text.index(first.lowerBound, offsetBy: -16)
            text = "…" + text[start...]
            ranges = matcher.ranges(in: text)
        }
        var out = AttributedString()
        var at = text.startIndex
        func piece(_ s: Substring, hit: Bool) {
            guard !s.isEmpty else { return }
            var part = AttributedString(String(s))
            part.foregroundColor = hit ? Palette.accentBright : Palette.textSoft
            if hit { part.backgroundColor = Palette.accent.opacity(0.22) }
            out += part
        }
        for range in ranges where range.lowerBound >= at {
            piece(text[at..<range.lowerBound], hit: false)
            piece(text[range], hit: true)
            at = range.upperBound
        }
        piece(text[at...], hit: false)
        return out
    }
}
