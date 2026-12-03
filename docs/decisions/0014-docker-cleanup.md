# 0014 Docker cleanup through Docker's own commands

Status: accepted. Extends the cleanup scope in 0003 and the schedule in 0004.

## Context

Agent sessions start throwaway containers for databases and test suites, and what those leave behind lives inside Docker's disk image, where no folder scan can see it. On the maintainer's Mac on December 3, 2026, Docker held 7.2 GB in anonymous volumes no container used, next to 1.3 GB in four named volumes that hold real databases and 4.0 GB in five tagged images that test suites pull again when missing. Headroom had found none of it, and the only way to get it back was to know the right `docker` commands and which of them are safe.

## Decision

Offer Docker cleanup in Settings, shown only when a `docker` command is installed. Headroom reads `docker system df` and removes through `docker` itself; it never touches Docker's disk image or data directory. Docker decides what is unused at the moment of removal, so a container started after the report keeps its data.

Three kinds of data are included by default, because nothing refers to them: untagged images, anonymous volumes no container uses, and unused build cache. Two more need their own switch, because they cost something to lose: stopped containers, whose own files go with them, and tagged images no container uses, which have to be pulled or built again.

Named volumes are never removed, by any setting. A name means someone chose to keep that data, and it is usually a database nothing can rebuild. Volumes are removed one by one by name, after checking each for the label Docker puts on anonymous volumes, and never with `docker volume prune`, which removed named volumes in older Docker versions. `docker volume rm` runs without force, so Docker refuses a volume a container has started using.

Cleaning by hand shows each kind with its size and asks for confirmation. Automatic cleanup includes Docker only when its own switch is on, which is off by default and never turned on by an update. It then follows the folder schedule: the same interval, paused by the same switch, and started early by low space only when **Clean right away when low** is on ([0011](0011-low-space-alerts-and-cleanup.md)). The unused wait becomes an age filter, so data newer than the wait stays, and build cache used within the wait stays. As with folders, turning the switch on starts the interval and removes nothing.

Headroom never starts Docker. While it is stopped, nothing is cleaned and the interval stays open, so the first check after Docker starts does the cleanup.

## Reason

[0003](0003-artifact-ownership-and-cache-preservation.md) preserves shared caches because they save rebuild time, and Docker's build cache is one. It is included here for two reasons. Docker tracks when each cache record was last used, so the automatic run removes only records idle for the whole wait, which a folder scan cannot know about sccache or a package store. And a person cleaning by hand sees the build cache as its own line with its size before confirming.

Folder cleanup rests on Headroom's own observation of file activity ([0002](0002-observation-based-protection.md)). Docker data has no such observation, so Headroom does not judge it. It limits itself to the categories Docker itself reports as unused and lets Docker enforce that when each command runs.

## Consequences

Docker removals can't be restored, and History records them by kind, with the size Docker reported, instead of by path. Sizes in Settings are Docker's rounded estimates and layers shared between images can make the freed space differ.

The age filter is Docker's: for images, containers, and volumes it compares creation time, not last use. An old image used an hour ago by a container that has since been removed is still old. That is one reason tagged images and stopped containers sit behind their own switch.

Space freed inside Docker's disk image returns to macOS when Docker Desktop compacts the image, which it does on its own schedule. Free space on the Mac can lag behind what History says was reclaimed.

Only the `docker` command and whichever daemon its current context points at are covered. Other contexts, Podman, and remote daemons are left alone.
