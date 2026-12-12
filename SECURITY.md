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
  planning or reviewing;
- anything committing, merging or pushing without the host doing it, a push without your confirmation, or a
  force-push;
- a process an agent starts outliving its run, or escaping the `run`/`browse` sandbox;
- API keys or other secrets reaching a child process's environment, or prompts, keys or the environment being logged;
- the iPhone remote accepting a phone that wasn't paired, a connection from outside the local network, or a command
  outside `EngineCommand.isRemoteAllowed`.

[AGENTS.md](AGENTS.md) (**Safeguards**) and the README (**Agents**, **What agents can do**) describe each of these
limits in full.

## Known limits

- **Checks run as you.** To verify a change, Platform runs the repository's setup, build, test and lint commands
  with your permissions, outside the agents' sandbox (with the allowlisted environment, a time limit and their own
  process group). Those commands run code an agent just wrote, so an agent that writes a harmful test could reach
  what you can. Use Platform on repositories you trust, with agents you trust, and keep plan approval on.
- **Untrusted repositories** are out of scope: their own commands run as you, just as they would if you ran them.

## Out of scope

- What an agent's own service does with the code and prompts you send it; that is between you and that provider.
- Agents you add yourself with arguments that turn off their own safety features. Platform still runs them in its
  sandbox, but what they do inside it is up to them.

## Supported versions

Only the latest release gets security fixes.
