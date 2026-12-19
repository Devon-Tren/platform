# Changelog

What changed in each version of Platform. Downloads are on
[Releases](https://github.com/Devon-Tren/platform/releases).

## 0.2.0 (2026-12-18)

The first signed and notarized download: built for Apple silicon and Intel, it opens on any Mac with macOS 14 or newer
without a warning.

### An editor with the team beside it

- **Explorer and tabs.** Your files with their git status, file-type icons and a filter. Files open in VS Code-style
  tabs (a single click previews, a double click keeps the tab), coloured, with line numbers.
- **The chat docks beside what's open** (⌥⌘B), and fills the window when no tab is open.
- **Point at code.** Click a line number (shift-click for a range), then **Ask** or **Change…**.
- **The keys you know from VS Code:** ⌘P goes to a file, chat or task; ⇧⌘P lists every command; ⇧⌘F searches the
  repository's files; ⌃G goes to a line; ⌘W, ⇧⌘T and ⌃⇥ close, reopen and switch tabs. Each repository reopens with
  the tabs you left it with.
- **Small jobs from the chat.** A small request comes back as a one-task job you approve in a click. Its card follows
  the work live (checks, the other AI's review, the diff, screenshots) up to **Merge**.
- **New File** (⌥⌘N): name a file that doesn't exist yet, then tell the chat bar under it what it's for. The file
  appears once the job passes its checks and review and you merge it.
- **Artifacts beside the chat.** Pages, diagrams and charts open in a tab next to the conversation. App mockups show
  inside an iPhone, iPad, Mac window or browser, and a revised version replaces the old one in place.

### A calmer look, in your colours

- Rounded islands over a darker desk, a team rail with a badge per AI that breathes while it works, and a title bar
  that says what's running.
- **Home** briefs you on the repository: what needs you, what's running with its checks ticking in, and what finished
  while you were away.
- **Settings › Appearance:** five schemes (spruce and sea grass by default) or your own base, structure and accent,
  plus contrast. The app repaints as you pick, and the Dock icon follows your colours, even while Platform is closed.
- Movement stays small (a shimmer on what an AI is writing, checks ticking in, a drawn merge tick) and stops with
  Reduce Motion.

### Chat

- Long messages you send fold to their start, with **Show all** and **Copy**, so a pasted spec stays quick.
- Scroll up and a round arrow takes you back to the newest message; new replies no longer pull you down while you
  read.
- A chat opens at its newest message.

### Any agent, any role

- Every agent Platform can run now plans, works, reviews and chats. Kimi Code and agents you add still run inside
  Platform's macOS sandbox.
- Gemini CLI, Qwen Code, Cursor Agent, OpenCode and Goose found on your Mac are offered in Settings › Agents with one
  click. Platform never adds one by itself.

### The `platform` command line

- Drive Platform from Terminal, a script or a Claude Code session you steer from your phone: `status`, `open`, `ask`,
  `plan`, `approve`, `reject`, `merge`, `retry`, `cancel`, `stop` and `watch`. Off until you turn it on in Settings ›
  Remote › Command line. It's a Unix socket only you can reach, and code an AI wrote can't connect to it.

### Safety

- **Checks run in a sandbox.** Setup, build, test, lint and screenshot commands write only the task's worktree,
  temporary folders and build caches, read none of your keys, and reach only this Mac unless you allow more.
- Flutter projects' checks work inside that sandbox.

### Fixes

- Commits you make on the branch while a plan runs no longer stall it: a task waiting to merge takes them in, then is
  checked and reviewed again.
- An agent CLI that updates itself mid-plan is checked again before it's called unusable, instead of staying unusable
  until a relaunch.
- A review cut short (a time limit, a dropped connection) runs once more, and a change no AI could review can be
  reviewed again from its task page.
- The dev server never gets a port Chrome refuses.

## 0.1.0 (2026-12-12)

The first public version: plans you approve, a worktree per task, your checks, cross-review by a second AI, and local
fast-forward merges, with Claude Code, Codex and Kimi Code. Built from source only.
