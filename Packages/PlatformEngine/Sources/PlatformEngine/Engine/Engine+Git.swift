import Foundation
import PlatformKit

/// The Source Control panel. Only the user starts these; agents never touch a remote.
extension Engine {
    func refreshGit() async throws {
        let project = try requireProject()
        do {
            emit(.gitOverview(try await project.git.overview(project.repositoryRoot)))
        } catch {
            throw EngineError("\(error)")
        }
    }

    func runGit(_ action: GitAction) async throws {
        let project = try requireProject()
        if let running = status.gitAction { throw EngineError("\(running.progressLabel.dropLast()) is still running.") }
        guard !merging else { throw EngineError("Wait for the merge to finish.") }
        if action == .pull, !activeRuns.isEmpty {
            throw EngineError("Pull after the running task finishes: it started from the current commit, and its merge must fast-forward.")
        }
        status.gitAction = action
        emit(.statusUpdated(status))
        let git = project.git
        let root = project.repositoryRoot
        Task {
            let outcome: (Bool, String)
            do { outcome = (true, try await git.perform(action, in: root)) } catch { outcome = (false, "\(error)") }
            await self.gitFinished(action, succeeded: outcome.0, message: outcome.1)
        }
    }

    private func gitFinished(_ action: GitAction, succeeded: Bool, message: String) async {
        status.gitAction = nil
        await refreshRepositoryStatus()
        try? await refreshGit()
        emit(.gitActionFinished(action: action, succeeded: succeeded, message: message))
    }
}
