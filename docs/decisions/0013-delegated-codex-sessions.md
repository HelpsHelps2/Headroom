# 0013 Delegated Codex sessions follow their owner

Status: accepted. Narrows which Codex threads count as owners under 0012. The evidence contract, fail-closed rules, and manual removal are unchanged.

## Context

0012 treats every unarchived Codex thread as an owner whose completion is unknown, and an unknown owner keeps a worktree unchecked at any age. Two kinds of thread are never archived by anything:

- Threads T3 Code starts when it runs Codex as a provider. T3 records settlement in its own database and leaves the Codex thread as it was.
- Helper threads Codex creates inside another thread: the review guardian and spawned subagents.

On the maintainer's Mac on December 3, 2026, the Codex store held 3,261 threads in T3 worktrees and 128 of them were archived. Of the 3,133 left, 1,723 were review guardians. A read-only survey found 79 merged, clean worktrees (48.5 GB) held under "Agent completion unconfirmed", 26 of them unused for more than 30 days, against 3 worktrees ready.

## Decision

A Codex thread that nothing archives is left out only where something else answers for its working directory. "At or above" below means the same directory or one that contains it.

- A thread whose `originator` is `T3 Code` is left out when a T3 thread record from the same capture sits at or above its directory. That record's settlement, archive, and run state decide, including child-task lineage. A T3 thread the person deleted also answers for the worktree it names, directly or through its parent, because deleting a thread ends it; it is not an owner itself, and a deleted thread known only by its project root answers for nothing, since that root can hold many worktrees.
- A helper thread (`thread_source` of `subagent` or `guardian_review`, or a `source` that records a subagent) is left out when another Codex thread that is not a helper sits at or above its directory, or, if T3 started the helper, when a T3 record does as above. Codex rarely records a parent a helper can be traced to, so Headroom looks for a thread beside it rather than its parent.
- Every other thread is an owner, as in 0012, and needs an explicit archive.

When no T3 record answers for a thread T3 started, it counts as an ordinary Codex owner. That happens when T3 isn't installed, when its store is empty or was reset, and when it has no thread for that worktree. A helper with nothing beside it counts the same way. The legacy T3 store (`state.sqlite`) answers for no Codex thread, since it cannot account for delegated runs.

The decision is made per directory after every thread is read, not row by row. A Codex store missing `originator` or `thread_source` is read as before: every thread is an owner.

## Consequences

Every worktree that matched a left-out thread also matches whatever answered for it, so leaving a thread out never removes a worktree's last owner, unless what answered was a deleted T3 thread. A merged, clean worktree becomes ready only when every remaining owner has finished: right away if they finished after its last use, otherwise once it has gone unused for seven days. An unsettled T3 thread, an unarchived thread the person started in Codex, or a T3-started or helper thread that nothing answers for keeps it under "Agent completion unconfirmed" at any age.

This removes evidence that could only ever say "unknown" where other evidence covers the same work; it adds no new completion signal. Active sessions are still found through T3 run state, Claude Code registrations, and process observation, none of which this changes. A T3 failure still fails closed for every worktree. A worktree whose only records are a deleted T3 thread and the Codex threads it started has no owner, the same as a worktree with no agent context.
