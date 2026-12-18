# Platform guide

Everything Platform does, in detail. The [README](../README.md) has the short version.

## The engine's own judgment (autopilot)

Platform is not only a dashboard of agents; between your approvals the engine decides things itself.

- **Small jobs straight from the chat.** Ask for a small, clear change (a fix, a tweak, a small test) and the AI
  that answers proposes it as a **small job**: a one-task plan card, checked and routed like any plan, with no
  separate planning round. Approve it with one tap; the worker makes the change in its own worktree and it is
  verified and cross-reviewed before it merges. Bigger work still gets a full plan.
- **Approve once.** Ask for work in a chat; the orchestrator answers, drafts a plan and routes each task
  to an AI, model and effort. The plan card shows who runs each task (click to change it) and the order.
  With "Merge each task as it passes" (on by default, remembered), one approval runs the whole plan:
  each task runs in its own worktree, must pass the verification commands and its review, is merged
  (fast-forward, local, never pushed), and the next starts. You're called back only when a task fails
  after its retries, its reviewer still has concerns, or a merge can't be done. Turn the option off to
  merge every task yourself.
  After the last merge, the plan's chat reports the time since approval and each AI's token totals
  from worker and reviewer runs, including retries. Counts with missing usage are marked partial or unavailable.

- **Delegation by kind of work.** The planner labels each task `implementation`, `architecture`,
  `bugfix`, `refactor`, `tests`, `ui`, `docs` or `quick`, and a routing table (composer →
  Delegation, or Settings → Delegation) sends each kind to an AI, model and thinking effort, with a
  fallback AI. The recommended table, built from what is installed: heavy code generation → Claude
  Opus (high); architecture and system design → Codex Astra (extra high); debugging → Codex Sol;
  interface work → Codex Terra; tests, refactors and docs → Claude Sonnet; quick edits → Haiku or Luna.
- **Both AIs share a plan.** Most work is feature work, routed to Claude, so on its own the table would leave Codex
  idle. A task you didn't assign on the plan card goes to its route's second AI as it starts for the first time when
  the routed AI is already working on another task and the second is free, or has already started two more of the
  plan's tasks than the second; the chat says which and why. Only to an AI with room for the task (one quota balancing
  wouldn't move it straight back from), never at a lower effort, and never against a route the repository's record
  already changed. The routed AI then reviews it. When both AIs of a route are already working, a free Kimi Code or
  agent you added takes the task. Settings → Delegation → "Share the work" turns it off.
- **Any agent takes any role.** Kimi Code and agents you add plan, review, chat and take tasks like Claude Code and
  Codex. Route a kind of work to one, make it a route's second AI, make it the default AI that writes plans, or pick it
  on a plan card. It runs in a macOS sandbox that can change only a task's own worktree when it works on one (never its
  `.git` link, the repository itself or anything of yours) and nothing at all when it plans or reviews, reads none of
  your keys or logins, and runs no Platform scripts: Kimi Code gets reading, searching and editing tools and no shell;
  an agent you add can run commands, inside the same sandbox. Platform runs the checks, and another AI reviews the
  change when one is installed. A CLI with no schema option is told the plan's, review's or report's shape in the
  prompt, and its last JSON object is the answer.
- **Thinking effort** everywhere: `claude --effort low…max`, `codex -c model_reasoning_effort=…`
  (per-model levels from `~/.codex/models_cache.json`). Composer chip, `/effort`, routes.
- **Self-healing retries with escalation.** A failed attempt (agent error, timeout, bad report or
  failed verification) is retried automatically with the failure as feedback: first the same AI thinking
  harder, then the route's second AI. Up to 0–3 retries.
- **Pair up before the work.** Before a task's first attempt, the AI that will review it (the other provider) reads
  the code for that task, read-only, and briefs the AI doing it: the approach it would take, the risks to handle and
  the tests it will look for. The worker treats it as a peer's advice and says where it chose otherwise; the
  review holds the change to that brief. It runs alongside setup, and skips quick edits and docs. Settings →
  "Pair up" turns it off.
- **A second read by Kimi Code.** When Kimi Code is installed, it reads each change while the change's checks run,
  read-only (the same Read/Grep/Glob agent file as in chats), and notes what the reviewer should look at. The reviewer
  gets those notes as leads: it raises one only when it confirms it in the code, and its verdict alone decides. A read
  that fails, can't be parsed or is still going when its time limit (the planner timeout) ends is left out, and the
  chat says so; a change whose checks fail stops its read. Settings → Delegation → "Second read" turns it off.
- **One writes, the other reviews, the writer fixes, test first.** Each blocking issue a reviewer raises says how to
  see it fail (inputs or steps, what happens and what should). When the reviewer asks for changes, the AI that wrote
  the change fixes what it found, in its own work (no hand-off and no fresh start), and is told to turn each
  reproduction into a test that fails first, then make it pass. The reviewer reads it again with what it asked for
  and what the fix changed since. That follow-up review converges: only an earlier issue still unfixed, a
  problem the fix brought in, or an unmet acceptance criterion holds the change back; anything new it notices in
  code it already read is recorded as a follow-up instead of starting another round. Up to two review rounds per
  task, and they don't use up a retry; if the reviewer still has concerns after that, the task waits for you with
  the review on its page. Automatic retries at 0 turns review rounds off too.
