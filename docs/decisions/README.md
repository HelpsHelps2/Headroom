# Architecture decision records

The following decisions were accepted through the architecture interview on October 28, 2026. Technical mechanisms in the architecture and implementation plan are proposed implementations of these decisions until validated.

- [0001 Native Mac foundation](0001-native-mac-foundation.md)
- [0002 Observation-based protection](0002-observation-based-protection.md)
- [0003 Artifact ownership and cache preservation](0003-artifact-ownership-and-cache-preservation.md)
- [0004 Planned cleanup and scheduling](0004-planned-cleanup-and-scheduling.md) (disk-pressure deferral narrowed by 0011)
- [0005 Whimsical and accessible experience](0005-whimsical-and-accessible-experience.md) (character and layout superseded by 0008)
- [0006 Open-source distribution and maintenance](0006-open-source-distribution-and-maintenance.md)
- [0007 Node dependency adapter and Git-guided discovery](0007-node-dependency-adapter.md)
- [0008 Headroom utility interface](0008-headroom-utility-interface.md)
- [0009 Choosing to remove recent output](0009-choosing-recent-output.md)
- [0010 Signed automatic updates](0010-signed-automatic-updates.md)
- [0011 Low-space alerts and cleanup](0011-low-space-alerts-and-cleanup.md)

Change accepted decisions through a new record explaining the reason, consequences, and migration. Preserve superseded records so contributors can understand earlier constraints.

- [0012 Reviewed worktree eligibility and optional agent context](0012-agent-aware-worktree-review.md)
- [0013 Delegated Codex sessions follow their owner](0013-delegated-codex-sessions.md) (narrows the Codex adapter in 0012)
- [0014 Docker cleanup through Docker's own commands](0014-docker-cleanup.md) (extends the scope in 0003 and the schedule in 0004)
