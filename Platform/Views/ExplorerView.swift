import AppKit
import SwiftUI
import PlatformKit

/// The repository's files as a tree, folders first, as git sees them (ignored files left out).
struct FileTree {
    struct Node: Hashable {
        let name: String
        let path: String
        let isFolder: Bool
    }

    /// Each folder's children, by the folder's path ("" for the root).
    private(set) var children: [String: [Node]] = [:]

    init(paths: [String] = []) {
        var folders: [String: Set<String>] = [:]
        var files: [String: [String]] = [:]
        for path in paths {
            let parts = path.split(separator: "/").map(String.init)
            var parent = ""
            for (i, part) in parts.enumerated() {
                let current = parent.isEmpty ? part : parent + "/" + part
                if i == parts.count - 1 {
                    files[parent, default: []].append(current)
                } else {
                    folders[parent, default: []].insert(current)
                }
                parent = current
            }
        }
        let order = { (a: Node, b: Node) in a.name.localizedStandardCompare(b.name) == .orderedAscending }
        for key in Set(folders.keys).union(files.keys) {
            let subfolders = (folders[key] ?? []).map { Node(name: ($0 as NSString).lastPathComponent, path: $0, isFolder: true) }.sorted(by: order)
            let leaves = (files[key] ?? []).map { Node(name: ($0 as NSString).lastPathComponent, path: $0, isFolder: false) }.sorted(by: order)
            children[key] = subfolders + leaves
        }
    }

    /// The rows on screen: every node whose folders are all open, with its depth.
    func visible(expanded: Set<String>) -> [(node: Node, depth: Int)] {
        var out: [(Node, Int)] = []
        func walk(_ folder: String, _ depth: Int) {
            for node in children[folder] ?? [] {
                out.append((node, depth))
                if node.isFolder, expanded.contains(node.path) { walk(node.path, depth + 1) }
            }
        }
        walk("", 0)
        return out
    }
}

/// VS Code's Explorer: the repository's files with git's marks (modified, added, deleted), each opening in a tab.
struct ExplorerSidebar: View {
    @Environment(AppModel.self) private var model
    @State private var tree = FileTree()
    @State private var filter = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SideBarHeader(title: "Explorer") {
                Button { model.refreshFiles(); model.send(.refreshGit) } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(IconButtonStyle(size: 24)).help("Refresh")
                Button { model.expandedFolders = [] } label: { Image(systemName: "rectangle.compress.vertical") }
                    .buttonStyle(IconButtonStyle(size: 24)).help("Collapse folders")
            }
            HStack(spacing: 6) {
                Image(systemName: "line.3.horizontal.decrease").font(.system(size: 10.5)).foregroundStyle(Palette.textFaint)
                TextField("Filter files", text: $filter).textFieldStyle(.plain).font(.system(size: 12)).foregroundStyle(Palette.text)
                if !filter.isEmpty {
                    Button { filter = "" } label: { Image(systemName: "xmark.circle.fill").font(.system(size: 10.5)) }
                        .buttonStyle(.plain).foregroundStyle(Palette.textFaint)
                }
            }
            .padding(.horizontal, 8).frame(height: 26)
            .background(Palette.base, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(Palette.edge, lineWidth: 1))
            .padding(.horizontal, 10).padding(.bottom, 6)
            HStack(spacing: 5) {
                Image(systemName: "chevron.down").font(.system(size: 8.5, weight: .bold)).frame(width: 10)
                Text(model.repositoryName ?? "Repository").font(.system(size: 10.5, weight: .bold)).tracking(0.7).textCase(.uppercase)
                if let files = model.files {
                    Text("\(files.paths.count)\(files.truncated ? "+" : "")").font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Palette.textFaint)
                }
                Spacer()
            }
            .foregroundStyle(Palette.lavenderGray)
            .padding(.leading, 8).frame(height: 22)
            if model.files == nil {
                HStack(spacing: 8) { Spinner(size: 10); Text("Reading files…") }
                    .font(.system(size: 12)).foregroundStyle(Palette.textFaint).padding(.leading, 26).padding(.top, 6)
            } else {
                list
            }
        }
        .onChange(of: model.files, initial: true) { _, files in tree = FileTree(paths: files?.paths ?? []) }
        .task { if model.files == nil { model.refreshFiles() } }
    }

    private var list: some View {
        let changes = Dictionary(model.gitOverview?.changes.map { ($0.path, $0.code) } ?? [], uniquingKeysWith: { a, _ in a })
        let changedFolders = Set(changes.keys.flatMap(Self.ancestors))
        let query = filter.trimmingCharacters(in: .whitespaces).lowercased()
        let rows: [(node: FileTree.Node, depth: Int)] = query.isEmpty
            ? tree.visible(expanded: model.expandedFolders)
            : (model.files?.paths ?? []).filter { $0.lowercased().contains(query) }.prefix(400)
                .map { (FileTree.Node(name: $0, path: $0, isFolder: false), 0) }
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(rows, id: \.node.path) { row in
                    FileRow(node: row.node, depth: row.depth, code: changes[row.node.path],
                            folderChanged: row.node.isFolder && changedFolders.contains(row.node.path), showsPath: !query.isEmpty)
                }
                if query.isEmpty, model.files?.truncated == true {
                    Text("Showing the first \(RepositoryFiles.limit.formatted()) files.").font(.system(size: 11))
                        .foregroundStyle(Palette.textFaint).padding(.leading, 26).padding(.vertical, 6)
                }
                if !query.isEmpty, rows.isEmpty {
                    Text("No file matches “\(filter)”.").font(.system(size: 12)).foregroundStyle(Palette.textFaint)
                        .padding(.leading, 26).padding(.vertical, 6)
                }
            }
            .padding(.bottom, 12)
        }
        .scrollIndicators(.automatic)
    }

    static func ancestors(_ path: String) -> [String] {
        var out: [String] = []
        var folder = (path as NSString).deletingLastPathComponent
        while !folder.isEmpty {
            out.append(folder)
            folder = (folder as NSString).deletingLastPathComponent
        }
        return out
    }
}

