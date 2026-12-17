import SwiftUI

// MARK: - File kinds

/// What a file is, from its name: the icon and colour the explorer and tabs show, the fence tag for code blocks, and
/// how its code is coloured. Like a VS Code file icon theme, colour tells kinds apart at a glance (never gold).
struct FileKind {
    enum Mark {
        case symbol(String)
        case badge(String)
    }

    let mark: Mark
    let color: Color
    /// The tag a fenced code block would use ("swift", "ts").
    let fence: String
    /// The name the status bar shows ("Swift", "TypeScript").
    let language: String
    let family: Syntax.Family

    init(path: String) {
        let name = (path as NSString).lastPathComponent
        let lower = name.lowercased()
        let ext = (lower as NSString).pathExtension
        switch (lower, ext) {
        case (_, "swift"): self.init(.symbol("swift"), 0xF0806A, "swift", "Swift", .code)
        case (_, "ts"), (_, "mts"), (_, "cts"): self.init(.badge("TS"), 0x5DA9F6, "ts", "TypeScript", .code)
        case (_, "tsx"): self.init(.badge("TSX"), 0x5DA9F6, "tsx", "TypeScript JSX", .code)
        case (_, "js"), (_, "mjs"), (_, "cjs"): self.init(.badge("JS"), 0xF2A97B, "js", "JavaScript", .code)
        case (_, "jsx"): self.init(.badge("JSX"), 0xF2A97B, "jsx", "JavaScript JSX", .code)
        case (_, "py"), (_, "pyi"): self.init(.badge("PY"), 0x6FA8F7, "python", "Python", .hash)
        case (_, "rb"): self.init(.badge("RB"), 0xEE6E7E, "ruby", "Ruby", .hash)
        case (_, "go"): self.init(.badge("GO"), 0x7DD3E8, "go", "Go", .code)
        case (_, "rs"): self.init(.badge("RS"), 0xF2A97B, "rust", "Rust", .code)
        case (_, "dart"): self.init(.badge("DT"), 0x5BC0EB, "dart", "Dart", .code)
        case (_, "kt"), (_, "kts"): self.init(.badge("KT"), 0xC6A0F6, "kotlin", "Kotlin", .code)
        case (_, "java"): self.init(.badge("JV"), 0xF2A97B, "java", "Java", .code)
        case (_, "c"): self.init(.badge("C"), 0x7FB4FF, "c", "C", .code)
        case (_, "h"): self.init(.badge("H"), 0xC6A0F6, "c", "C Header", .code)
        case (_, "cpp"), (_, "cc"), (_, "hpp"), (_, "cxx"): self.init(.badge("C++"), 0x7FB4FF, "cpp", "C++", .code)
        case (_, "m"), (_, "mm"): self.init(.badge("M"), 0x7FB4FF, "objc", "Objective-C", .code)
        case (_, "cs"): self.init(.badge("C#"), 0x8BD5A5, "csharp", "C#", .code)
        case (_, "php"): self.init(.badge("PHP"), 0xA59FF7, "php", "PHP", .code)
        case (_, "lua"): self.init(.badge("LUA"), 0x7FB4FF, "lua", "Lua", .lua)
        case (_, "sql"): self.init(.badge("SQL"), 0xE59ACB, "sql", "SQL", .sql)
        case (_, "json"), (_, "jsonc"), (_, "json5"): self.init(.badge("{}"), 0xC6A0F6, "json", "JSON", .json)
        case (_, "md"), (_, "markdown"), (_, "mdx"): self.init(.badge("M↓"), 0x7FB4FF, "markdown", "Markdown", .markdown)
        case (_, "html"), (_, "htm"): self.init(.badge("<>"), 0xF38B6F, "html", "HTML", .markup)
        case (_, "xml"), (_, "plist"), (_, "xib"), (_, "storyboard"), (_, "entitlements"):
            self.init(.badge("<>"), 0xA59FC2, "xml", ext == "plist" ? "Property List" : "XML", .markup)
        case (_, "svg"): self.init(.symbol("photo"), 0xE59ACB, "svg", "SVG", .markup)
        case (_, "css"), (_, "scss"), (_, "sass"), (_, "less"): self.init(.badge("#"), 0x74C7EC, "css", ext.uppercased(), .css)
        case (_, "vue"), (_, "svelte"): self.init(.badge("<>"), 0x8BD5A5, ext, ext.capitalized, .markup)
        case (_, "sh"), (_, "bash"), (_, "zsh"), (_, "fish"): self.init(.symbol("terminal"), 0x8BD5A5, "bash", "Shell Script", .hash)
        case (_, "yml"), (_, "yaml"): self.init(.symbol("gearshape"), 0xA59FC2, "yaml", "YAML", .hash)
        case (_, "toml"), (_, "ini"), (_, "cfg"), (_, "conf"), (_, "xcconfig"), (_, "env"):
            self.init(.symbol("gearshape"), 0xA59FC2, ext, ext.uppercased(), .hash)
        case ("dockerfile", _), (_, "dockerfile"): self.init(.symbol("shippingbox"), 0x5DA9F6, "dockerfile", "Dockerfile", .hash)
        case ("makefile", _), ("gnumakefile", _), (_, "mk"): self.init(.symbol("hammer"), 0xA59FC2, "makefile", "Makefile", .hash)
        case ("package.resolved", _), (_, "lock"), ("yarn.lock", _), ("podfile.lock", _):
            self.init(.symbol("lock"), 0x7A7492, "", "Lock File", .plain)
        case (".gitignore", _), (".gitattributes", _), (".gitmodules", _):
            self.init(.symbol("arrow.triangle.branch"), 0xEE8E78, "", "Git", .hash)
        case ("license", _), ("license.md", _), ("license.txt", _), ("copying", _):
            self.init(.symbol("checkmark.seal"), 0xA59FC2, "", "License", .plain)
        case (_, "png"), (_, "jpg"), (_, "jpeg"), (_, "gif"), (_, "webp"), (_, "heic"), (_, "tiff"), (_, "bmp"), (_, "icns"), (_, "ico"):
            self.init(.symbol("photo"), 0xE59ACB, "", "Image", .plain)
        case (_, "pdf"): self.init(.symbol("doc.richtext"), 0xEE6E7E, "", "PDF", .plain)
        case (_, "txt"), (_, "log"): self.init(.symbol("doc.plaintext"), 0x9791B0, "text", "Plain Text", .plain)
        case (_, "csv"), (_, "tsv"): self.init(.symbol("tablecells"), 0x8BD5A5, "csv", ext.uppercased(), .plain)
        case (_, "resolved"), (_, "pbxproj"): self.init(.symbol("gearshape.2"), 0xA59FC2, "", "Project File", .plain)
        default: self.init(.symbol("doc"), 0x9791B0, ext, ext.isEmpty ? "Plain Text" : ext.uppercased(), .plain)
        }
    }

