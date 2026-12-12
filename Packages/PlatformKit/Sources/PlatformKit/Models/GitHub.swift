import Foundation

/// GitHub, through the GitHub CLI (`gh`) the user signed in to: who they are and the repositories they can clone.
/// Platform never sees or stores the token; `gh` keeps it in the macOS keychain.
public struct GitHubAccount: Codable, Sendable, Equatable {
    public enum State: String, Codable, Sendable {
        /// Not looked yet.
        case unknown
        /// The GitHub CLI isn't installed.
        case noCLI
        case signedOut
        case signedIn
    }

    public var state: State
    public var login: String?
    /// Newest push first.
    public var repositories: [GitHubRepository]
    public var loading: Bool
    /// While connecting: the one-time code to enter at `verificationURL`.
    public var signInCode: String?
    public var verificationURL: String?
    public var signingIn: Bool
    /// The repository being cloned (owner/name).
    public var cloning: String?
    /// Why the last look or sign-in didn't work.
    public var problem: String?

    public init(state: State = .unknown, login: String? = nil, repositories: [GitHubRepository] = [], loading: Bool = false,
                signInCode: String? = nil, verificationURL: String? = nil, signingIn: Bool = false, cloning: String? = nil,
                problem: String? = nil) {
        self.state = state
        self.login = login
        self.repositories = repositories
        self.loading = loading
        self.signInCode = signInCode
        self.verificationURL = verificationURL
        self.signingIn = signingIn
        self.cloning = cloning
        self.problem = problem
    }
}

public struct GitHubRepository: Codable, Sendable, Equatable, Hashable, Identifiable {
    /// owner/name
    public var fullName: String
    public var summary: String?
    public var isPrivate: Bool
    public var isFork: Bool
    public var isArchived: Bool
    public var language: String?
    public var defaultBranch: String?
    public var pushedAt: Date?
    public var webURL: String?

    public var id: String { fullName }
    public var owner: String { String(fullName.split(separator: "/").first ?? "") }
    public var name: String { String(fullName.split(separator: "/").last ?? Substring(fullName)) }

    public init(fullName: String, summary: String? = nil, isPrivate: Bool = false, isFork: Bool = false, isArchived: Bool = false,
                language: String? = nil, defaultBranch: String? = nil, pushedAt: Date? = nil, webURL: String? = nil) {
        self.fullName = fullName
        self.summary = summary
        self.isPrivate = isPrivate
        self.isFork = isFork
        self.isArchived = isArchived
        self.language = language
        self.defaultBranch = defaultBranch
        self.pushedAt = pushedAt
        self.webURL = webURL
    }

    /// "owner/name" from what someone typed or pasted: owner/name, a github.com page or clone URL, or
    /// git@github.com:owner/name.git. Nil for anything else.
    public static func fullName(from text: String) -> String? {
        var rest = text.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["https://github.com/", "http://github.com/", "https://www.github.com/", "github.com/", "git@github.com:",
                       "ssh://git@github.com/"] where rest.lowercased().hasPrefix(prefix) {
            rest = String(rest.dropFirst(prefix.count))
            break
        }
        let parts = rest.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 2 else { return nil }
        var name = parts[1]
        if name.hasSuffix(".git") { name = String(name.dropLast(4)) }
        let candidate = "\(parts[0])/\(name)"
        return isValidFullName(candidate) ? candidate : nil
    }

    /// GitHub's own rules, roughly: letters, digits, '-', '_' and '.', and never starting with '-' or '.'.
    public static func isValidFullName(_ text: String) -> Bool {
        let parts = text.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return false }
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
        return parts.allSatisfy { part in
            !part.isEmpty && part.count <= 100 && part.allSatisfy(allowed.contains) && part.first != "-" && part.first != "."
        }
    }
}

/// Clone a GitHub repository into `parentFolder` and open it as Platform's repository.
public struct GitHubCloneRequest: Codable, Sendable, Equatable {
    public var fullName: String
    public var parentFolder: String
    /// The new folder's name; the repository's name when nil.
    public var folderName: String?

    public init(fullName: String, parentFolder: String, folderName: String? = nil) {
        self.fullName = fullName
        self.parentFolder = parentFolder
        self.folderName = folderName
    }

    /// Where it lands.
    public var destination: String {
        let name = folderName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlankName
            ?? String(fullName.split(separator: "/").last ?? "")
        return (parentFolder as NSString).appendingPathComponent(name)
    }
}

private extension String {
    var nilIfBlankName: String? { isEmpty ? nil : self }
}
