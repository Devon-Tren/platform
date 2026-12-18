# AGENTS.md

Guide for coding agents working in this repository. `README.md` is the overview; `docs/guide.md` has the full product
description and `docs/development.md` the build, test and release details.

## What this is

Platform is a native macOS control plane for coding agents (Claude Code, Codex) on a local git repo:
plan → approve → each task in its own worktree (one at a time by default) → deterministic verification → review → merge.

## Layout

- `Platform/` — SwiftUI macOS app. It only sends `EngineCommand`s and renders `EngineEvent`s; no
  engine logic belongs here.
- `PlatformRemote/` — the iPhone remote. It compiles against PlatformKit only (its remote client in
  `PlatformKit/Remote`); the server is `RemoteServer` in PlatformEngine.
- `Packages/PlatformKit` — shared models, `EngineCommand`/`EngineEvent`, plan and report
  validators. Builds for macOS and iOS, so keep it free of macOS-only APIs.
- `Packages/PlatformEngine` — subprocesses, git, worktrees, ledger, agent adapters, verification,
  merge, the `Engine` actor and `LocalEngineClient` (macOS only), and the `platform` command line (`PlatformCLI`).

Swift 6.0 with `SWIFT_STRICT_CONCURRENCY: complete`; macOS 14 / iOS 17 deployment targets.

## Build and test

Run SwiftPM tests by package path:

```bash
swift test --package-path Packages/PlatformKit
PLATFORM_REQUIRE_AGENT_CLIS=1 swift test --package-path Packages/PlatformEngine
```

The end-to-end loop uses real CLIs and subscription quota; only point it at a disposable repo:

```bash
PLATFORM_E2E_REPO=/path/to/disposable/repo swift test --package-path Packages/PlatformEngine --filter EndToEnd
```

Parallel lanes with Claude Code and Codex side by side (disposable Node repo; see `LiveLanesTests`):

```bash
PLATFORM_E2E_LANES_REPO=/path/to/disposable/repo swift test --package-path Packages/PlatformEngine --filter LiveLanes
```

Build the macOS app:

```bash
xcodebuild -project Platform.xcodeproj -scheme Platform -configuration Debug build
```

`project.yml` is the source of the Xcode project. Whenever you add, remove or rename Swift files
in `Platform/` or `PlatformRemote/`, regenerate it with `xcodegen generate` (files inside the
packages are picked up by SwiftPM automatically). Do not hand-edit `Platform.xcodeproj`.

`PLATFORM_SUPPORT_DIR=/some/dir` points a build at a separate data folder instead of
`~/Library/Application Support/Platform`. `bash scripts/run.sh` builds the app, installs it in `/Applications` and opens it.

## Safeguards (do not weaken)

- **Plan approval.** Work runs only after the user approves a plan. One approval may run the whole
  plan, but the user is called back when a task fails after retries, review still has concerns (unless the plan
  merges as it goes and Autopilot `mergeOnPass`, on by default at the user's request, lets a change that passes
  every check merge once its review rounds are used up, its concerns posted and kept), or a merge can't be done.
- **Isolated worktrees.** Each task runs in its own git worktree. The "Tasks at once" setting (Autopilot,
  `PlanLanes.standard` = 3 by default, at most `PlanLanes.maximum` = 4, 1 = one at a time) runs tasks side by side only
  when their dependencies have merged and the files they are expected to change don't overlap (`PlanLanes`; a
  footprint nobody knows, from an older plan, holds nothing up). Merges stay one at a time and fast-forward only, and
  a candidate whose base is behind HEAD is replayed by the host, verified again and (with cross-review on) reviewed
  again before it merges. A replay that conflicts goes back to the AI that wrote it with its work kept and the
  conflicts marked (`GitManager.applyKeepingConflicts`); the host's commit check still rejects leftover markers.
  Stacking (Autopilot `stack`, `PlanLanes.stackBase`): a task whose only unfinished dependency has a candidate that
  passed verification may start on that candidate; `mergeTask` refuses any task whose dependencies haven't all merged
  (it would carry unmerged work onto the branch), and replays only the task's own commits (`rebaseCandidate(from:)`).
  When lanes would sit idle, `Engine.unblockWaiting` (Autopilot `unblock`) may narrow a waiting task's `dependsOn`:
  only unfinished dependencies, only when the lead and an AI of another provider both say, read-only, it isn't
  needed (`DependencyCheck.relaxed`), never to add one or change a task; with one AI it changes nothing.