    private init(_ mark: Mark, _ hex: UInt32, _ fence: String, _ language: String, _ family: Syntax.Family) {
        self.mark = mark
        color = Color(hex: hex)
        self.fence = fence
        self.language = language
        self.family = family
    }

    var isImage: Bool { language == "Image" }
}

/// A file's icon: an SF Symbol or a small lettered badge, in the kind's colour.
struct FileIcon: View {
    let path: String
    var size: CGFloat = 13

    var body: some View {
        let kind = FileKind(path: path)
        Group {
            switch kind.mark {
            case .symbol(let name):
                Image(systemName: name).font(.system(size: size * 0.86, weight: .medium))
            case .badge(let text):
                Text(text).font(.system(size: text.count > 2 ? size * 0.56 : size * 0.66, weight: .heavy, design: .rounded))
                    .tracking(-0.2).lineLimit(1).fixedSize()
            }
        }
        .foregroundStyle(kind.color)
        .frame(width: size + 3, height: size)
    }
}

// MARK: - Highlighting

/// Syntax colouring for files and code blocks: comments, strings, numbers, keywords, types, function calls,
/// attributes, tags and keys. A small line-by-line scanner, not a parser; block comments and multi-line strings carry
/// over between lines.
enum Syntax {
    enum Family { case code, hash, lua, sql, json, markup, css, markdown, plain }

