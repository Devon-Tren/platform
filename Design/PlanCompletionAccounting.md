# Plan completion accounting

The existing “Plan complete” chat message reports the task count and target branch. Append elapsed wall-clock time and one token total per AI when the engine records completion. This example uses one run from each worker fixture.

> All 2 tasks merged into main in 12m 4s.
>
> Task tokens · Claude Code 30.1K · Codex 144K

## Elapsed time

Report completion in `Engine.scheduleNext` when the plan has tasks and all have merged. Select tasks by `planID`. Elapsed seconds are `max(tasks.mergedAt) − plan.approvedAt`. Both dates come from the ledger, so the interval includes setup, retries, review, time with Platform closed, and waits for a manual start or merge. Cleanup after the final merge falls outside the interval.

If the approval time or any merge timestamp is unavailable, or the interval is negative, show “Elapsed time unavailable” and still report tokens. Equal endpoints give `0s`. For display, truncate to whole seconds and use seconds below a minute, minutes and seconds below an hour, then hours and minutes.

## Ledger contract

Add optional `AgentTask.usageHistory` to the schema-1 ledger. An absent field identifies a legacy task. A history contains an ordered array of runs and a `hasLegacyGaps` flag for older activity whose usage or attribution could not be recovered. A new task starts with an empty history and the flag cleared.

| Run field | Meaning |
| --- | --- |
| `runID: UUID` | The ID passed to `AgentRunner`, unique across the plan. |
| `attempt: Int?` | The task’s one-based attempt number. Required for new runs. An old run may have lost this association. |
| `role: AgentRole` | Worker or reviewer. |
| `provider: AgentProvider` | The adapter selected for this invocation. |
| `usage: AgentUsage?` | The run’s final reported usage. A missing value means usage is unavailable. |

In `performTask` and `crossReview`, register the run immediately before invoking the runner. Setup can fail after a worker log ID has been reserved, so allocating a log ID alone does not establish agent use. On return, update the same record by UUID before branching on failure, cancellation, report validation, or review verdict. Store the worker result and its usage in the same ledger update. Keep the review verdict in `AgentTask.review`. A review can consume tokens even when it returns invalid JSON.

A retry appends runs with the new attempt number and resolved providers. Preserve earlier records when replacing `agentResult` or `review`. Repeated writes of the same run update its record. At completion, count each distinct UUID once across this plan’s worker and reviewer runs. This scope excludes planning, chats, consultations, and verification commands.

If Platform quits between the runner saving `result.json` and the ledger update, recover missing usage from the saved result with the same UUID. If neither source has counters, retain the run with usage unavailable.

## Reading older tasks

Use a legacy task’s existing run IDs to look up its saved `runs/<id>/request.json` (actual provider and role) and `result.json` (usage). Match by UUID. The surviving `AgentTask.agentResult` can supply the worker result for that UUID if the file is missing. Associate the current worker run with its recorded attempt. Leave an older attempt number unknown when the ledger cannot establish it.

If the request file is missing for the surviving worker result, use the worker on the matching `TaskAttempt` (`task.runID == result.runID` and matching attempt number). For a pre-routing task, the task definition identifies its worker. Leave ambiguous attribution unavailable. A bare log ID or review verdict supplies no token count.

Use the same fallback at completion and before the first retry can erase a legacy result. When the task is updated, seed its history once. Deduplicate file and ledger copies by UUID. Known runs with missing counters remain visible under their provider. Mark unrecoverable legacy activity as a gap, including earlier attempts with no surviving run evidence. Subsequent reads use the seeded history.

## Token totals

Sum nonnegative counters in full precision per run, then per provider. Each adapter already exposes these fields on `AgentUsage`.

| Provider | Additive counters | Worker fixture total |
| --- | --- | ---: |
| Claude Code | Input + cache-read input + cache-creation input + output | 8 + 20,702 + 8,068 + 1,329 = 30,107 |
| Codex | Input (includes cached input) + output | 142,944 + 1,017 = 143,961 |

Reasoning tokens are a breakdown of output. Codex cache counters are a breakdown of input. Neither breakdown contributes an extra term. For another adapter, use inclusive input plus output unless the adapter defines additional disjoint counters.

An explicit zero is a measurement. If some additive counters or runs are missing, show the sum of the known counters as “partial”. If none are known for a provider, show “unavailable”. Mark the plan’s task-token line “partial” when it mixes reported counts with missing data or legacy gaps. When no additive counter is available anywhere, use “Task tokens unavailable” and name the participating providers if known. Elapsed time is independent of token availability.

Sort providers by `AgentProvider.rawValue` ascending and render their `displayName`. Format counts below 1,000 as integers. Use decimal K, M and B above that, round half up to one decimal place, and drop a trailing `.0`. Promote to the next suffix if rounding reaches 1,000 of the smaller unit. Thus 999 stays `999`, 1,250 becomes `1.3K`, and 999,950 becomes `1M`. Apply rounding only after summing all runs for the provider.