- **Verification and review.** A task must pass the configured verification commands (build,
  typecheck, test, lint, gate command exiting 0) and then a cross-review before it can merge (with `mergeOnPass`, a
  review that still has concerns after `Engine.reviewRounds` rounds no longer holds a passing change; it never
  skips verification, and every round is still reviewed). A reviewer stopped by its usage limit hands the review to
  another AI with room, or the first review waits for the first one back (`Engine.reviewHandingOver`); a review cut
  short (`ReviewOutcome.cutShort`) runs once more. With cross-review on, a change no AI could review never merges by
  itself (`mergesWhenReady`), only when the user merges it or reviews it again (`Engine.reviewAgain`: checks and review
  again on the same commit, the agent not run again). A change
  replayed on newer work never merges on the review of the version before the replay: that review is cleared when the
  replay begins and the task stays verifying until it is reviewed again (a restart checks it again). When the re-review
  can't run (`Engine.holdUnreviewed`), its checks run again by themselves when a reviewer is back from its usage limit
  (`resumeChecks`, the agent not run again) or it waits for the user. A check that fails is run once more on the same
  commit before it counts (`VerificationEngine.worthRunningAgain`: it ran and exited non-zero, not a timeout or a
  cancel; never when the failed run left a tracked or untracked change, and only after the files it created, all
  ignored ones, are taken away, `VerificationEngine.removeCreated`, so the second run starts where the first did); one
  that passes then is flaky (`CommandResult.failedFirstLog`), still had to pass, and the reviewer is shown every failed
  run and judges whether the change could cause it. The baseline check re-runs a failure on the base the same way, so a
  flaky check never passes for a broken branch. No command is ever skipped.
- **Checks run in a sandbox.** Setup, verification, the Map'd gate, screenshot commands, the baseline check and the
  worker's `check` and `look` run code an agent wrote, so the host runs each inside `/usr/bin/sandbox-exec`
  (`CheckSandbox`, with `run`'s profile, `WorkerTools.sandboxProfile`), around the whole command: writes only the
  worktree (never its `.git` link), temporary folders and developer caches, never Platform's own folders (a screenshot
  command also its pictures folder), and of a Flutter SDK only its launcher's stamps and lock (`WorkerTools.flutterFiles`,
  rewritten every run, no code); no reads of credentials (`AgentSandbox.credentials`, keychains) or of what is in
  Platform's data folder beyond the worktree and its `tools/` helpers (contents only: Node resolves paths through the
  folders above the worktree); no SSH agent or Docker socket, no Launch Services or Apple Events. Network, per command
  (`CommandSpec.sandbox`, Settings › Commands, part of the approved configuration): setup reaches the internet,
  checks, the gate and screenshots reach only this Mac (no DNS). Why: an install needs its registry, and a dependency
  the change adds must install before its checks can pass; the checks are where the agent's code runs, and with no
  way out nothing it can read leaves the Mac (a credential list is never complete). The user may let a check reach the
  internet or set it Off (runs as the user); Xcode's macOS app tests default to Off (`runsMacTestsInXcode`): launchd
  starts their runner, which no sandbox follows and which never connects from inside one. The worker's `check` runs
  each check as verification does; inside Codex's sandbox, where another can't start, that one confines it. The
  re-run of a failed check (`worthRunningAgain`, `removeCreated`) and the baseline check run in the same sandbox.
