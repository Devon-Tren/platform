# Contributing to Platform

Thanks for helping. Platform runs AI coding agents on people's own repositories, so the bar is correctness and
safety first, features second.

## Before you start

- Open an issue for anything larger than a small fix, so we can agree on the approach before you build it.
- Read [AGENTS.md](AGENTS.md). It is written for coding agents but is the best map of the code, and its
  **Safeguards** section lists the rules no change may weaken (plan approval, isolated worktrees, read-only
  reviewers, sandboxed agents, no pushes without asking, the allowlisted environment and so on). A pull request that
  loosens one of them won't be merged, however useful the feature.
- Security problems go through [SECURITY.md](SECURITY.md), not a public issue.

## Setting up

You need macOS 14 or newer and Xcode with Swift 6 (the packages use `swift-tools-version: 6.0` and complete strict
concurrency checking). [XcodeGen](https://github.com/yonaskolb/XcodeGen) regenerates the Xcode project.

```bash
git clone https://github.com/Devon-Tren/platform.git
cd platform
bash scripts/run.sh            # builds, installs to /Applications and opens it
```

`PLATFORM_SUPPORT_DIR=/some/dir` gives a build its own data folder, so a development build never touches the
projects, chats and settings of the Platform you use day to day. Debug builds also use their own bundle identifier
(`dev.platform.mac.debug`).

## Layout

| Folder | What lives there |
|---|---|
| `Platform/` | The SwiftUI macOS app. It only sends `EngineCommand`s and renders `EngineEvent`s; no engine logic. |
| `PlatformRemote/` | The iPhone remote. Compiles against PlatformKit only. |
| `Packages/PlatformKit` | Shared models, commands and events, plan and report validators. Builds for macOS and iOS. |
| `Packages/PlatformEngine` | Subprocesses, git, worktrees, the ledger, agent adapters, sandboxes, verification, merging. |

`project.yml` is the source of the Xcode project: after adding, removing or renaming Swift files in `Platform/` or
`PlatformRemote/`, run `xcodegen generate`. Never hand-edit `Platform.xcodeproj`. Files inside the packages are
picked up by SwiftPM by themselves.

## Tests

```bash
swift test --package-path Packages/PlatformKit
swift test --package-path Packages/PlatformEngine
xcodebuild -project Platform.xcodeproj -scheme Platform -configuration Debug build
```

The engine tests use real git, real `sandbox-exec` and scripted stand-ins for the agent CLIs, so they need no
accounts and cost nothing. `PLATFORM_REQUIRE_AGENT_CLIS=1` also checks that the real CLIs on your Mac are found.
The live tests (`PLATFORM_E2E_REPO`, `PLATFORM_E2E_LANES_REPO`, `PLATFORM_LIVE_KIMI`) run real agents and use your
subscription; only point them at a disposable repository.

Every change comes with tests. Never delete, skip or loosen a test to get a pass; if a test is wrong, say why in the
pull request.

## Adding an agent CLI

`AgentProvider` is an open string ID. A new CLI plugs in through an adapter in
`Packages/PlatformEngine/Sources/PlatformEngine/Agents/`, or, with no code at all, through **Settings → Agents → Add
an agent** (a CLI in `KnownAgent` is offered there with one click when it's on the Mac, with its preset). An agent
that can't be confined by its own flags (it approves its own tool calls) runs only inside `AgentSandbox`, which lets
it write a task's worktree as a worker and nothing of the repository in every other role; it may take tasks
(`AgentAdapters.workerAdapter(for:)`) and plan and review (`AgentAdapters.leadAdapter(for:)`), but
`AgentAdapters.adapter(for:)`, which gives Platform's host scripts, must never return it. `EngineComponentTests` pins every CLI's flags; update those pins
deliberately, never to make a test pass.

## Pull requests

- Keep each pull request to one change, with a message that says what users will notice.
- Update `README.md` and `docs/guide.md` when behaviour people can see changes, and `AGENTS.md` when a safeguard or convention does.
- Follow the design guidance in AGENTS.md: black surfaces, lavender for structure and focus, no gold, colours only
  in `Platform/Theme.swift`.
- Keep personal details out of code, tests and fixtures: no real names, emails, paths from your own Mac or
  project names. Use `/Users/someone` and made-up projects.
- CI runs the package tests and a Debug build on every pull request.

By contributing you agree that your work is released under the [MIT License](LICENSE).