    enum Role { case plain, keyword, constant, string, number, type, function, attribute, comment, tag, key, heading, punctuation }

    /// The theme's own inks, read on the main actor and handed to highlighting that runs off it.
    struct Ink: Sendable {
        var plain: Color
        var comment: Color
        var punctuation: Color
        @MainActor static var current: Ink {
            Ink(plain: Palette.textSoft, comment: Palette.textFaint.opacity(0.85), punctuation: Palette.textMuted)
        }
    }

    static func color(_ role: Role, ink: Ink) -> Color {
        switch role {
        case .plain: ink.plain
        case .keyword: Color(hex: 0xCBA6F7)
        case .constant, .number: Color(hex: 0xFAB387)
        case .string: Color(hex: 0xA6E3A1)
        case .type: Color(hex: 0x89DCEB)
        case .function: Color(hex: 0x89B4FA)
        case .attribute: Color(hex: 0xF5C2E7)
        case .comment: ink.comment
        case .tag: Color(hex: 0xCBA6F7)
        case .key: Color(hex: 0x89B4FA)
        case .heading: Color(hex: 0xCBA6F7)
        case .punctuation: ink.punctuation
        }
    }

    static let keywords: Set<String> = [
        "func", "let", "var", "if", "else", "guard", "return", "for", "in", "while", "repeat", "switch", "case", "default",
        "struct", "class", "enum", "protocol", "extension", "import", "public", "private", "fileprivate", "internal", "open",
        "static", "async", "await", "throws", "throw", "rethrows", "try", "catch", "do", "init", "deinit", "some", "any",
        "actor", "where", "inout", "typealias", "associatedtype", "override", "final", "mutating", "lazy", "weak",
        "unowned", "convenience", "required", "subscript", "operator", "defer", "break", "continue", "fallthrough", "is",
        "as", "def", "lambda", "from", "with", "yield", "and", "or", "not", "pass", "raise", "elif", "except", "finally",
        "global", "nonlocal", "assert", "del", "const", "function", "export", "new", "typeof", "instanceof", "interface",
        "type", "implements", "extends", "declare", "namespace", "readonly", "keyof", "of", "delete", "void", "package",
        "fn", "pub", "mut", "impl", "use", "mod", "match", "crate", "trait", "dyn", "ref", "loop", "unsafe", "go", "chan",
        "select", "map", "func", "val", "fun", "object", "companion", "data", "sealed", "when", "abstract", "virtual",
        "using", "then", "end", "local", "elseif", "until", "begin", "rescue", "ensure", "unless", "module", "require",
        "goto", "volatile", "extern", "register", "sizeof", "union", "unsigned", "signed", "late", "library", "part", "show",
        "hide", "factory", "get", "set", "willSet", "didSet", "nonisolated", "isolated", "consuming", "borrowing", "macro",
    ]
    static let constants: Set<String> = [
        "true", "false", "nil", "null", "undefined", "None", "True", "False", "self", "Self", "this", "super", "NaN",
        "Infinity", "it", "iota",
    ]
    static let sqlKeywords: Set<String> = [
        "select", "from", "where", "and", "or", "not", "insert", "into", "values", "update", "set", "delete", "create",
        "table", "index", "view", "drop", "alter", "add", "column", "primary", "key", "foreign", "references", "join",
        "left", "right", "inner", "outer", "on", "group", "by", "order", "having", "limit", "offset", "as", "distinct",
        "union", "all", "case", "when", "then", "else", "end", "null", "is", "in", "like", "between", "exists", "default",
        "unique", "check", "constraint", "begin", "commit", "rollback", "transaction", "with", "returning", "asc", "desc",
    ]

    /// One coloured line per line of `text`.
    static func lines(_ text: String, family: Family, ink: Ink) -> [AttributedString] {
        var scanner = Scanner(family: family, ink: ink)
        return text.split(separator: "\n", omittingEmptySubsequences: false).map { scanner.line(String($0)) }
    }