- **Every review issue is tracked to the end.** Issues get IDs (I1, I2…) that they keep across rounds. The AI
  fixing them reports what it did about each one: fixed, with the test that shows it; disputed, with why it isn't
  a problem; or not fixed. The follow-up review checks every claim against the code and rules on each issue by
  ID (fixed, still open with what's still wrong, or withdrawn when the dispute holds), and the chat says which
  are done. If a fix fails its checks, the next attempt repairs that fix and still answers the same review, so
  the issues aren't lost and the next review is its follow-up, not a fresh one. Concerns still open when a change
  merges are read again by the check of the finished plan; any that are still real become part of the follow-up
  plan it drafts for your approval.
- **Retries repair instead of starting over.** When an attempt produced a change that then failed
  verification, the next attempt starts with that work
  already in its worktree, uncommitted, and is told to fix what broke rather than rewrite it. A repair
  that fails too is followed by a clean start. Settings → "Repair in place" turns this off.
- **A run that hits its time limit keeps its work.** The agent's time limit (Settings → General) still ends the
  run and counts as a try, but what it had changed so far is kept: the next attempt starts with that work in its
  worktree, along with what the timed-out run had been told (a review's issues, say), and is told to finish it
  rather than start over.
- **Cross-review.** After verification passes, a different AI (when one is installed) reads the diff
  read-only and approves or asks for changes; the verdict is on the task page. Reviewers separate
  blocking issues (a missed criterion, a bug, a security problem: only these send a task back) from
  follow-ups (hardening and nice-to-haves), which are posted in the chat when the task merges instead of
  costing another attempt. Reviewers also see the plan's later tasks, so work a later task is planned to do
  (its tests, say) doesn't send this one back.
- **A stuck task doesn't stop the rest.** The planner lists each task's real prerequisites
  (`dependsOn`); when a task fails and waits for you, the tasks that don't depend on it keep running and
  merging. The chat says which task needs you, how far the plan got, and what waits on it. You can also
  approve a new plan while one is paused: the paused plan's waiting tasks are set aside and the new one
  runs.
- **Your own work isn't in the way.** Uncommitted edits in the repository no longer block a plan
  (a merge that would overwrite one of your files is still refused, and nothing moves). If you commit to
  the target branch while a plan runs, the next task builds on your commit; a task finished on the old
  head is rebased onto yours and checked again, or, if your commit landed while it was being reviewed,
  replayed as a repair on top of it.
- **Plans are checked before you see them.** A second AI (another provider when one is installed,
  preferring the chat's own) reads each draft plan read-only against your request: parts of the request
  no task covers, tasks that would change no files, overlaps, wrong order, uncheckable criteria, wrong
  kinds. When it finds problems the planner revises the plan once with them; the card shows "Checked by…"
  or "Revised after…'s check", and the message under it lists what changed. Points the revision didn't
  fix stay on the card for you to read before approving.
- **Finished work is checked against your words.** When every task of a plan has merged, a different AI
  from the planner compares the whole merged change with your original request (each task's review only
  saw its own criteria) and lists anything missing or done differently. It also reads again every review concern
  that merged unresolved and reports those still real. If it finds gaps in the chat you're in, it drafts a
  follow-up plan for just those; nothing runs until you approve it.
- **Routing that learns.** The scoreboard under Delegation shows how each AI has done on each kind of
  work here. When a route keeps failing first time (under half of its last 3–8 tasks of that kind) and
  its fallback has been passing (at least 3 in 4), new tasks of that kind go to the fallback; when the
  same model keeps passing only after a harder-thinking retry, it starts at that effort. The plan card
  marks a moved task and says why.
- **A retry starts from a diagnosis.** When an attempt fails, the AI that will review the task (the other
  provider when one can work) reads the failure before the retry: the failing check's output, what the attempt
  changed and the code, read-only, once the failed work is back in the worktree. The retry is told the cause (the change, the test,
  the setup, a flaky test), the root cause with file and line, and what to change, and confirms it before fixing.
  The chat says what it found. Settings → Delegation → "Diagnose before retrying" turns it off; a diagnosis that
  can't be had never holds a retry up.
- **A check that fails once is run again.** A verification command that fails is run once more on the same
  commit before the failure counts, after anything the failed run created there (a test database, a cache) is
  taken away, so it starts where the first run did. If it passes then, it's a flaky check: the task passes (it still
  had to pass), the chat says so, and the reviewer reads every failed run and judges whether the change could cause it. The check
  on the commit the task started from does the same, so a flaky test can't make a working branch look broken.
- **Failures come with a diagnosis.** When a task is out of retries and the plan pauses, the plan's lead
  reads the failure (logs, attempts, the failed worktree) read-only and posts what happened, the likely
  cause, and one next step before you look.
- **Stuck plans draft their own way out.** When the diagnosis says the task or the plan has to change (not
  just another try or a setup fix), and the plan is stalled on it, the lead drafts a recovery plan: the stuck
  part done another way, the unfinished tasks carried over. It goes through the plan check like any other
  and waits for your approval; approving it sets the stalled plan aside. Settings → "Recover stuck plans"
  turns it off.
- **Independent tasks side by side.** Settings → Delegation → Autopilot → "Tasks at once" (default three, up to
  four; choose One if your checks can't run twice at once: fixed ports, a shared database). A task starts as soon
  as everything it depends on has merged and the files the planner expects it to create or change (and, once it
  has a candidate, the files it changed) share nothing with any task in flight. Files tasks only read don't count,
  so the planner shapes plans for a team: shared groundwork in one early task the others depend on, then
  independent tasks that each own their files. Plans made before planners listed those files hold nothing up. Each
  runs by its own AI in its own worktree. Merges stay one at a time and fast-forward only: a task checked before
  another one merged is replayed on the new commit by the host, its verification commands run again, and a second
  AI reviews it again with what merged ahead of it (stat and diff), looking for how the two fit together. If the
  replay conflicts, the task runs again on top with its work kept and the conflicts marked in its files, and its
  AI resolves them (this doesn't use up a try); if the checks or the re-review fail on top, it is retried like any
  failure (or, with no retries left, waits for you with the concerns) and nothing reaches the branch. A replayed
  change never merges on its review from before the replay: if no AI can read it again because of usage limits,
  it is verified and reviewed again by itself when one is back; for anything else it waits for you. Commits you make
  on the branch while a plan runs are fine: a task that starts builds on them, and one waiting to merge is replayed
  on them the same way.
- **Chains don't run one task at a time.** When the one unfinished task a task needs has passed every check, the
  next task starts on top of that work while it is still being reviewed, instead of waiting for its review and
  merge. Its worker is told it builds on work that hasn't merged. It never merges before the task below it: once
  that one merges, it merges right after, and if the work below changed first (a review round), only its own
  change is replayed on what merged, then verified and reviewed again. One level only: a task never builds on work
  that itself sits on unmerged work. A task stopped partway on that work (Platform restarted) carries on there even
  while the task below waits to answer its review. Settings → "Start on passed work" turns it off.
- **Passing work merges itself.** In a plan approved to merge as it goes, a change that passes every check merges
  once its review rounds are used up, even if the reviewer still has concerns: they're posted in the plan's chat
  and kept with the task, and the check of the finished plan against your request reads them again (any still
  real go into the follow-up plan it drafts). A task that fails its checks, or can't be merged, still waits for you. Settings → "Merge when checks
  pass" turns it off.
- **Waiting work unblocked by two AIs.** Planners sometimes chain tasks that only come later in the story, and then
  every queued task waits on one running task while lanes sit idle. When that happens, the lead and a second AI of
  the other kind (Claude and Codex) each read the code, read-only and on their own, and say which unfinished tasks
  each waiting task really needs. A task stops waiting for one only when both agree it doesn't need it, and the
  plan's chat says what starts sooner, why, and where the two disagreed (those keep waiting). It only narrows what a
  task waits for (a task that needs work it waited for through another now waits for that work directly); the
  tasks themselves don't change, each waiting task is asked about once, and what starts early is told which work
  isn't merged yet, then verified, reviewed and replayed on the latest commit like any other before it merges.
  Settings → "Unblock waiting work" turns it off.
- **Attempts that change nothing are retried.** A worker that leaves no changes, or leaves whitespace
  errors or conflict markers, gets another attempt told exactly that, instead of stopping the plan.
- **Sleep doesn't fail a plan.** While a plan runs, Platform keeps the Mac from going to sleep on its own,
  including the few minutes between one step and the next. Time limits count only time the Mac is awake. A
  run cut off because the Mac slept anyway (a closed lid) runs again with the same AI, continuing its
  unfinished work, without using up a retry or counting against that AI's record; after four in a row the
  task waits for you with that work kept. Closing the lid still sleeps most Macs, so keep it open during a plan.
- **Quitting, a crash or a restart doesn't lose a plan's place** (the durable-execution ideas of Temporal, built
  into the engine). Quitting stops running agents without failing anything, and the next launch picks each task up
  from the last step the ledger recorded: a task that was running starts again with the same AI, continuing its
  unfinished work, without using up a retry; a candidate that was being verified or reviewed is checked again as it
  is, without running the agent again. If Platform crashed or was killed, the next launch first stops whatever it
  left running (an agent that outlived it would keep editing the worktree), identified by process ID and start
  time so nothing else is ever signalled. While a worker runs, its progress is saved every two minutes as a
  host commit that never touches its worktree, and a CLI that sends nothing for ten minutes of awake time with
  none of its own tools running is taken to have hung, stopped, and run again the same way. A setup command
  that fails (an install or download the network dropped) is a breakdown too, not the AI's failure. Sleeps and
  hangs back off (15 s, 30 s, 1 min) before the next run, failed setup longer (2, 4, 8 min), and meanwhile the
  rest of the plan keeps running; four interruptions in a row and the task waits for you, with its work kept,
  while the tasks that don't depend on it carry on.
- **A check that already fails on the branch stops the task once, with what to do.** When a task fails a
  verification command, Platform runs that command (after the setup commands) on the commit the task
  started from, in a throwaway worktree, again if it fails; lanes that fail the same way share the answer. If
  it fails there only once, it's flaky, not broken: the task is retried and told so. If it fails there every
  time, the branch or the command is broken, not the work: the task isn't retried, nothing new in the plan
  starts, the attempt doesn't count against the AI's record, and the chat says what to do (fix the branch
  and retry, fix the command after aborting the plan, or retry now if the task is meant to make it pass,
  in which case it isn't stopped for that again).
- **Tokens go where they count, never at the expense of the result.** Platform never lowers a model or
  an effort you set. It saves tokens only where the output can't suffer:
  - *Quota balancing.* Claude Code reports its 5-hour and weekly usage on every run; Codex's limits are read
    from your most recent Codex session. Each AI's badge on the team rail shows its windows (click it), and
    Home shows how much room each has left this week.
    Readings are saved, so after a relaunch Platform still knows them until their window resets (a reading
    with no reset time is kept for 5 hours, a usage-limit stop until it lifts).
    Who runs a task is decided again as it starts, not only when the plan was approved: usage and the
    repository's record change while a plan runs. Each run records how much of its AI's windows went by while
    it ran, so Platform knows what a task here typically takes. A task whose AI would likely pass 90% of a
    window before it's done (used now, plus a typical task) starts on another AI with room instead of being
    cut off partway, and the chat says why ("Claude Code's 5-hour limit is 82% used, and a task here takes
    about 9% of it"); what is left under 90% stays for reviews. An AI known to be at its limit isn't sent work
    it would only refuse. A fix a review asked for stays with the AI that wrote the change, and an AI you
    picked on the plan card moves only when it is at its limit.
    A run stopped by a usage limit is retried on another AI without using up one of the task's retries,
    and it doesn't count against that AI's record. Platform knows a limit from the CLI's own report (Claude
    Code's refused run) or its message, and reads when it lifts ("resets 9:10pm (America/New_York)", "try
    again at 9:33 PM", "try again in 2 hours"). When every AI is at its limit, nothing new starts and a stopped
    task waits until the first one is back, then carries on by itself; the chat says when. A refused run never
    leaves a task waiting for you, even one you retried after its tries ran out. Its unfinished work, the review
    it was answering and its instructions carry over to the run after it, so a fix the review asked for stays
    with the AI that wrote the change, waiting for its reset. Retrying a task yourself tries again at once, in
    case you've lifted a limit.
  - *Reviews when an AI runs out.* A reviewer that hits its limit hands the review to the other AI (or, when
    no other has room, a fresh run of the writer's own kind). When every AI is out, the first review waits for
    the first one back (up to 12 hours). A review cut short (a time limit, a dropped connection, an answer
    that wasn't valid) runs once more. A change no AI could review never merges by itself, even in a plan
    approved to merge as it goes: it waits for you on its task page, where **Review again** runs its checks
    and review again on the same work (the AI that wrote it isn't run again, and no try is used).
  - *Starting points.* The planner lists, per task, the existing files to read first and the files it
    will change, so workers spend their tokens on the change instead of surveying the repository.
  - *Repairs, reviews that block only on real problems, and reviewers that know what later tasks cover*
    (above) keep retries to what is broken.
  Settings → "Balance quota" turns the balancing off.
- **Lessons.** Tasks that needed more than one attempt leave a lesson in the ledger (who failed, why,
  who fixed it); later planners and workers get the recent lessons, and planners get each AI's track
  record in this repository.
- **Project context that fits.** Every planner, worker and chat prompt carries the project's goals, constraints,
  decisions and contracts whole, and its merged work shaped to fit the prompt budget: in full (summary, files,
  known issues) for what the task builds on, the active plan's work and the most recent tasks, one line each for
  older tasks, and in a very long history the oldest only counted. The AI is told what was shortened, and
  `PROJECT.md` in the support folder stays the complete record, so a repository's history never stops its tasks.
  If a prompt still can't be built (goals and constraints too long for it), the task stops before anything runs:
  no AI starts, no try is used, nothing is diagnosed or handed to another AI, and the message says what to shorten.
- **Repository instructions.** Claude Code runs with `--safe-mode`, which skips `CLAUDE.md`, so the
  engine passes `CLAUDE.md` and `AGENTS.md` itself (Codex reads `AGENTS.md` natively and gets only `CLAUDE.md`).
- **One answer from the orchestrator.** In a chat with several AIs the first is the orchestrator and
  the only one that replies. It first decides, from a short structured brief, which teammates to
  consult and what to ask each (one focused question apiece, or none for simple messages); those
  consults run in parallel and read-only; then it writes one answer that folds their input in and
  says where it disagrees. The consults are under "Team input" on the reply. In a repository with no
  active plan, the orchestrator can also decide the message needs a plan and draft one for your
  approval right after answering. The participants menu → "How they answer" switches a chat to
  "Each AI answers in turn" (with "Merge the answers") if you want the separate replies.
- **General chats** with no repository (title-bar menu → General Chat, or ⌘N on the welcome page),
  run in an empty scratch folder under the support directory.
- **Lean prompts.** The "who should I ask" step gets a summary and the chat's tail and runs at low
  effort; thanks and greetings skip it. Prompts keep their stable part (role, context, conversation)
  first and the per-turn part last, and the conversation window moves ten messages at a time, so the
  CLIs' prompt caches keep hitting from one message to the next.
- **Slash commands** in the composer: `/plan`, `/model`, `/effort`, `/delegate`, `/new`, `/clear`, `/general`.
- **Dictation.** The mic in the composer (or ⇧⌘D, Edit → Dictate Message) types what you say, as you
  say it, after whatever is already there. ✓ or ⇧⌘D keeps it, Return sends it, ✕ or Esc drops what was
  heard, and typing takes the composer back. Speech is recognised on the Mac by Apple's on-device
  model (macOS 26 or later), with punctuation; the audio is never sent anywhere or saved. The first
  use asks for the microphone and may download the speech model for your language once.

## Agents

Settings → Agents lists every agent CLI Platform found, for every repository (no repository needs to be
open): whether it's ready, what it can do, where its program is and its version. **Edit** renames an agent
or points it at another command or program (**Choose…** shows hidden folders, so `~/.kimi-code/bin/kimi`
can be picked); **Use Default** undoes that for Claude Code, Codex and Kimi Code. **Add an agent** takes a
name and a command or path; Platform finds it through your shell, checks it runs, fills in how to call it
(known CLIs such as Gemini, Qwen, Cursor, OpenCode and Goose have presets; **Change…** edits the arguments,
where the prompt goes, the model flag and the folders it keeps its own settings in) and lists it. Those known CLIs
are also looked for on this Mac: any that's installed and not added yet is offered under **Found on this Mac**, one
click each. Platform never adds or runs one by itself.

| Agent | Chats | Tasks | Plans, reviews |
|---|---|---|---|
| Claude Code, Codex | yes | yes | yes |
| Kimi Code | yes, reading and searching only | yes, in a macOS sandbox: edits only the task's worktree, no commands | yes, in the same sandbox, read-only (and it reads each change another AI reviews, for that reviewer) |
| Others you add | yes, in a macOS sandbox: they read, and write only temporary folders and their own settings | yes, in the same sandbox, which also lets them write the task's worktree | yes, in the same sandbox, read-only |

Every Kimi Code and added-agent run is inside that sandbox, which also keeps SSH and GPG keys, cloud, Docker and
GitHub logins, the other agents' logins and Platform's own data unreadable.

These are saved in Platform's support folder as `agents.json`. **Look again** re-finds every agent. An AI that
updates itself while Platform runs (Claude Code does) is checked again before Platform calls it unusable for a task,
a chat or an approval, so it never stays "not usable" until a relaunch.

Claude Code and Codex run without your own setup for them, so nothing in it can reach outside a run's limits:
Claude Code with `--setting-sources ""` and no MCP servers, Codex with `--ignore-user-config` and `--ignore-rules`.
The MCP servers, plugins (such as the browser and computer use), `notify` program, trusted folders and `.rules`
in `~/.codex` never reach a Platform run; they would run outside its sandbox. Your login is still used, and your
default model, thinking effort and (for Codex) service tier are passed on. Codex 0.173 or newer is required.

### What agents can do

Six switches under **What agents can do** (all on by default, for every repository):

- **Run the checks while they work.** Each worker gets a `check` script that runs the repository's
  verification commands (and the Map'd gate) exactly as the host will: same commands, order, environment, time
  limits and sandbox (below). Workers run it, fix what fails and run it again before they hand in. Codex runs it
  inside its own sandbox, where Platform's can't start. The host still verifies every change itself.
- **Run their own commands, in a sandbox.** Claude Code workers get `run '<command>'`: any shell command in their
  worktree, the way an engineer works: reproduce a failure before fixing it, run the one test that matters, print
  what they're unsure of, try a small script, start a server and call it. Everything runs under macOS's
  `sandbox-exec`: it writes only the worktree (never its `.git`), temporary folders and build caches; reads no
  credentials (SSH and GPG keys, cloud and GitHub logins, keychains, the agents' own logins) and nothing in
  Platform's data folder but the worktree; can't reach an SSH agent or Docker; reaches only this Mac (no internet,
  no DNS, so nothing is downloaded, pushed or sent); gets the same environment as the checks; and stops after 10
  minutes with everything it started. `swift build|test|run` and
  `xcodebuild` work there too: Platform turns off their own sandboxes (a sandbox can't start inside another) and code
  signing (it needs the keychain), and `run`'s sandbox still confines them. Codex already runs commands in its own
  sandbox.
- **Use the app.** On a web project (one Platform's web helper takes pictures of), Claude Code workers get
  `browse <step> ...`: Platform starts the app (dev server or pages) and uses it in a throwaway headless browser,
  one step after another: `open /path`, `click "Sign in"`, `type "Email" "a@b.co"`, `press Enter`,
  `select "Plan" "Pro"`, `hover`, `scroll`, `wait "Welcome"`, `back`, `phone`, `desktop`, `text`, `shot <name>`.
  A target is what a button, link or field says (label, placeholder, aria-label) or a CSS selector. It prints each
  step, the page's text, its console errors (with HTTP errors and failed loads) and the pictures, which the worker
  opens; when a target isn't there it lists the buttons, links and fields that are. It runs inside the same sandbox
  as `run`, so the app and the browser reach only this Mac, and only local pages and files in the repository open:
  a link that leads elsewhere is stopped.
- **Helpers.** Claude Code planners and workers may hand side questions to helpers of their own (Claude Code's
  subagents, with the same tools and limits) to search wide or check two ideas at once.
- **Look at the interface.** With a **Screenshot command** (Settings → Commands; `{out}` in its arguments is
  the folder to write PNG or JPEG files to), Claude Code workers get a `look` script to take screenshots of what
  they changed and open them (Codex's sandbox can't start a server or a browser). After a change that touches the
  interface passes its checks, the host takes its own screenshots; the reviewer gets them (attached for Codex, a
  folder to read for Claude Code) and the task shows them. Platform sets the command up by itself:
  - a repository's own hook, `scripts/screenshots.sh <folder>` (or `.platform/screenshots`, or a `screenshots`
    npm script), comes first;
  - a web front end gets Platform's helper (`tools/web-screens.sh` in Platform's support folder, where no agent
    can write): it starts the dev server on a free port, waits for it, takes a desktop and a phone-sized picture
    of each page with a headless browser already on this Mac (Playwright's, Chrome, Chromium, Edge or Brave; nothing
    is downloaded) and stops the server. A static site's `index.html` is opened directly. The front end can be at
    the top or one or two folders down: Platform skips dependencies, build output, reports, tests and examples, and
    prefers an app under `apps/` named `web`, `frontend`, `client` and the like (or with such a word, like
    `simulator-ui`) to a library. Its dependencies come from setup commands, never from the helper;
  - an iOS app in an Xcode project gets Platform's Xcode helper: it builds the app for the simulator, opens it on a
    simulator of Platform's own (a separate device set, never one of yours) and takes a picture as it opens, in light
    and dark mode (one, when the app looks the same in both);
  - anything else (a macOS app, other native apps) gets **Ask an Agent to Add One** under the screenshot command: an
    ordinary plan for a hook in the app (a debug-only way to draw its screens, and the script). Once that task
    merges, Platform uses it. (A picture of a Mac app's window would need the Screen Recording permission.)

  Until a project has had a screenshot command, Platform looks again each time it opens; once it has, one you
  remove stays removed. A task that adds a hook or turns a folder into a front end is picked up when it merges, and
  a front end in a subfolder also gets a setup command that installs its dependencies, right away or, during a plan
  (whose approval covers its setup), when the plan finishes.

  Platform has one itself: `scripts/screenshots.sh` builds the Debug app and lets it draw its main screens
  (`Platform/DebugSnapshots.swift` with `PLATFORM_SNAPSHOT_QUIET=1`: no window on screen, no Dock icon, a throwaway
  data folder) in about 25 seconds. Debug builds use the bundle ID `dev.platform.mac.debug`, so they never touch the
  preferences or window state of the app you use.
- **Search the web in chats and planning.** Claude Code and Codex may search the web and read pages when they
  answer and plan. Workers and reviewers never do.

Platform's Claude Code runs never load your own Claude Code settings files (their extra folders and allow rules
would reach past the worktree); your default model and effort are still passed on.

### The checks' sandbox

Setup, the verification commands, the Map'd gate, the screenshot command and the check on the commit a task started
from all run what an agent wrote, so the host runs each one inside `run`'s sandbox, around the whole command and
everything it starts: it writes only the task's worktree (never its `.git` link), temporary folders and build caches
(npm, pnpm, Yarn, Bun, pip and uv, SwiftPM, Cargo, Go, DerivedData, pub and Dart's), never Platform's own folders (a
screenshot command also writes its pictures) and of a Flutter SDK only the stamp and lock files its launcher writes on
every run; reads no credentials and nothing in Platform's data folder but the worktree and
Platform's own helpers; never reaches an SSH agent (macOS's, GPG's, 1Password's, Secretive's) or Docker; and can't
open apps or send Apple Events. Each command's log says how it ran. `swift` and `xcodebuild` turn their own
sandboxes and code signing off inside it, headless Chrome starts without its own, and Xcode's iOS tests still run on
the simulator.

What a command may reach is set per command in Settings → Commands → Sandbox:

| | Default for | Reaches |
|---|---|---|
| **This Mac** | verification commands, the Map'd gate, the screenshot command | local servers and sockets only: no internet, no DNS. Nothing a check can read leaves the Mac, and a check can't download something new to run |
| **Internet** | setup commands | everywhere: installs need their registries, and a dependency the change adds must install before its checks can pass |
| **Off** | Xcode's tests of a macOS app | runs as you, as before the sandbox: Xcode starts a macOS test runner through launchd, which no sandbox follows (and inside one it never connects) |

A check finds the packages setup installed, so a Flutter or Dart app needs its packages fetched by setup (`flutter pub
get`, `env -C <app> flutter pub get` for an app in a subfolder) unless they are already in the pub cache: a dependency
a change adds can't be fetched by the check itself.

Allow a check the internet when it can't do without (a build that fetches web fonts, a test against a live
service), or set a check Off when it needs something the sandbox keeps away (Docker for a test database). Both are
part of the configuration a plan is approved with, so no agent can change them.

## macOS and iOS apps

Platform works on Swift apps in Xcode projects the way it works on anything else: each task in its own worktree,
checked and reviewed before it merges.

| | |
|---|---|
| **Checks** | An `.xcodeproj` or `.xcworkspace` at the top or one folder down (`ios/`, `App/`) gives each app a check: its scheme's tests when the scheme runs any (macOS apps on this Mac, iOS apps on an iPhone simulator), otherwise a build. A target that runs on both gets one for each. Swift packages from the network get a setup command that resolves them. Find Checks (or Settings → Commands → Detect) picks them up in a repository you already opened. |
| **The helper** | The checks run Platform's `tools/xcode.sh` (in its support folder, where no agent can write). It builds each worktree in its own folder in the temporary folder, so the worker's `check` and the host's verification share one incremental build and nothing lands in the worktree. It builds without code signing and shows only errors, failed tests and the result, with the full log's path. For iOS tests it uses an iPhone simulator that is already running, or starts one, waits until it has settled and shuts it down again, one test run at a time; a simulator that couldn't start the app gets one more try, a failing test doesn't. In the checks' sandbox iOS tests still run (the simulator runs them); a macOS app's tests run outside it by default, because macOS starts their runner. Inside another sandbox, such as Codex's `check`, tests can't start, so it builds the app and its tests and the host runs them when the worker is done. |
| **Workers** | They're told how the project takes new files (folders Xcode keeps in sync, `project.pbxproj` entries, or XcodeGen's `project.yml` and `xcodegen generate`) and to add Swift Testing tests. In `run` they can use `xcodebuild` and `swift` directly. |
| **Pictures** | An iOS app is opened on Platform's own simulator after each interface change, for the worker (`look`) and the reviewer. |
| **A new app** | In a repository with no checks, **Start a SwiftUI App** (Mac, iPhone and iPad, or both) writes a SwiftUI app with a test target (folders Xcode keeps in sync, Swift Testing) and commits it, without touching anything else. Its build and tests become the checks, so the first plan has something to pass. It never replaces a file. |

Signing, provisioning and App Store uploads stay in Xcode: Platform never signs. A Mac app's pictures need a hook
of its own (above).

## Adding a project

**Add a project** has three tabs: **Open a Repository** (recent repositories, or any git folder),
**Claude Code & Codex** (below) and **GitHub**. Open it from File → Import Project… (⇧⌘I), File →
Clone from GitHub…, the title-bar menu, the welcome page, or the **+** next to Projects in the side
bar: under the new project's name field, **Or add one from** goes straight to each tab. That field
closes when you click elsewhere before naming the project.

## Importing a project from Claude Code or Codex

File → Import Project… (⇧⌘I), the title-bar menu, or the welcome page. Platform lists every folder
Claude Code (`~/.claude.json`, `~/.claude/projects`) and Codex (`~/.codex/sessions`, `config.toml`,
the Codex app's projects) have worked in, newest first, or you choose any folder. A Codex app project
shows under its own name, and sessions that ran in a worktree (`.claude/worktrees/…`, Codex's
`~/.codex/worktrees/…`) count under the repository they came from. Importing makes Platform's own
project:

- **Context files** in the project: an overview (the folder's layout and the start of its README),
  Claude Code's memory for that folder, and the recent sessions of each AI (what you asked and the
  last answer), all prefixed `Imported · `. Transcripts are only read, never changed; large ones are
  read from the head and tail only.
- **The repository.** A git folder opens as Platform's repository, so you can plan, run and merge
  there; its `CLAUDE.md` / `AGENTS.md` reach the AIs as before. A folder without git becomes a
  general project (chats only) with copies of those instruction files.
- **The AIs.** Pick them in the import sheet or later on the project page (**AIs on this project**):
  the first orchestrates (answers, consults the others, writes plans), each with its own model and
  thinking effort. Every new chat in the project starts with them.
- **Merging the two apps' projects.** When Claude Code and Codex worked on the same thing in
  different folders, tick the others under **Bring in history from** (likely matches by name come
  first): their sessions, memory and overviews join one project, each labelled with its folder. The
  selected folder is the repository Platform works in; the others only add context.
- **Into an existing project.** **Where it goes** can add the history to a project you already have
  instead of making a new one; that project keeps its instructions, AIs and chats.
- **Re-sync** on the project page reads the latest history of every folder again and replaces only
  the `Imported · ` files; your own files, instructions and chats stay. Importing the same folder
  twice updates the same project.

### From the Claude app or ChatGPT (Codex)

A project that only lives in the Claude app or ChatGPT has nothing on this Mac to read, so it comes in
from the data export those apps email you: Claude app → Settings → Privacy → Export data, or ChatGPT →
Settings → Data controls → Export data (Codex shares ChatGPT's account). In the **Claude Code & Codex**
tab, **App Export…** opens the `.zip` (or the folder it unzips to); it is read on this Mac only.

- Pick a project: its instructions become the new project's instructions, and its knowledge files
  and the chats you tick become context files prefixed `Claude app · <name> · ` (or `ChatGPT · `), with
  an overview. Each chat is condensed to what you asked (the first and last few asks when there were
  many) and the last answer.
- The Claude app's export doesn't say which chats were in a project, so chats whose title or opening
  words share a distinctive word of the project's name are ticked for you; search for and tick the
  rest. ChatGPT's export links chats to projects but doesn't name them, so name the project.
- **Where it goes** can add it to an existing project instead. Importing the same export project
  again replaces just its files.
- The export formats are undocumented and change; Platform reads them leniently. Codex cloud tasks
  may not be in ChatGPT's export.

## iPhone remote

**Platform Remote** follows and steers Platform from an iPhone on the same Wi-Fi: the board (the plan waiting for
approval, tasks waiting for you, the running plan and each task's attempts, review and changed files), **Approve and
run**, **Reject**, **Merge**, **Retry**, **Cancel**, **Stop Plan**, and the chat (ask, ask for a plan, stop a reply,
switch or start chats). Pushing, terminals, settings and opening other folders stay on the Mac.

| | |
|---|---|
| **Turn it on** | Settings › Remote › **Let paired iPhones connect**. It's off until you turn it on; while it's off nothing listens on the network. |
| **Pair** | **Pair an iPhone…** shows a QR code. In Platform Remote, **Scan Code** (or scan it with the Camera app). The code works once, for 10 minutes; five wrong tries end it. **Copy Link** and **Paste** do the same for the Simulator, which has no camera. |
| **Connecting** | The phone finds the Mac by Bonjour (`_platform-remote._tcp`), or at the addresses the Mac last gave it, and reconnects by itself while the app is open. Every connection starts from a fresh copy of the board. |
| **Security** | No server, account or cloud: the phone talks to the Mac directly. Each side has its own Curve25519 key (the Mac's in `remote/mac.key` in its support folder, readable only by you; the phone's in its keychain, this device only). Pairing is a Noise IKpsk1 handshake keyed by the code; after that each connection is Noise IK with fresh keys, then ChaCha20-Poly1305. The Mac only accepts phones it paired with, only from local-network addresses (private ranges, or the same network as the Mac's own Wi-Fi or Ethernet hardware, which covers networks that hand out 100.64.x.x addresses; never a VPN's), and refuses any command the Mac keeps for itself (`EngineCommand.isRemoteAllowed`). |
| **Forget** | Settings › Remote › **Forget** disconnects a phone at once; it needs a new code to come back. **Forget This Mac** on the phone does the same from its side. |
| **Getting the app** | Open `Platform.xcodeproj` in Xcode, choose the **PlatformRemote** scheme and your iPhone, and press Run. A free Apple ID works; without a developer membership the app needs installing again every 7 days. |

## Command line

`platform` drives Platform from Terminal, a script, or a Claude Code session you steer from your phone (Claude Code's
Remote Control): tell that session what you want while you're away, and it hands it to Platform.

| | |
|---|---|
| **Turn it on** | Settings › Remote › **Let the platform command on this Mac control Platform**. It's off until you turn it on. |
| **Install it** | `bash scripts/install-cli.sh` puts it in `~/.local/bin` (or the folder you give it). |
| **Commands** | `platform status`, `open <folder>`, `ask "<message>"`, `plan "<request>"` (prints the plan), `approve [--hold]`, `reject`, `merge T2`, `retry T2`, `cancel T2`, `stop`, `watch`. `ask` and `plan` take `--new-chat`, `--wait <seconds>` and `--no-wait`. |
| **Approving** | `approve` is the window's **Approve and run all**: each task merges as soon as it passes its checks and review. `approve --hold` waits for you to merge each one. A `retry` of a task that stopped starts it again, keeping its work. |
| **Watching** | `watch` prints what Platform says as it happens. `watch --merge` also merges each task that passed its checks and that an AI's review approved, once what it builds on has merged; a task whose review still has concerns waits for you. It stops when the plan is no longer running, or when Platform quits (start it again after a relaunch). |
| **What it may do** | What a paired iPhone may, and open a repository. Pushing, git, terminals, settings and imports stay in Platform's window, and nothing runs until a plan is approved. |
| **Security** | A socket in Platform's data folder (only you can open the folder), never a network port. Only programs running as you get in. Checks, `run`, setup and every agent's sandbox are refused the socket, and Codex's sandbox allows no local sockets, so code an AI wrote can't use it to approve its own work. |

## GitHub

The **GitHub** tab uses the GitHub CLI (`gh`) and its sign-in; Platform never reads or stores the
token, which `gh` keeps in the keychain. If `gh` is signed in, your repositories (yours, your
organisations' and ones you collaborate on, newest push first) are listed straight away; otherwise
**Connect GitHub** runs `gh auth login --web`: the one-time code goes on the clipboard and GitHub's
device page opens to paste it, after which `gh auth setup-git` lets git use that sign-in. Without
`gh` (`brew install gh`), public repositories still clone by their address.

Pick a repository, or paste `owner/name` or a github.com link, choose the folder to clone into
(remembered; `~/Developer` or `~/Projects` by default), and **Clone and Open** runs `gh repo clone`
there and opens it as Platform's repository. Nothing prompts (no terminal, `BatchMode` SSH) and
nothing is pushed.

## The workspace

The window is laid out like a code editor, its work set on rounded islands (the side bar, the tabs, the chat) over
a darker desk:

- **Team rail** (left edge): Home, then Explorer (⇧⌘E), Search (⇧⌘F), Chats (⌘1), Tasks (⌘2), Source Control (⌘3),
  Terminal (⌘4) and Artifacts (⌘5); ⌘B hides the side bar. Below them, the team: each AI as a badge that breathes while
  it works, with a dot when it's working (accent), at its usage limit or needs attention (apricot), or isn't on this
  Mac (grey). Click a badge for what it's doing (with a link to the task), its usage windows and its settings; **+**
  adds an agent.
- **Home.** The repository at a glance: what needs you (a change ready to merge with its review, one that stopped, a
  plan waiting for approval) with its buttons right there, what's running (who, which step, how long, the checks
  ticking in), what finished while you were away, and, beside them when there's room, the plan and how much room each
  AI has left this week. A repository with history opens on Home when no tabs were left open.
- **Explorer.** Every file git knows of, plus untracked ones it doesn't ignore (up to 25,000), with git colours:
  modified in blue with **M**, new in green with **U** (untracked) or **A** (added), conflicts marked **C**. A folder
  with changes inside gets a dot. Filter by name; right-click to ask about a file, copy its path or reveal it.
- **New File** (⌥⌘N, the page-with-a-plus button, or right-click › New File in This Folder…). Type a name (folders with
  `/`); the file shows in the tree marked **NEW** and opens in a tab that says it isn't made yet. Say in the chat bar at
  the bottom what it should hold ("a date helper with format and parse, and tests"): the chat proposes it as a small
  job, an AI writes it in its own worktree, the checks and the other AI's review run, and once you merge it the tab
  shows the real file. Platform never writes the file itself. Right-click › **Discard New File** forgets one you no
  longer want; started files are remembered with the repository's tabs.
- **Search** (⇧⌘F). Searches the text of the same files as you type, with toggles for match case (**Aa**), whole word
  (**ab**) and regular expression (**.\***). Results are grouped by file, the match highlighted; a click opens the file at
  that line in the preview tab, a double click keeps it. Files git ignores and binary files aren't searched, and at most
  2,000 lines (50 a file) are listed.
- **Tabs.** A single click opens a preview tab (its title in italics) that the next click replaces; a double click, or
  any change you start from it, keeps it. Files, tasks, projects, artifacts, the terminal, the report card and the plan
  timeline all open as tabs. ⌥⌘B shows or hides the chat beside them; drag the gap between them to resize it.
  With no tabs open the chat fills the window. ⌘W closes the tab in front, ⇧⌘T reopens the last one you closed, and
  ⌃⇥ / ⌃⇧⇥ move to the next and previous tab. Each repository remembers its tabs: switch away and back, or quit and
  reopen, and the files, tasks, report card and timeline you had open come back (a file that's gone or a task that's
  no longer in the ledger is left out).
- **Chat bar under each file.** Type "in this file, …" (or a question) at the bottom of a file's tab and press ↩: it goes
  to the chat beside the tabs with the file attached, and with the picked lines if you picked some (the chip shows
  which; ✕ drops them). The AI answers there, and proposes a change as a small job you approve in one click.
- **The chat.** A chat opens at its newest message. Scroll up and a round arrow comes up above the composer: one
  click takes you back to the newest message. While you read further up, new replies and updates don't pull you down;
  the arrow gets a dot instead. A message you send always takes you to the bottom. A long message of yours (more than
  20 lines) shows its start with **Show all N lines** and **Copy**.
- **Files.** Read-only, coloured, with line numbers; long lines wrap under their own indentation. Click a line number
  (shift-click for a range) and use **Ask** or **Change…** to bring those lines into the chat. Platform doesn't edit
  files in the editor: the AIs change them in their own worktrees, and you merge what passes.
- **Title bar.** The repository and branch in the middle (click for Open, Import, Clone, Recent). On the right, a quiet
  line: how many tasks are running, the plan's progress, ahead and behind, how many files changed, problems and what
  needs you; each opens where it's about. A thin line runs along the bottom of the title bar while tasks are being
  written or checked. The open file's picked lines and language are in its header.
- **Appearance** (Settings › Appearance). Pick a scheme (Spruce and sea grass, Harbor, Midnight lavender, Plum and
  rose, Graphite and mint) or your own three colours with the colour wheel or a hex code: **Base** (the islands, kept
  dark), **Structure** (edges, the selected row and tab) and **Accent** (focus, the main button, what's working), and
  **Contrast** (Soft, Standard, High; small text stays at least 4.5:1 on every surface). Every other colour is worked
  out from them, the whole app repaints as you pick, and the choice is saved as you go. The Dock icon follows: its
  glass takes the accent and its tile the base, while Platform is open and, when you keep it in the Dock, while it's
  closed (its Dock tile plug-in shows the icon Platform last painted). The app itself isn't changed, so Finder and
  Launchpad show the standard icon. Pass, warning and failure colours stay the same in every scheme. Movement is kept small (a
  shimmer on what an AI is writing, badges that breathe, checks that tick in, a light travelling round the composer
  while a reply is written) and stops with **Reduce motion** in System Settings › Accessibility › Display.

### Quick Open and the command palette

One box at the top of the window, as in VS Code (the magnifying glass beside the repository name opens it too):

| Keys | Type | What it does |
| --- | --- | --- |
| ⌘P | a name | Goes to a file, chat or task. Letters can be spread out (`wbsw` finds `Workbench.swift`); matches in the file name come first. Empty, it lists the files you opened lately. |
| ⌘P | `name:42` | Opens the file at line 42. |
| ⇧⌘P | `>` then words | Every command, by area (`View:`, `Chat:`, `File:`, `Git:`, `Tasks:` …) with its keys beside it. The ones you ran lately come first. |
| ⌃G | `:` then a number | Goes to a line of the file in front and picks it, ready for **Ask** or **Change…**. |
| | `?` | Lists what the box can do. |

↑ and ↓ (or ⌃N and ⌃P) move, ↩ opens, esc closes. **Git: Push…** from the palette still asks first and never
force-pushes, like the button in Source Control.

### Small jobs in the chat

A request that one task can do (a small fix, a flag, a test) comes back as a **small job**: a one-task plan with
**Approve and run**. Bigger work that can start with one small, visible step is proposed as that step, and the AI says
what it would do next, so you can look at the result and steer instead of waiting for everything at once. Work that
can't start small is suggested as a plan.

Once approved, the job's card stays in the conversation where you approved it and follows the work: who is making the
change or answering a review, the checks as they pass, the other AI's verdict, the screenshots and the first lines of
the diff, then **Merge** (fast-forward, local, nothing pushed) or **Retry**. **View changes** opens the full diff in a
tab, and **Follow up** starts the next step from the merged work. It's the same plan, worktree, checks and review as
any other: nothing merges without passing them.

## Rich replies

Replies render like the Claude and ChatGPT apps rather than as plain text, and every AI is told how
Platform displays them so it answers with visuals where they help:

- **Markdown**: headings, tables (with alignment; wide ones scroll), nested and task lists, quotes,
  rules, and code blocks with syntax highlighting and Copy.
- **Diagrams** drawn natively from ```` ```mermaid ```` blocks: flowcharts (subgraphs, shapes, edge
  labels and styles), sequence diagrams (notes, loop/alt/opt/par blocks, autonumber), state diagrams,
  mind maps and pies. Each has Copy image and Source.
- **Charts** from ```` ```chart ```` JSON (`bar`, `line`, `area`, `pie`; labels plus named series):
  a fixed colour-blind-checked palette, a legend, hover values and a Table view.
- **SVG** from ```` ```svg ```` blocks (scripts refused) and **images** (`![alt](url)`: https, data
  URIs, or files in the repository).
- **Pages** from ```` ```html ```` blocks: a card in the reply, and the page itself opens in a tab beside the chat
  (sandboxed, no network), as Claude and ChatGPT show artifacts. The AI says what it shows and asks what you would
  change; **Change…** on the tab puts that question in the chat it came from. Diagrams, charts and SVGs have **Open
  beside chat** too, and everything an AI made stays under Artifacts (⌘5). This works the same in a general chat with
  no repository: talk through an app idea and the AI shows a mockup of it beside the chat.
- **Mockups in a device**, like a simulator. A page that names a device (`<meta name="platform-device"
  content="phone">`, or `tablet`, `desktop`, `browser`) opens inside an iPhone with its status bar, an iPad, a Mac
  window or a browser window, laid out at the device's real size and scaled to fit the tab. The device button in the
  tab's bar switches any page or SVG between them and back to filling the tab.
- **Versions.** When the AI revises a page it made (the same title, in the same chat), the new version takes the old
  one's place beside the chat, as a simulator reloads; **‹ 2 of 3 ›** in the tab's bar steps through the earlier ones.

## Why it isn't on the Mac App Store

The Mac App Store requires Apple's App Sandbox, which doesn't let an app start other programs such as the agent CLIs,
git and your build tools, or set up the sandboxes Platform runs agents in. So Platform ships here as a signed,
notarized download. The iPhone remote (`PlatformRemote/`) is an ordinary iOS app.