private struct FileRow: View {
    @Environment(AppModel.self) private var model
    let node: FileTree.Node
    let depth: Int
    /// git's mark for the file: M, A, D, R, ? (untracked) or U (conflict).
    let code: String?
    let folderChanged: Bool
    var showsPath = false
    @State private var hovered = false

    var body: some View {
        let open = model.expandedFolders.contains(node.path)
        let selected = model.activeTab == .file(node.path)
        HStack(spacing: 5) {
            if node.isFolder {
                Image(systemName: "chevron.right").font(.system(size: 8.5, weight: .bold)).foregroundStyle(Palette.lavenderGray)
                    .rotationEffect(.degrees(open ? 90 : 0)).frame(width: 12)
                Image(systemName: open ? "folder" : "folder.fill").font(.system(size: 11))
                    .foregroundStyle(Palette.accent.opacity(open ? 0.9 : 0.75)).frame(width: 16)
            } else {
                Spacer().frame(width: 12)
                FileIcon(path: node.path, size: 12.5)
            }
            Text(showsPath ? (node.path as NSString).lastPathComponent : node.name)
                .font(.system(size: 12.5))
                .foregroundStyle(nameColor)
                .strikethrough(code == "D", color: Palette.fail.opacity(0.7))
                .lineLimit(1)
                .layoutPriority(1)
            if showsPath {
                let folder = (node.path as NSString).deletingLastPathComponent
                if !folder.isEmpty {
                    Text(folder).font(.system(size: 11)).foregroundStyle(Palette.textFaint).lineLimit(1).truncationMode(.head)
                }
            }
            Spacer(minLength: 4)
            if let code {
                Text(code == "?" ? "U" : code == "U" ? "C" : code)
                    .font(.system(size: 10.5, weight: .bold, design: .monospaced)).foregroundStyle(markColor)
                    .frame(width: 12)
            } else if folderChanged {
                Circle().fill(Palette.sky.opacity(0.8)).frame(width: 5, height: 5).frame(width: 12)
            }
        }
        .padding(.leading, 8 + CGFloat(depth) * 14).padding(.trailing, 10)
        .frame(height: 22)
        .background(selected ? Palette.accentWash : (hovered ? Palette.accent.opacity(0.045) : .clear))
        .overlay(alignment: .leading) {
            // Indent guides, as in VS Code.
            HStack(spacing: 0) {
                ForEach(0..<depth, id: \.self) { _ in
                    Rectangle().fill(Palette.hairline).frame(width: 1).padding(.leading, 13).padding(.trailing, 0)
                        .frame(width: 14, alignment: .leading)
                }
            }
            .padding(.leading, 8)
        }
        .overlay(alignment: .leading) {
            if selected { Rectangle().fill(Palette.accent).frame(width: 2) }
        }
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        .onTapGesture {
            if node.isFolder {
                withAnimation(.easeOut(duration: 0.1)) {
                    if open { model.expandedFolders.remove(node.path) } else { model.expandedFolders.insert(node.path) }
                }
            } else {
                model.openFile(node.path)
            }
        }
        .simultaneousGesture(TapGesture(count: 2).onEnded { if !node.isFolder { model.openFile(node.path, pinned: true) } })
        .contextMenu {
            if !node.isFolder {
                Button("Open") { model.openFile(node.path, pinned: true) }
                Button("Ask About This File") { askAbout() }
            }
            Button("Copy Path") { copy(node.path) }
            if let root = model.status.repositoryPath {
                Button("Reveal in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: (root as NSString).appendingPathComponent(node.path))])
                }
            }
        }
        .help(node.path + (code.map { " · " + label($0) } ?? ""))
    }

    private var nameColor: Color {
        switch code {
        case "A", "?": Palette.pass
        case "D": Palette.fail.opacity(0.8)
        case "U": Palette.warn
        case .some: Palette.sky
        case nil: folderChanged ? Palette.textSoft : (node.isFolder ? Palette.textSoft : Palette.textSoft.opacity(0.92))
        }
    }

    private var markColor: Color {
        switch code {
        case "A", "?": Palette.pass
        case "D": Palette.fail
        case "U": Palette.warn
        default: Palette.sky
        }
    }

    private func label(_ code: String) -> String {
        switch code {
        case "A": "Added"
        case "D": "Deleted"
        case "R": "Renamed"
        case "U": "Conflict"
        case "?": "Untracked"
        default: "Modified"
        }
    }

    private func askAbout() {
        model.composerText = "About `\(node.path)`: "
        model.revealChat()
    }
}
