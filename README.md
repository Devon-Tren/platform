# Platform

**Your coding agents, working as one team.** Platform is a native Mac app that runs the coding agents you already use
(Claude Code, Codex, Gemini CLI, Kimi Code, or any agent CLI you plug in) together on your own git repository. You
describe what you want and an AI drafts a plan. Nothing runs until you approve it. Each task then gets its own git
worktree, your repository's own checks must pass, a different AI reviews the change, and the AI that wrote it fixes what
the reviewer found. Only then does Platform merge it, locally, with a fast-forward. It never pushes without asking.

[Download](https://github.com/Devon-Tren/platform/releases/latest) · [What's new](CHANGELOG.md) ·
[Guide](docs/guide.md) · [Security](SECURITY.md) · [Contributing](CONTRIBUTING.md) · MIT [license](LICENSE)

![A proposed plan: three tasks, each routed to the AI best at that kind of work](docs/images/plan.png)

## Why a team beats one agent

One agent grading its own work misses things. On a real app built with Platform (6 plans, 60 tasks, all merged):

| What happened | Tasks |
|---|---|
| The first version an AI handed in was fine | 17 |
| Only interrupted (a usage limit or a setup hiccup), then finished | 10 |
| **The other AI's review or the repository's own tests found a real problem, fixed before anything merged** | **33** |

With one agent working alone, more than half of those changes would have reached the branch with a problem in them.
The AIs also hit their usage limits 26 times mid-plan. Each time the work moved to another AI or waited for the reset,
and no task was lost.

| | One agent in a terminal | Platform |
|---|---|---|
| **Plan** | Starts changing files right away | Drafted, checked by a second AI, and run only after you approve it |
| **Isolation** | Your working copy | A git worktree per task, up to four side by side |
| **Checks** | When the agent remembers | Your build, typecheck, test and lint must pass, in a sandbox, before anything merges |
| **Review** | Its own | A different AI, with every issue tracked until it's fixed |
| **Usage limits** | Work stops | The task moves to an AI with room, or waits for the reset |
| **Git** | The agent runs git | Platform makes every commit and merge; agents never touch git |

## Plug in any agent

| Agent | How it runs | What it can do |
|---|---|---|
| Claude Code, Codex | Built in, in their own sandboxes, with Platform's tools for running checks and commands | Plan, work, review, chat |
| Kimi Code | Built in, inside Platform's macOS sandbox | Plan, work (edits files, runs no commands), review, chat |
| Gemini CLI, Qwen Code, Cursor Agent, OpenCode, Goose | Found on your Mac and added with one click, inside Platform's sandbox | Plan, work, review, chat |
| Any other agent CLI | **Settings → Agents → Add an agent**: a name and a command, inside Platform's sandbox | Plan, work, review, chat |

Then choose who does what, or let Platform choose:

- **You pick.** In **Delegation**, each kind of work (features, architecture, debugging, refactors, tests, interface,
  docs, quick edits) goes to the agent, model and thinking effort you choose, with a second AI to take over. You can also
  change who runs any task on the plan card before you approve it.
- **Platform picks.** It starts from a routing built from what's installed, shares work with a free agent when the
  routed one is busy, and moves a kind of work to the AI that has been passing it in your repository.
- **Teamwork.** With two or more agents, a different one reviews every change. With one, it reviews its own work in a
  separate, read-only run.

![Delegation: each kind of work goes to an AI, model and effort, with a second AI to take over](docs/images/delegation.png)

## An editor with the team beside it

Platform works like a code editor, set on calm dark islands: an explorer with your files and their git status, tabs
(a single click previews, a double click keeps the tab), and the chat docked beside whatever is open. The team sits
on the window's edge, each AI as a badge that breathes while it works; click one for what it's doing and how much
room it has left this week. **Home** briefs you on the repository: what needs you, what's running (its checks ticking
in), and what finished while you were away. The keys you know from VS Code work: ⌘P goes to a file, chat or task;
⇧⌘P lists every command; ⇧⌘F searches the repository's files; ⌃G goes to a line; ⌘W, ⇧⌘T and ⌃⇥ close, reopen and
switch tabs. Each repository reopens with the tabs you left it with.

![Home: what needs you, what the team is running with its checks ticking in, and what merged](docs/images/home.png)

- **Point at code.** Click a line number (shift-click for a range), then **Ask** or **Change…**: the lines go into the
  chat with their path.
- **Small steps, not one giant change.** A small request comes back as a one-task job you approve in a click. Its card
  stays in the chat and shows the work live: who is on it, the checks, the other AI's review, the diff and screenshots,
  then **Merge**. Bigger work starts with its first visible step, and the AI says what it would do next.