- **Usage limits.** A run the CLI refused for its usage limit never uses up a try (`hitQuotaLimit`: the CLI's own
  report or its message). When every AI is at its limit (`everyAILimited`), nothing new starts and a stopped task waits
  for the first reset (`AgentTask.retryAfter`) instead of going back and forth between refused AIs. A refused run
  never ends a task's tries, not even one you retried after they ran out (`TaskAttempt.stoppedByUsageLimit`, which
  also reads refusals recorded before Platform knew the CLI's wording). Like an interrupted run, a refused run hands
  its unfinished work, the review it was answering and what it was told to the run that replaces it (`Engine.lastRun`),
  so a review round it cuts short stays a review round, with the AI that wrote the change, waiting for its reset.
  Who runs an attempt is decided as it starts (`Engine.startingWorker`): a first attempt you didn't assign is routed
  again (with Autopilot `shareWork`, to its route's second AI when the routed one is busy and the second free, or two
  of the plan's tasks ahead: `WorkSharing`, only to an AI with room), and any attempt moves off an AI at its usage limit or, with quota balancing, one whose fullest window would
  pass `QuotaPolicy.divertAt` before the task is done (`QuotaPolicy.startReason`, from what earlier attempts took,
  `TaskAttempt.quotaUsed`). Moving never lowers a model or an effort; an attempt answering a review or continuing an
  interrupted run stays with the AI that wrote the change (`Engine.staysWithAuthor`), and an AI you picked on the plan
  card (`AgentTask.workerPicked`; every task of a plan approved before picks were recorded, `ApprovedPlan.picksRecorded`)
  moves only at its limit. A run's usage is measured only from its own CLI report.
- **Read-only reviewers and consultations.** Reviewers, consulted teammates, the reviewer's brief before a task
  (`Autopilot.pairUp`, `Engine.teamNotes`), the dependency check (`Engine.unblockWaiting`), the diagnosis of a
  failed attempt before its retry (`Autopilot.diagnoseRetries`, `Engine.diagnoseFailure`) and Kimi Code's second read
  of a change while its checks run (`Autopilot.secondRead`, `Engine.secondRead`), all run in the reviewer role, read
  the diff/repo read-only; they never write files. The second read only gives the reviewer leads to check: it never
  decides a review, and nothing waits for it past its time limit. A diagnosis only informs the retry: it never changes the
  task, its checks or its tries, and one that can't be read leaves the retry as it was.
- **Local fast-forward merges.** Merges are fast-forward and local; merging never pushes.
- **Pushes need explicit confirmation.** Push always asks the user first. Never force-push.
  Pull is fast-forward only.
- **SSH-agent auth.** Network git uses the user's SSH agent and must never prompt for passwords.
- Host commits use `--no-verify` and `commit.gpgsign=false` so hooks or signing prompts can't hang a run.
- Never delete or skip tests to obtain a pass.

Agent CLI invocations (`Packages/PlatformEngine/Sources/PlatformEngine/Agents/`, pinned by
`EngineComponentTests`) must never gain:

- Claude Code: `--bare`, `--permission-mode bypassPermissions`, or any `--dangerously-*` flag, and every run keeps
  `--setting-sources ""` (the user's own settings would add folders and allow rules) and `--permission-prompts none`.
  Workers get `acceptEdits` with Read/Glob/Grep/Edit/Write; every other role gets `plan` mode and read-only tools.
  The one exception: a worker may get `Bash` limited to the host's own scripts (`WorkerTools`), which live in
  `~/Library/Caches/Platform/worker-tools/<run>/`, outside the worktree and every folder an agent or sandbox can
  write: exact `Bash(<path>)` rules for `check` and `look` (`RunCapabilities.isExact`), and `Bash(<path>)` plus
  `Bash(<path> *)` for `run` and `browse` only (`RunCapabilities.isHostScript`: an exact path in a run's own
  `worker-tools/<8 hex>/` folder, nothing else). `run` and `browse` execute everything inside
  `/usr/bin/sandbox-exec` (`WorkerTools.sandboxProfile`): writes only to the worktree (never its `.git` link),
  temporary folders and developer caches (never Platform's own); no reads of credentials (`.ssh`, `.gnupg`, cloud
  and GitHub logins, keychains, the agents' own logins) or of Platform's data beyond the worktree (and, for
  `browse`, the web helper and the run's pictures); network to this Mac only, with DNS denied; the child
  environment; a time limit; and their own process group, so nothing they start outlives them. `browse` opens
  only local pages and files in the repository, and its browser runs inside that sandbox. Never any other
  pattern, wildcard or command. Planners and workers may get Claude Code's `Task` tool (helpers with the same
  tools and limits; `RunCapabilities.mayUseHelpers`); no other role does.
- Codex: `--sandbox danger-full-access`, `--full-auto`, or `--dangerously-bypass-approvals-and-sandbox`.
  Workers get `workspace-write`; every other role gets `read-only`. Every run keeps `--ignore-user-config` and
  `--ignore-rules` (`CodexAdapter.isolation`, Codex 0.173 or newer): the user's `~/.codex/config.toml` would add MCP
  servers and plugins that run outside the sandbox (a Node REPL, a browser, computer use), a `notify` program and
  trusted folders (which let a repository's own `.codex/config.toml` add more), and `.rules` files let commands run
  outside the sandbox. Never `--trust`, `-p`/`--profile` or `--dangerously-bypass-hook-trust`. The login is still
  used; only the user's default model, effort and service tier are passed on (`CodexAdapter.userDefaults`).
- Kimi Code: `--yolo`, `-y`, `--auto` or any `--dangerously-*` flag. Its `--prompt` mode approves every tool call
  itself, so it always runs inside `AgentSandbox` (`/usr/bin/sandbox-exec` around the whole CLI: writes only temporary
  folders, its run folder and `~/.kimi-code`, never that folder's `config.toml` or `bin`, never the worker-tools
  folder; reads no credentials and none of Platform's data beyond its own folder, its run folder and the folder it works
  in) with the `--agent-file` that `KimiAdapter` writes: Read/Grep/Glob in every role, everything else denied; as a
  worker also Write/Edit, never Bash, and the sandbox also lets it write the task's worktree, never its `.git` link.
  It may take tasks (`AgentAdapters.workerAdapter(for:)`; Platform runs the checks) and plan, review and be consulted
  (`AgentAdapters.leadAdapter(for:)`), only ever in that sandbox, which in every role but worker lets it write nothing
  of the repository or worktree, with the read-only agent file. `AgentAdapters.adapter(for:)` (built-in adapters with
  their own sandbox and Platform's host scripts) must never return it. Its second read of a change
  (`Engine.secondRead`) goes through `chatAdapter(for:)` with the read-only agent file, `Engine.secondReaders` lists
  only AIs with no full adapter, and it never reads along on a change it reviews.
- Agents the user adds (`ProfileAdapter`): always launched in `AgentSandbox` like Kimi: writes only temporary folders,
  the run's folder and the profile's own settings folders (never the home folder, `~/Library` or a root-level folder),
  as a worker also the task's worktree (never its `.git` link); never the worker-tools folder; no credentials. They may
  take tasks (`workerAdapter(for:)`) with no host scripts (a sandbox can't start inside theirs; Platform runs the
  checks), and plan, review and be consulted (`leadAdapter(for:)`) in the same sandbox, which then lets them write
  nothing of the repository or worktree. Another AI reviews their work when one is installed.
  `AgentAdapters.adapter(for:)` must never return one, and Platform never adds one by itself: a known CLI found on
  this Mac (`KnownAgent`) is only offered until the user adds it.
- Inside `run` and the checks' sandbox, `swift` and `xcodebuild` are bash functions (`WorkerTools.toolPrelude`; a
  check that is `swift` or `xcodebuild` itself goes through them too, `CheckSandbox.dispatch`) that turn off their own
  sandboxes (package manifests, plugins, build scripts, macros) and code signing, because a sandbox can't start inside
  another; the sandbox around them still confines everything they do. `PLATFORM_OUTER_SANDBOX=1` tells Platform's
  helpers they are in it: Chrome starts with `--no-sandbox`, and the Xcode helper still runs iOS tests (and refuses a
  macOS app's, which can't run there). Platform's Xcode helper (`tools/xcode.sh` in its support
  folder, `XcodeHelper`) builds without signing into a per-worktree folder in the temporary folder, does the same only
  when it finds itself inside a sandbox, and takes iOS pictures on simulators in a device set of its own. **Start a
  SwiftUI App** (`XcodeStarter`) runs only in a repository with no checks and no active plan, never replaces a file,
  and the host commits only the files it wrote.
- Screenshot commands run like verification commands (the child environment, a time limit, the run's process group,
  so a dev server never outlives them, and the checks' sandbox). Platform's web helper lives in its support folder (`tools/web-screens.sh`),
  outside every folder an agent can write, uses a throwaway browser profile, and downloads nothing (a front end's
  dependencies come from setup commands). `look` is given to Claude Code workers only. A screenshot command is
  adopted after a merge only when that task brought it in (`Screenshots.Found.alreadyThere`), and setup never
  changes while a plan is active: a subfolder front end's install waits for the plan to finish.
- Web search and fetch only for the chat and planner roles (`RunCapabilities.mayResearch`); workers and reviewers
  never get them.
- Agents never commit, push, merge, branch or rebase; the host does every Git write.
- A review asking for changes goes back to the AI that wrote the change, for at most `Engine.reviewRounds` rounds
  that don't use up a retry; then the task waits for the user. Every round is verified and reviewed again before
  anything merges. A follow-up review converges (`ReviewValidator.Parsed.converging`): only an earlier issue still
  unfixed, a regression from the fix, or an unmet acceptance criterion blocks; other new concerns become follow-ups.
  Review issues keep IDs across rounds (`ReviewIssue`, `Parsed.recorded`): the fixer reports what it did about each
  (`TaskReport.resolutions`, evidence the reviewer checks), and the follow-up rules on each by ID (`IssueRuling`);
  one ruled not fixed blocks whatever the verdict says. The review being answered (`AgentTask.answering`) stays until
  a review rules on it: a fix that fails its checks is repaired and still answers it. Concerns still open on merged
  tasks go to the check of the finished plan (`Engine.openConcerns`); any still real become gaps in a follow-up plan,
  which waits for the user's approval like any plan.
- A setup command that fails, or a replay that conflicts, is an interruption (`TaskAttempt.Interruption`): retried
  by the same AI without using a try, after a backoff (`AgentTask.retryAfter`) during which other lanes keep going;
  after `Engine.interruptionRetries` in a row the task waits for the user and the tasks that don't depend on it
  carry on.
- A small job (`SmallJob`, a chat reply's `platform-job` block) is only ever a proposed one-task plan: nothing runs
  until the user approves it.
- Child processes get an allowlisted environment (`HOME`, `USER`, `LOGNAME`, `SHELL`, `TMPDIR`, `LANG`,
  `LC_ALL`, plus `PATH`; see `ShellEnvironment.passthroughVariables`). No API-key variables in
  subscription mode, and the environment is never logged.
- **iPhone remote** (`RemoteServer`, `RemoteStore`, `PlatformKit/Remote`). Off until the user turns it on in Settings ›
  Remote; nothing listens while it's off. Only phones paired with a QR code connect: the code is 32 random bytes, works
  once, expires after 10 minutes, and 5 wrong tries end it. Every connection is a Noise handshake (IKpsk1 to pair, IK
  after) and ChaCha20-Poly1305; the Mac's key is a 0600 file in a 0700 folder, never logged; keys, codes and payloads
  are never logged. Only local-network addresses get in (`RemoteServer.isLocalNetwork`: private, link-local and loopback ranges, or the
  subnet, at most a /16, of a Wi-Fi or Ethernet interface that macOS lists as hardware (`hardwareInterfaces`); never a VPN
  tunnel's or a virtual one's), and every command from a phone passes `EngineCommand.isRemoteAllowed` first: never push, git, terminals, settings, opening folders,
  importing or anything that reads files outside the board. A phone gets `RemoteEvents.forPhone` events only (no
  terminals, agent settings, other workspaces or config). No relay, account or cloud service.
- **Command line** (`ControlServer`, `ControlSocket`, the `platform` executable in `PlatformCLI`). Off until the user
  turns it on in Settings › Remote › Command line (`RemoteStore.Settings.commandLine`); nothing listens while it's off.
  A Unix socket in `<support>/control/` (folder 0700, socket 0600), never a network port; a connection whose peer
  isn't this user (`getpeereid`) is closed before anything is read. Code an AI wrote never reaches it: every sandbox
  Platform runs such code in denies connecting to that folder (`WorkerTools.sandboxProfile`, with or without the
  internet, and `AgentSandbox.profile`), Codex's own sandbox allows no local sockets, and Claude Code workers run no
  commands but the host's scripts (which run in that sandbox); `ControlServerTests` pins all of it. A connection is an
  engine client like a paired phone: commands pass `EngineCommand.isCommandLineAllowed` (the phone's list and opening a
  repository; never push, git, terminals, settings or imports) and it gets `RemoteEvents.forPhone` events only. Plans
  still wait for an approval; the command line sends one only when the user tells it to.
- Platform is for trusted repositories only.

## Design guidance

- Calm dark islands: the work (side bar, tabs, chat) sits on rounded islands over a darker desk (the title bar and
  the team rail); no status bar, its facts live in the title bar's status line and the rail's AI badges.
- Every colour comes from the live theme (`ThemeStore`, Settings › Appearance): three picks (base, structure,
  accent) and a contrast, worked out in OKLCH (`ThemePalette`). The default is slate islands, spruce structure and
  sea grass accent. Views read colours through `Palette` in `Platform/Theme.swift` and never hard-code one, except
  the fixed status colours (pass, warn, fail, sky), each AI's own colour (`Palette.agent`) and syntax hues. Keep the
  base dark (the theme clamps it) and small text at least 4.5:1 on cards (the theme checks it).
- The accent is for focus, the main action (filled, dark ink on it) and what's working; use it sparingly. Structure
  is for edges, the selected row and tab. Secondary labels stay sage.
- Executive, not playful: flat surfaces, no glows, no gold. The only gradients are the moving ones that mark work in
  progress (`Platform/Motion.swift`: the thinking shimmer, the composer's travelling edge, the title bar's working
  line); other movement is small (breathing badges, checks ticking in, a drawn merge tick, springs on panels) and
  everything stands still with Reduce Motion and in snapshots (`DebugSnapshots.stillFrames`).
- Checkboxes, pickers, segmented controls, spinners, tabs and confirmations are drawn by the app, because macOS
  ignores an app's accent colour when the user picked their own.
- The Dock icon follows the theme: while Platform runs (`AppIconPainter`, `NSApp.applicationIconImage`, set for the
  standard theme too, since the Dock may remember an older icon) and, kept in the Dock, while it's closed (the Dock
  tile plug-in `PlatformDockTile` shows the picture the painter leaves in `~/Library/Caches/Platform/dock/`, which no
  sandbox lets agent code write). Never change the app bundle. The shipped icon is made by `scripts/recolor-icon.swift` and `scripts/make-icon.swift`.
- Debug builds can snapshot their own window (`PLATFORM_SNAPSHOT_DIR`, `Platform/DebugSnapshots.swift`)
  to check layout without clicking; `bash scripts/screenshots.sh <folder>` does it quietly (no window on screen)
  and is the screenshot command Platform's own agents use. Snapshots use the standard theme unless
  `PLATFORM_THEME=<preset id>` picks another. Debug builds are `dev.platform.mac.debug`.

## Conventions

- `AgentProvider` is an open string ID; new agent CLIs plug in via adapters in PlatformEngine.
- JSON schemas are generated in code (`Schemas`); task IDs are `T1…Tn`.
- Prompts carry the project context from `PromptContext`, shaped to fit `Prompts.contextBudgetCharacters` (goals,
  constraints, decisions and contracts whole; merged work in full only for the task's dependencies, the active plan
  and recent tasks). `PROJECT.md` (`ProjectMarkdown`) stays the complete record. A prompt that can't be built
  (`PromptError`) is Platform's problem: the task stops before an attempt starts, and an attempt that recorded one
  (`TaskAttempt.promptNotBuilt`) never uses a try, is never diagnosed and says nothing about the AI.
- CLI fixtures live in `Packages/PlatformEngine/Tests/PlatformEngineTests/Fixtures/`.
- Keep `README.md` and `docs/guide.md` current when behaviour visible to users changes.
