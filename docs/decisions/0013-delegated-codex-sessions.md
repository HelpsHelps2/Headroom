# 0013 Delegated Codex sessions follow their owner

Status: accepted. Narrows which Codex threads count as owners under 0012. The evidence contract, fail-closed rules, and manual removal are unchanged.

## Context

0012 treats every unarchived Codex thread as an owner whose completion is unknown, and an unknown owner keeps a worktree unchecked at any age. Two kinds of thread are never archived by anything:

- Threads T3 Code starts when it runs Codex as a provider. T3 records settlement in its own database and leaves the Codex thread as it was.
- Helper threads Codex creates inside another thread: the review guardian and spawned subagents.

On the maintainer's Mac on December 3, 2026, the Codex store held 3,261 threads in T3 worktrees and 128 of them were archived. Of the 3,133 left, 1,723 were review guardians. A read-only survey found 79 merged, clean worktrees (48.5 GB) held under "Agent completion unconfirmed", 26 of them unused for more than 30 days, against 3 worktrees ready.

## Decision

The Codex adapter reports a thread as an owner only when the thread speaks for itself:

- A helper thread (`thread_source` of `subagent` or `guardian_review`, or a `source` that records a subagent) is not an owner. The thread that started it has its own row and decides.
- A thread whose `originator` is `T3 Code` is not an owner when T3's store was read successfully in the same capture. T3's settlement, archive, and run state decide, including its child-task lineage. When T3's store is absent, the thread counts as before.
- Every other thread still needs an explicit archive, as in 0012.

Codex stores without these columns are read as before: every thread is an owner.

## Consequences

A merged, clean T3 worktree becomes ready when T3 settled it after its last use, or after the seven-day default-selection threshold. An unsettled T3 thread still keeps it unchecked. A thread the person started in Codex in the same worktree still has to be archived.

This removes evidence that could only ever say "unknown"; it adds no new completion signal. Active sessions are still found through T3 run state, Claude Code registrations, and process observation, none of which this changes. A T3 failure still fails closed for every worktree. Deleting a T3 thread removes its record, so a Codex thread it started then has no owner and the worktree falls back to the age threshold, the same as a worktree with no agent context.