- **Start a file, then say what it's for.** **New File** in the explorer opens a tab for a file that doesn't exist yet;
  the chat bar at the bottom of every file takes "in this file, …" or "make this file for …", and the change comes
  back as a small job.
- **Your colours.** Settings › Appearance has five schemes (spruce and sea grass by default) or a colour wheel for
  each of three picks: base, structure and accent, plus contrast. Everything else is worked out from them, the app
  repaints as you pick, and the Dock icon keeps your colours even while Platform is closed.
- **Long chats stay easy.** Long messages you paste fold to their start, and when you scroll up a round arrow takes you
  back to the newest message.
- **Artifacts beside the chat.** A page, diagram or chart an AI makes opens in a tab next to the conversation, and the
  AI asks what you would change. Mockups of an app show inside an iPhone, iPad, Mac window or browser, like a
  simulator, in any chat (a general chat too), and a revised version replaces the old one in place.

## How a plan runs

```mermaid
flowchart LR
  A[You ask] --> B[An AI drafts a plan] --> C[A second AI checks it] --> D{You approve}
  D --> E[Each task in its own worktree] --> F[Your checks must pass] --> G[Another AI reviews]
  G -- changes requested --> E
  G -- approved --> H[Fast-forward merge on your Mac]
```

Approve once and the whole plan runs: each task that passes merges, and the next one starts. Platform calls you back
only when a task fails after its retries, a review still has concerns, or a merge can't be done. Before a retry, another
AI reads why the attempt failed. When the plan is done, an AI compares the result with what you asked for and drafts a
follow-up plan for anything missing, which also waits for your approval. The [guide](docs/guide.md) covers all of it.

## Install

1. **Get Platform.** Download the latest `Platform-<version>.zip` from
   [Releases](https://github.com/Devon-Tren/platform/releases/latest), unzip it and drag **Platform** to Applications.
   It's signed with a Developer ID and notarized by Apple, so it opens without a warning. macOS 14 or newer, Apple
   silicon or Intel. Each zip has its SHA-256 beside it.

   Or build it from source with one command (needs Xcode with Swift 6), which installs **Platform** in Applications
   and opens it:

   ```bash
   git clone https://github.com/Devon-Tren/platform.git && cd platform && bash scripts/run.sh
   ```
2. **Have at least one agent CLI installed and signed in**, such as [Claude Code](https://docs.anthropic.com/en/docs/claude-code),
   [Codex](https://github.com/openai/codex) (0.173 or newer), Gemini CLI, Kimi Code, Qwen Code, Cursor Agent, OpenCode or
   Goose. Platform uses your own subscriptions and logins and never asks for API keys.
3. **Open a repository you trust and ask for something.** The welcome screen shows which agents are ready and offers
   any it found on your Mac.

![The welcome screen lists the agents that are ready](docs/images/welcome.png)

## What keeps your Mac safe

- **You approve every plan.** Nothing changes until you do.
- **Agents never touch git.** Each task runs in its own worktree; Platform makes every commit and merge, merges only by
  fast-forward on this Mac, and asks before every push. It never force-pushes.
- **Every agent is confined.** Claude Code and Codex run in their own sandboxes, read-only in every role but a task's
  worker, without your personal setup for them. Every other agent always runs inside a macOS sandbox that can change
  only a task's own worktree when it works on one, nothing at all when it plans or reviews, and never reads your keys or
  logins.
- **No secrets in the environment.** Agents get an allowlisted environment with no API-key variables, and nothing logs
  prompts, keys or the environment.
- **Checks run in a sandbox too.** Your setup, build, test and lint commands run code an agent wrote, so they write only
  the task's worktree, temporary folders and build caches, read none of your keys, and reach only this Mac unless you
  allow more. Installs may reach the internet. Xcode's macOS app tests are the exception: macOS starts their runner
  outside any sandbox.

- **The command line is yours alone.** `platform` (Settings › Remote › Command line, off until you turn it on) lets
  scripts and a Claude Code session you steer from your phone ask, plan, approve and merge. Only programs you run get
  in: checks and agents working in Platform can't reach it.

Use Platform with repositories you trust. [SECURITY.md](SECURITY.md) has the details and how to report a problem.

## More

- [Guide](docs/guide.md): everything the engine decides on its own, agents and their sandboxes, macOS and iOS apps,
  importing from Claude Code or Codex, the iPhone remote, the `platform` command line, GitHub, rich replies, and why
  Platform isn't on the Mac App Store.
- [Development](docs/development.md): building from source, tests, logs, diagnostics, releases and the code's layout.
- [Changelog](CHANGELOG.md): what changed in each version.
- [History](docs/history.md): what was verified when, and how Platform differs from its original spec.