    /// The whole text coloured, for code blocks in replies.
    @MainActor static func highlight(_ code: String, language: String) -> AttributedString {
        let family = family(forFence: language)
        guard family != .plain, code.count < 60_000 else {
            var plain = AttributedString(code)
            plain.foregroundColor = Palette.textSoft
            return plain
        }
        var out = AttributedString()
        for (i, line) in lines(code, family: family, ink: .current).enumerated() {
            if i > 0 { out.append(AttributedString("\n")) }
            out.append(line)
        }
        return out
    }

    static func family(forFence language: String) -> Family {
        switch language.lowercased() {
        case "", "text", "txt", "plain", "log", "output", "console", "diff": .plain
        case "python", "py", "bash", "sh", "zsh", "shell", "ruby", "rb", "yaml", "yml", "toml", "perl", "r", "dockerfile",
             "make", "makefile", "ini", "conf", "env", "fish", "powershell", "ps1": .hash
        case "lua": .lua
        case "sql", "postgres", "sqlite", "mysql": .sql
        case "json", "jsonc", "json5": .json
        case "html", "xml", "svg", "vue", "svelte", "plist": .markup
        case "css", "scss", "sass", "less": .css
        case "markdown", "md": .markdown
        default: .code
        }
    }

    /// Scans line by line, remembering an open block comment or multi-line string.
    struct Scanner {
        let family: Family
        let ink: Ink
        private var inBlockComment = false
        private var openString: String?
        /// Inside a fenced block of a Markdown file.
        private var inFence = false

        init(family: Family, ink: Ink) { self.family = family; self.ink = ink }

        mutating func line(_ line: String) -> AttributedString {
            var runs: [(String, Role)] = []
            let chars = Array(line)
            switch family {
            case .plain: runs = [(line, .plain)]
            case .markdown: runs = markdown(line)
            case .markup: runs = markup(chars)
            default: runs = code(chars)
            }
            var out = AttributedString()
            for (text, role) in runs where !text.isEmpty {
                var piece = AttributedString(text)
                piece.foregroundColor = Syntax.color(role, ink: ink)
                out.append(piece)
            }
            return out
        }

        // MARK: Code

        private var lineComment: [String] {
            switch family {
            case .hash: ["#"]
            case .lua, .sql: ["--"]
            case .json: ["//"]
            case .css: []
            default: ["//"]
            }
        }
        private var blockComment: (open: String, close: String)? {
            switch family {
            case .code, .css, .json: ("/*", "*/")
            case .lua: ("--[[", "]]")
            default: nil
            }
        }

