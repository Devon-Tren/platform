# History

Notes from Platform's development: what was verified when, and how it differs from the original v1.0 spec.

## Status (2026-12-03)

Verified with real CLIs (Claude Code 2.1.335, Codex 0.173.0) on a disposable TypeScript repo, the
spec's MVP acceptance test: Claude plans 2 tasks → T1 runs on Claude, T2 on Codex, each in its own
worktree → build/typecheck/test/lint gate → fast-forward merge → T2's prompt carries T1's merged
work → relaunch keeps history, verification and usage. Fixtures for both CLIs are in
`Packages/PlatformEngine/Tests/PlatformEngineTests/Fixtures/`.

Parallel lanes verified with the same CLIs on a disposable Node repo (`LiveLanesTests`, two lanes): T1 on
Claude Code and T2 on Codex ran at the same time in their own worktrees, each was reviewed by the other AI,
and they merged one at a time. With approve-once, the second candidate was replayed on the first by the
host, verified and re-reviewed before it merged; with both candidates ready from the same commit and merged
by hand, the second was replayed, verified again and re-reviewed by Claude Code with T1's diff in front of
it. Each plan ended with Codex checking the merged work against the request (passed). About a minute per
plan. The scripted `ParallelLanesTests` cover the rest: a clash caught by the re-check, a real conflict run
again on top, approve-once with three tasks in two lanes, and a re-review sending a task back or waiting
for you.

Not verified:

- **Clicks and keys in the new layout.** The screen was locked, so the VS Code-style layout was
  checked from pictures the debug build draws of its own window (`PLATFORM_SNAPSHOT_DIR`, see
  `Platform/DebugSnapshots.swift`): chat, empty chat, project page, Source Control, a task's live log,
  the push confirmation, Settings → Agents and the welcome screen. Not tried by hand: buttons in the
  title bar, Return-to-send in the composer, the AI/model menu, drag and drop of files, rename fields.
- **Fetch, pull and push against a real hosted remote.** Tested against a local bare repository only.
- **Failure events from Codex** (`turn.failed`, `error`): no failing run was available to capture.
- **Chat streaming with Claude**: no captured run produced `text_delta` events, so live chat text is untested.
- **A re-review that rejects, or a replay that conflicts, with the real CLIs.** Both AIs approved every
  live run; those paths are covered by the scripted `ParallelLanesTests` only.
- **AI command requests** were run end to end with real Claude in the debug build (it asked to start a
  server, Platform ran it, fetched the page and Claude answered from the result); the request card's
  buttons were driven by the snapshot harness, not clicked by hand.

Look: a VS Code frame (title bar with a repository switcher, activity bar, side bar, status bar)
around ChatGPT/Claude-style chats. Black surfaces; lavender for structure and focus (the side panel's
edge, cards, the composer, the selected row's bar, the main action) while small text stays lavender-gray
so nothing glares; buttons are black with a lavender outline, no gradients or glows
(`Platform/Theme.swift`). The chat header shows where the chat lives (repository or General, then its
project), the AIs answering with their models, the message and file counts, and when it last moved. Not the spec's "Noir Gold". macOS ignores an app's accent colour
when the user has picked their own, so checkboxes, pickers, spinners, tabs and confirmations are
drawn by the app rather than AppKit.

- **Chats and projects** (⌘1). Any number of chats per repository. The side bar lists every
  repository's projects and chats and general chats', not only the open one's: those from elsewhere are
  tagged with where they live, and clicking one switches there with it open, so nothing seems to vanish
  when you move between repositories. With no repository open the side bar always shows chats. A project is a folder of chats
  with shared instructions, context files and default AIs (⋯ → New Project from Chat, or drag files
  onto the project page or the composer). Text files go into the prompt in full (5 MB each, 150k
  characters in all); other files are only named. Platform keeps its own copy of each file.
- **Several AIs in one chat.** The composer's AI menu picks which installed agents answer, in what
  order, and each one's model (read from `~/.claude/settings.json` and Codex's model cache). The
  first AI writes plans.
- **Source Control** (⌘3): branch and upstream, ahead/behind, changes, recent commits (unpushed
  ones marked), remotes, and Fetch / Pull / Push. Pull is fast-forward only; push never forces and
  asks first. Network git uses your SSH agent and never prompts for passwords.
- **Tasks** (⌘2): the active plan by status, and history. **Report card** at the top of the list: first-try
  rate, attempts per task, problems the checks and reviews stopped before merge, tasks recovered by a retry or
  repaired in place, plans corrected by their check, gaps the final check found, median time and tokens per
  task, a first-try trend across plans, and the same per plan and per AI. Each finished plan's summary in the
  chat ends with its own line ("first try 4/5 · 6 attempts · 1 problem stopped before merge · …").
  Tasks finished before Platform kept token records get theirs from their saved run results the next time
  the repository opens. **Plan timeline** below it: where the plan's time went. Each task's steps (setup, the AI
  writing, checks, review, merge) on one chart, long stretches when nothing ran shrunk to a labelled slice, and
  totals for elapsed, working and idle time, how much ran side by side, and how long each task waited to start or
  to merge. Point at a bar for its attempt and times. The engine records each step's start and end on the attempt
  (attempts from before then show as one bar).
