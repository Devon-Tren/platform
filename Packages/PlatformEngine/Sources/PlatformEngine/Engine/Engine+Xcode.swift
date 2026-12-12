import Foundation
import PlatformKit

/// macOS and iOS apps: starting one in a repository that has nothing to check yet.
extension Engine {
    /// The user's Start a SwiftUI App: writes `XcodeStarter`'s project into the repository, commits those files as the
    /// host (on the target branch, nothing else of the user's), then finds the checks it brings, so the first plan has
    /// a build and tests to pass.
    func startSwiftUIApp(macOS: Bool, iOS: Bool) async throws {
        let project = try requireProject()
        let platforms: Set<XcodeProject.Platform> = Set((macOS ? [.macOS] : []) + (iOS ? [.iOS] : []))
        guard !platforms.isEmpty else { throw EngineError("Choose macOS, iOS or both.") }
        guard !isBusy, await project.store.ledger.activePlan == nil else {
            throw EngineError("Wait for the current work to finish before starting an app.")
        }
        guard project.config.verificationCommands.isEmpty else {
            throw EngineError("This repository already has checks, so Platform doesn't start a new app in it.")
        }
        guard XcodeHelper.install(supportDirectory: supportDirectory) != nil else {
            throw EngineError("Xcode isn't set up on this Mac. Install Xcode, open it once, then try again.")
        }
        let root = URL(fileURLWithPath: project.repositoryRoot)
        guard XcodeProject.find(root: root) == nil else {
            throw EngineError("This repository already has an Xcode app. Find Checks picks it up.")
        }
        let state: RepositoryState
        do { state = try await project.git.inspect(project.repositoryRoot) } catch { throw EngineError("\(error)") }
        if let operation = state.operationInProgress { throw EngineError("Finish the \(operation) in progress first.") }
        if state.head != nil, state.branch != project.config.targetBranch {
            throw EngineError("Switch to \(project.config.targetBranch) first: the app is committed there.")
        }

        let name = XcodeStarter.appName(from: root.lastPathComponent)
        let what = platforms.count == 2 ? "macOS and iOS" : macOS ? "macOS" : "iOS"
        let written = try XcodeStarter.write(root: root, name: name, platforms: platforms)
        do {
            let identity = try await project.git.hostIdentity(in: project.repositoryRoot)
            _ = try await project.git.check(["add", "--"] + written, in: project.repositoryRoot)
            _ = try await project.git.check(identity + ["commit", "--no-verify", "-q", "-m", "Start \(name), a SwiftUI app for \(what)", "--"] + written,
                                            in: project.repositoryRoot)
        } catch {
            throw EngineError("Platform wrote \(name) but couldn't commit it: \(error)")
        }
        try await detectCommands()
        let checks = self.project?.config.verificationCommands.map(\.id) ?? []
        let where_ = platforms.count == 2 ? "on this Mac and on an iPhone simulator" : macOS ? "on this Mac" : "on an iPhone simulator"
        let pictures = iOS && self.project?.config.screenshotCommand != nil
            ? " Platform takes pictures of it on a simulator of its own, so reviewers see what changed." : ""
        postSystemMessage("""
            Started \(name), a SwiftUI app for \(what) (\(name).xcodeproj, with a test target), and committed it. Every task now \
            has to build it and pass its tests \(where_) (\(checks.joined(separator: ", "))) before it merges.\(pictures) \
            Tell me what the app should do.
            """)
        try? await refreshGit()
    }
}
