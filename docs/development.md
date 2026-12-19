# Developing Platform

Building, testing and releasing Platform. [CONTRIBUTING.md](../CONTRIBUTING.md) has the rules for changes.

## Build from source

You need Xcode with Swift 6 and [XcodeGen](https://github.com/yonaskolb/XcodeGen) if you change the project.

```bash
git clone https://github.com/Devon-Tren/platform.git
cd platform
bash scripts/run.sh
```

This builds Platform, installs it as `/Applications/Platform.app` (or `~/Applications` when `/Applications` needs a
password) and opens it, so Spotlight, Launchpad and Finder find it. Running it again replaces that copy with the new
build; it never replaces a different app with the same name. A plan that was running carries on in the new build
from where the old one stopped.

Tests:

```bash
cd Packages/PlatformKit && swift test
cd Packages/PlatformEngine && PLATFORM_REQUIRE_AGENT_CLIS=1 swift test
```

The full loop against real CLIs (uses subscription quota; point it at a disposable repo):

```bash
cd Packages/PlatformEngine && PLATFORM_E2E_REPO=/path/to/disposable/repo swift test --filter EndToEnd
```

Parallel lanes with Claude Code and Codex side by side (a disposable Node repository whose `npm test` runs
`node --test`, with a lint script and a committed package-lock.json):

```bash
cd Packages/PlatformEngine && PLATFORM_E2E_LANES_REPO=/path/to/disposable/repo swift test --filter LiveLanes
```

Logs: the engine writes to the unified log (subsystem `dev.platform.mac`; categories `engine`, `scheduler`,
`tasks`, `agents`, `durability`, `merge`, `app`): which task started, each step's length and outcome, retries,
resumes, reaped processes, merges, hangs and unexpected exits. Never prompts, file contents or the environment.
(`/usr/bin/log`, because zsh has a `log` command of its own.)

```bash
/usr/bin/log stream --predicate 'subsystem == "dev.platform.mac"' --level info
```

Each step is also a signpost interval, so Instruments' Points of Interest shows a plan's setup, agent, checks,
review and merge steps on its timeline.

Crashes and hangs: **Settings → Diagnostics** shows Platform's own health, kept on this Mac and sent nowhere. Each
run leaves a record that a clean quit removes, so the next launch knows when a run crashed, was force-quit or lost
power (and whether the window had stopped responding first), and says so once. A watchdog notes every time the
main thread doesn't respond for a second or more. The page also counts the crash and hang reports macOS wrote
about Platform (with a button to show them) and saves MetricKit's diagnostic payloads when it delivers them.
**Export Diagnostics…** writes a zip of those records, the crash reports from the last 30 days and Platform's log
from the last day (no projects, chats, prompts or file contents) for you to send on if you choose.

`project.yml` is the source of the Xcode project (`xcodegen generate`).
`PLATFORM_SUPPORT_DIR=/some/dir` points a build at a separate data folder instead of
`~/Library/Application Support/Platform`.

## Releases

`scripts/run.sh` signs ad hoc, which is enough for this Mac. A copy other Macs open without a Gatekeeper warning
comes from `scripts/release.sh`. It builds for both Apple silicon and Intel and signs with your Developer ID (hardened
runtime, secure timestamp). It then notarizes with Apple, staples the ticket and checks the result with Gatekeeper.
The finished app is zipped with a SHA-256 in `.build/release/`. It needs an Apple Developer Program membership, a
"Developer ID Application" certificate in your keychain, and notary credentials stored once with
`xcrun notarytool store-credentials` (the top of the script has the steps). It releases only a clean, committed tree.

```bash
PLATFORM_SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" PLATFORM_NOTARY_PROFILE=platform-notary bash scripts/release.sh
```

`--publish` then puts the zip and its SHA-256 on a draft GitHub release (`v<version>`) for you to check and publish
on GitHub. Its notes are that version's section of `CHANGELOG.md` (`## 0.2.0 (date)`), or generated from the commits
when there is none. The commit must be pushed, and each version is released once: raise `MARKETING_VERSION` and
`CURRENT_PROJECT_VERSION` in `project.yml` and add the version to `CHANGELOG.md` first.

If Xcode's **+ › Developer ID Application** says only the Account Holder can do it (Xcode can hold on to a team's
details from before the membership was paid), make the certificate at developer.apple.com › Certificates instead,
from a certificate signing request whose key is in your login keychain.

`bash scripts/release.sh --check` runs every step that doesn't need Apple, signing ad hoc. It checks the signature,
the hardened runtime, the entitlements and both architectures, so the pipeline can be tried before you join the
program. Platform doesn't update itself yet.

## Layout

- `Packages/PlatformKit` — models, `EngineCommand`/`EngineEvent`, plan and report validators (macOS + iOS).
- `Packages/PlatformEngine` — subprocesses, git, worktrees, ledger, adapters, verification, merge, the `Engine` actor (macOS).
- `Platform/` — SwiftUI Mac app. It only sends commands and renders events.
- `PlatformRemote/` — the iPhone remote (iOS 17), built on PlatformKit's remote client. See [iPhone remote](guide.md#iphone-remote).
