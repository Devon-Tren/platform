# Security

Platform runs AI coding agents with access to your repositories, so security reports are welcome and taken
seriously.

## Reporting a vulnerability

Please report privately: on GitHub, open the repository's **Security** tab and choose **Report a vulnerability**.
Don't open a public issue or pull request for a vulnerability. Include what you did, what happened, what you
expected, and the versions of Platform, macOS and the agent CLI involved. You'll get an answer within a week, and
credit in the release notes if you want it.

## What counts

Anything that lets an agent, a repository or a network peer do more than Platform promises, for example:

- an agent writing outside its task's worktree, temporary folders and its own settings, or writing a worktree's
  `.git` link;
- an agent reading SSH or GPG keys, cloud, GitHub or Docker logins, another agent's login, or Platform's own data;
- a reviewer, planner or consulted agent changing files (they are read-only), or Kimi Code or an agent you added
  writing anything of the repository while it plans or reviews;
- anything committing, merging or pushing without the host doing it, a push without your confirmation, or a
  force-push;
- a process an agent starts outliving its run, or escaping the `run`/`browse` sandbox;
- a setup, verification, gate or screenshot command running in the checks' sandbox (anything but a command set to
  Off) writing outside the worktree, temporary folders and build caches, reading credentials or Platform's data,
  reaching an SSH agent or Docker, or, where it should reach only this Mac, the internet;
- API keys or other secrets reaching a child process's environment, or prompts, keys or the environment being logged;
- the iPhone remote accepting a phone that wasn't paired, a connection from outside the local network, or a command
  outside `EngineCommand.isRemoteAllowed`.

[AGENTS.md](AGENTS.md) (**Safeguards**) and the [guide](docs/guide.md) (**Agents**, **What agents can do**) describe each of these
limits in full.

## Known limits

- **Checks run in a sandbox, with gaps.** The repository's setup, build, test, lint and screenshot commands run
  code an agent just wrote, so they run in a macOS sandbox (`sandbox-exec`): they write only the worktree,
  temporary folders and build caches, read no credentials and nothing of Platform's but the worktree, and reach no
  SSH agent or Docker. What it doesn't cover:
  - **Setup reaches the internet.** An install runs the repository's own install scripts (`postinstall`,
    `setup.py`), which an agent can change. They can't read your keys, but they can send what the sandbox lets them
    read (the repository, files outside the credential folders such as shell history) and download code into the
    worktree. Checks reach only this Mac, unless you allow one the internet.
  - **Some commands run as you.** Xcode's tests of a macOS app run outside the sandbox by default (macOS starts
    their test runner through launchd, which no sandbox follows), and so does any command you set to Off. An iOS
    app's tests run on the simulator, which macOS starts outside the sandbox too.
  - **Caches are shared.** Build caches stay writable so builds stay fast, so a check could leave something in one
    (npm's, Cargo's, Go's) that a later build outside Platform picks up.
  - **The sandbox allows by default** and denies what it lists (Launch Services, Apple Events, the SSH and GPG
    agents and Docker among them): a command could still ask some other service that runs outside it to act for it.
    Use Platform on repositories you trust, with agents you trust, and keep plan approval on.
- **Untrusted repositories** are out of scope: their own commands run as you, just as they would if you ran them.

## Out of scope

- What an agent's own service does with the code and prompts you send it; that is between you and that provider.
- Agents you add yourself with arguments that turn off their own safety features. Platform still runs them in its
  sandbox, but what they do inside it is up to them.

## Supported versions

Only the latest release gets security fixes.