- **Terminal** (⌘4): run commands and dev servers in the repository, as in a terminal: a login shell with
  your PATH, outside any agent sandbox, each command in its own process group so Stop ends everything it
  started. The repository's scripts (`npm run dev`, `cargo run`, `swift test`, …) and its configured commands
  are offered to run with one click. Output streams live (colour codes and progress redraws cleaned up, the
  last 5,000 lines kept), error lines are counted, and a local address a server prints (`localhost`,
  `127.0.0.1`, `*.localhost`) gets **Check**, which fetches it and shows the status, time and page title.
  Only local addresses can be fetched. Restart, Stop, Remove, and **Ask in Chat** (sends the command, its
  state and the end of its output to the chat). Everything stops when Platform quits.
- **The AIs can run commands too, with your yes.** Chat AIs are told how: they end a reply with a
  ```` ```platform-run ```` block (at most three) and one sentence saying why. Each shows as a card with
  **Run**, **Always Allow** and **Dismiss**; the repository's own verification and setup commands, and ones
  you allowed, run without asking. Platform runs them in the Terminal, waits for each to finish (or for a
  server to print its address, which it then fetches), posts a result card in the chat, and hands the exit
  status, what the address answered and the last lines of output back to the AI, which continues its
  answer. At most four rounds per message; requests can't be approved from the phone.
- **Artifacts** (⌘5): every HTML page, SVG, diagram and chart from every chat, newest first, in one
  gallery. Pages preview in a sandbox: inline scripts and styles only, no network requests (a
  Content-Security-Policy blocks them), nothing stored between views, links open in your browser. Source,
  Copy, Open in Browser and Save…, and a link back to the chat it came from. Code blocks of HTML in a
  reply have **Open in Artifacts**.

App icon: `Design/AppIcon-source.png`. `scripts/make-icon.swift` cuts it into the macOS sizes
(824 pt tile on Apple's 1024 grid) and a full-bleed iOS icon.

## Differences from the v1.0 spec

- `AgentProvider` is an open string ID instead of a closed `claude`/`codex` enum, so other agent
  CLIs can be connected (Settings → Agents). Kimi Code answers and is consulted in chats, takes tasks, and in a
  plan reads each change while its checks run for the reviewer to weigh (its notes decide nothing). Its headless
  mode approves every tool call itself and has no sandbox, so Platform brings one: Kimi always runs inside a macOS
  sandbox (`sandbox-exec`) that can write only temporary folders, its own folder (not its settings or program) and,
  on a task, that task's worktree (not its `.git` link), and can't read SSH, cloud, GitHub or other agents' logins.
  Its agent file allows reading and searching, and on a task editing files; never commands. Since December 2026 it
  plans and reviews too, read-only in the same sandbox, like every agent you add.
- `Ledger.plans` / `tasks` are ordered arrays, and `workerModels` is `[String: String]`.
- `EngineEvent.snapshot` carries one `EngineSnapshot` (ledger, config, chat, proposed plan, status).
- Schemas are generated in code (`Schemas`), so the planner's `agent` enum lists only usable agents.
- The planner prompt states that IDs must be `T1…Tn`; real Codex output used `1`, `2` without it.
- `Subprocess` uses `POSIX_SPAWN_SETSID` (new session and group), not just a new group.
- Executables resolve through an interactive login shell when a plain login shell cannot see them
  (nvm sets PATH in `~/.zshrc`).
- Host commits use `--no-verify` and `commit.gpgsign=false`, so a hook or signing prompt cannot hang a run.
- A proposal that would change an existing decision or contract is skipped and reported in chat;
  there is no approve-at-merge dialog yet.
- `LocalEngineClient` lives in `PlatformEngine`, not the app target.

## Added beyond the spec

Retry a failed task with its failure and log tail in the next prompt · reject a candidate ·
commands auto-detected from `package.json` / `Package.swift` (also nested packages) / Xcode projects (below) / `Cargo.toml` / `go.mod` /
Python (`pyproject.toml`, `setup.py`, `requirements.txt`: a `.venv` set up with uv or pip when `.venv` is ignored,
then ruff and pytest when configured, otherwise a syntax check that writes nothing) / a Makefile's build, test,
lint and check targets / a web front end in a subfolder (`web/`, `apps/web/`, a Python service's `simulator-ui/`)
that nothing at the top installs: its own install and build, typecheck, test and lint scripts, run from the top with
`npm --prefix`, `pnpm --dir` or `yarn --cwd`; a repository opened with no commands is looked at again, and a plan blocked for lack of
checks offers **Find Checks** · a plan waiting for approval is kept in the project's folder, so quitting, updating
or switching repositories doesn't lose it ·
per-agent login and version checks · notifications and a Dock badge when something needs you ·
recent repositories and reopen-last on launch · optional manual start of each task ·
a configurable Map'd command gate (exit 0 passes).