        private mutating func code(_ c: [Character]) -> [(String, Role)] {
            var runs: [(String, Role)] = []
            var i = 0
            var plain = ""
            func flush() { if !plain.isEmpty { runs.append((plain, .plain)); plain = "" } }
            func starts(_ s: String, at i: Int) -> Bool {
                let p = Array(s)
                guard i + p.count <= c.count else { return false }
                return Array(c[i..<(i + p.count)]) == p
            }
            // Carried over from earlier lines.
            if inBlockComment, let block = blockComment {
                var j = 0
                while j < c.count, !starts(block.close, at: j) { j += 1 }
                if j < c.count {
                    j += block.close.count
                    inBlockComment = false
                }
                runs.append((String(c[0..<j]), .comment))
                i = j
            } else if let quote = openString {
                var j = 0
                while j < c.count, !starts(quote, at: j) { j += c[j] == "\\" ? 2 : 1 }
                j = min(j, c.count)
                if j < c.count {
                    j += quote.count
                    openString = nil
                }
                runs.append((String(c[0..<min(j, c.count)]), .string))
                i = min(j, c.count)
            }
            while i < c.count {
                let ch = c[i]
                if let comment = lineComment.first(where: { starts($0, at: i) }),
                   !(family == .lua && starts("--[[", at: i)) {
                    _ = comment
                    flush()
                    runs.append((String(c[i...]), .comment))
                    return runs
                }
                if let block = blockComment, starts(block.open, at: i) {
                    flush()
                    var j = i + block.open.count
                    while j < c.count, !starts(block.close, at: j) { j += 1 }
                    if j < c.count { j += block.close.count } else { inBlockComment = true }
                    runs.append((String(c[i..<min(j, c.count)]), .comment))
                    i = min(j, c.count)
                    continue
                }
                if ch == "\"" || ch == "'" || (ch == "`" && family == .code) {
                    flush()
                    let triple = String(repeating: ch, count: 3)
                    let quote = (family == .hash || family == .code) && starts(triple, at: i) ? triple : String(ch)
                    var j = i + quote.count
                    while j < c.count, !starts(quote, at: j) { j += c[j] == "\\" ? 2 : 1 }
                    var closed = false
                    if j < c.count { j += quote.count; closed = true }
                    j = min(j, c.count)
                    // A quote left open carries on: triple-quoted strings and template literals span lines.
                    if !closed, quote.count == 3 || quote == "`" { openString = quote }
                    let text = String(c[i..<j])
                    // A JSON or YAML key: a string followed by a colon.
                    var k = j
                    while k < c.count, c[k] == " " { k += 1 }
                    let isKey = (family == .json || family == .hash) && k < c.count && c[k] == ":"
                    runs.append((text, isKey ? .key : .string))
                    i = j
                    continue
                }
                if ch.isNumber, i == 0 || !(c[i - 1].isLetter || c[i - 1] == "_") {
                    flush()
                    var j = i
                    while j < c.count, c[j].isHexDigit || c[j] == "." || c[j] == "_" || c[j] == "x" || c[j] == "b" || c[j] == "o" { j += 1 }
                    runs.append((String(c[i..<j]), .number))
                    i = j
                    continue
                }
                if ch == "@" || (ch == "#" && family == .code), i + 1 < c.count, c[i + 1].isLetter {
                    flush()
                    var j = i + 1
                    while j < c.count, c[j].isLetter || c[j].isNumber || c[j] == "_" { j += 1 }
                    runs.append((String(c[i..<j]), .attribute))
                    i = j
                    continue
                }
                if ch.isLetter || ch == "_" || (ch == "$" && family == .code) {
                    flush()
                    var j = i
                    while j < c.count, c[j].isLetter || c[j].isNumber || c[j] == "_" || c[j] == "$" { j += 1 }
                    let word = String(c[i..<j])
                    var k = j
                    while k < c.count, c[k] == " " { k += 1 }
                    let role: Role
                    if family == .sql {
                        role = Syntax.sqlKeywords.contains(word.lowercased()) ? .keyword : .plain
                    } else if family == .css {
                        role = k < c.count && c[k] == ":" ? .key : .plain
                    } else if family == .hash, k < c.count, c[k] == ":", !Syntax.keywords.contains(word),
                              runs.allSatisfy({ $0.1 == .plain && $0.0.allSatisfy(\.isWhitespace) }) {
                        role = .key
                    } else if family == .json {
                        role = Syntax.constants.contains(word) ? .constant : .plain
                    } else if Syntax.constants.contains(word) {
                        role = .constant
                    } else if Syntax.keywords.contains(word) {
                        role = .keyword
                    } else if k < c.count, c[k] == "(" {
                        role = word.first?.isUppercase == true ? .type : .function
                    } else if word.first?.isUppercase == true, word.count > 1 {
                        role = .type
                    } else {
                        role = .plain
                    }
                    runs.append((word, role))
                    i = j
                    continue
                }
                if "{}[]()<>=+-*/%!&|^~?:;,.".contains(ch) {
                    flush()
                    runs.append((String(ch), .punctuation))
                    i += 1
                    continue
                }
                plain.append(ch)
                i += 1
            }
            flush()
            return runs
        }

        // MARK: Markup

        private mutating func markup(_ c: [Character]) -> [(String, Role)] {
            var runs: [(String, Role)] = []
            var i = 0
            var text = ""
            func flush() { if !text.isEmpty { runs.append((text, .plain)); text = "" } }
            func starts(_ s: String, at i: Int) -> Bool {
                let p = Array(s)
                return i + p.count <= c.count && Array(c[i..<(i + p.count)]) == p
            }
            if inBlockComment {
                var j = 0
                while j < c.count, !starts("-->", at: j) { j += 1 }
                if j < c.count { j += 3; inBlockComment = false }
                runs.append((String(c[0..<j]), .comment))
                i = j
            }
            while i < c.count {
                if starts("<!--", at: i) {
                    flush()
                    var j = i + 4
                    while j < c.count, !starts("-->", at: j) { j += 1 }
                    if j < c.count { j += 3 } else { inBlockComment = true }
                    runs.append((String(c[i..<min(j, c.count)]), .comment))
                    i = min(j, c.count)
                    continue
                }
                if c[i] == "<", i + 1 < c.count, c[i + 1].isLetter || c[i + 1] == "/" || c[i + 1] == "!" || c[i + 1] == "?" {
                    flush()
                    var j = i + 1
                    if c[j] == "/" || c[j] == "!" || c[j] == "?" { j += 1 }
                    while j < c.count, c[j].isLetter || c[j].isNumber || c[j] == "-" || c[j] == ":" || c[j] == "." { j += 1 }
                    runs.append((String(c[i]), .punctuation))
                    runs.append((String(c[(i + 1)..<j]), .tag))
                    i = j
                    // Attributes up to the end of the tag (or the line).
                    while i < c.count, c[i] != ">" {
                        if c[i] == "\"" || c[i] == "'" {
                            let q = c[i]
                            var k = i + 1
                            while k < c.count, c[k] != q { k += 1 }
                            k = min(k + 1, c.count)
                            runs.append((String(c[i..<k]), .string))
                            i = k
                        } else if c[i].isLetter {
                            var k = i
                            while k < c.count, c[k].isLetter || c[k].isNumber || c[k] == "-" || c[k] == ":" || c[k] == "@" { k += 1 }
                            runs.append((String(c[i..<k]), .type))
                            i = k
                        } else {
                            runs.append((String(c[i]), .punctuation))
                            i += 1
                        }
                    }
                    if i < c.count { runs.append((">", .punctuation)); i += 1 }
                    continue
                }
                text.append(c[i])
                i += 1
            }
            flush()
            return runs
        }

        // MARK: Markdown

        private mutating func markdown(_ line: String) -> [(String, Role)] {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                inFence.toggle()
                return [(line, .comment)]
            }
            if inFence { return [(line, .string)] }
            if trimmed.hasPrefix("#") { return [(line, .heading)] }
            if trimmed.hasPrefix(">") { return [(line, .comment)] }
            var runs: [(String, Role)] = []
            let c = Array(line)
            var i = 0
            var text = ""
            func flush() { if !text.isEmpty { runs.append((text, .plain)); text = "" } }
            // List markers.
            var lead = 0
            while lead < c.count, c[lead] == " " { lead += 1 }
            if lead + 1 < c.count, "-*+".contains(c[lead]), c[lead + 1] == " " {
                runs.append((String(c[0...lead]), .keyword))
                i = lead + 1
            }
            while i < c.count {
                if c[i] == "`" {
                    flush()
                    var j = i + 1
                    while j < c.count, c[j] != "`" { j += 1 }
                    j = min(j + 1, c.count)
                    runs.append((String(c[i..<j]), .string))
                    i = j
                    continue
                }
                if c[i] == "[", let close = c[i...].firstIndex(of: "]"), close + 1 < c.count, c[close + 1] == "(",
                   let end = c[close...].firstIndex(of: ")") {
                    flush()
                    runs.append((String(c[i...close]), .function))
                    runs.append((String(c[(close + 1)...end]), .comment))
                    i = end + 1
                    continue
                }
                if c[i] == "*" || c[i] == "_", i + 1 < c.count, c[i + 1] == c[i] {
                    flush()
                    let mark = c[i]
                    var j = i + 2
                    while j + 1 < c.count, !(c[j] == mark && c[j + 1] == mark) { j += 1 }
                    j = min(j + 2, c.count)
                    runs.append((String(c[i..<j]), .attribute))
                    i = j
                    continue
                }
                text.append(c[i])
                i += 1
            }
            flush()
            return runs
        }
    }
}
