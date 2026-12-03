# 0014 Docker cleanup through Docker's own commands

Status: accepted. Extends the cleanup scope in 0003 and the schedule in 0004.

## Context

Agent sessions start throwaway containers for databases and test suites, and what those leave behind lives inside Docker's disk image, where no folder scan can see it. On the maintainer's Mac on December 3, 2026, Docker held 7.2 GB in anonymous volumes no container used, next to 1.3 GB in four named volumes that hold real databases and 4.0 GB in five tagged images that test suites pull again when missing. Headroom had found none of it, and the only way to get it back was to know the right `docker` commands and which of them are safe.

## Decision

Offer Docker cleanup in Settings, shown only when a `docker` command is installed. Headroom reads `docker system df` and removes through `docker` itself; it never touches Docker's disk image or data directory. Docker decides what is unused at the moment of removal, so a container started after the report keeps its data.

Three kinds of data are included by default, because nothing refers to them: untagged images, anonymous volumes no container uses, and unused build cache. Two more need their own switch, because they cost something to lose: stopped containers, whose own files go with them, and tagged images no container uses, which have to be pulled or built again.

Named volumes are never removed, by any setting. A name means someone chose to keep that data, and it is usually a database nothing can rebuild. Volumes are removed one by one by name, after checking each for the label and the name Docker gives anonymous volumes, and never with `docker volume prune`, which removed named volumes in older Docker versions. `docker volume rm` runs without force, so Docker refuses a volume a container has started using.

Cleaning by hand shows each kind with its size and asks for confirmation, then removes exactly the kinds the confirmation listed, without any wait. Automatic cleanup includes Docker only when its own switch is on, which is off by default, never turned on by an update, and asks for confirmation when turned on. It then follows the folder schedule: the same interval, paused by the same switch, and started early by low space only when **Clean right away when low** is on ([0011](0011-low-space-alerts-and-cleanup.md)). As with folders, the check that turns it on starts the interval and removes nothing. The claim on the interval and the run happen under the same process lease, so a check that finds another Headroom process running leaves the interval open, and folder results from that check are still reported.

The unused wait means something different for each kind, because Docker keeps different times for each:

- **Anonymous volumes:** seen unused by Headroom for the wait. Docker records no time a volume stopped being used, and its creation time says nothing about it, so Headroom observes them itself, as it does folders ([0002](0002-observation-based-protection.md)). At every schedule check, about five minutes apart, it lists the anonymous volumes no container uses, records when it first saw each one so, and forgets any that are in use again or gone. A due run removes only those first seen at least the wait earlier. The watching has to be unbroken, by the same rule as folders: checks no more than ten minutes apart while the Mac is awake. After a quit, a crash, or a stretch where Docker answered but couldn't list its volumes, every record is dropped and each wait starts over, because a container may have used a volume meanwhile. A Docker on this Mac that is stopped doesn't break it, since nothing can use a volume then. A daemon on another machine that can't be reached does, because its containers may be running all the same. For the same reason this Mac's sleep counts as watched only for a Docker on this Mac. Turning Docker's automatic switch off drops every record.
- **Stopped containers:** stopped for the wait. `docker container prune --filter until=` compares creation time, so Headroom instead reads when each stopped container finished from `docker inspect` (creation time for one that never started), and removes those stopped at least the wait ago by ID with `docker rm`, without force and without `-v`. A time it can't read keeps the container. A volume such a container held becomes unused only once the container is gone, so it waits a further full wait before it goes.
- **Build cache:** not used for the wait, which Docker tracks for each record.
- **Images:** created before the wait. Docker doesn't track when an image was last used, so an old image a removed container used an hour ago is still old.

Build cache is pruned on the daemon's own builder, the one the report measures. `docker builder prune` is buildx, and buildx prunes whichever builder `docker buildx use` last chose, which can be a container or cloud builder. Buildx names the daemon's own builder after the current Docker context, so Headroom passes `--builder` with the context's name and first checks with `docker buildx inspect` that this builder uses the `docker` driver on that context. The builder named `default` is not the right choice: it belongs to the context named `default`, which Docker Desktop points at the same daemon but other setups need not. Without buildx the plain `docker builder prune` goes to the daemon. When neither can be established, build cache is left alone.

Headroom never starts Docker. It checks the daemon with `docker version` before reading or removing anything. While Docker is stopped, nothing is cleaned and the interval stays open, so the first check after Docker starts does the cleanup. A daemon that answers but whose disk usage report times out after two minutes or can't be read is shown as such in Settings, not as stopped. So is a daemon on another machine that can't be reached: only a socket on this Mac that doesn't answer counts as stopped.

Headroom looks for `docker` in `/usr/local/bin`, `/opt/homebrew/bin`, `/opt/local/bin`, `~/.docker/bin`, `~/.rd/bin`, and `/Applications/Docker.app/Contents/Resources/bin`, in that order. An app's PATH includes none of them.

## Reason

[0003](0003-artifact-ownership-and-cache-preservation.md) preserves shared caches because they save rebuild time, and Docker's build cache is one. It is included here for two reasons. Docker tracks when each cache record was last used, so the automatic run removes only records idle for the whole wait, which a folder scan cannot know about sccache or a package store. And a person cleaning by hand sees the build cache as its own line with its size before confirming.

Folder cleanup rests on Headroom's own observation of file activity ([0002](0002-observation-based-protection.md)). Docker data has no file activity to watch, so Headroom limits itself to the kinds Docker reports as unused and lets Docker enforce that when each command runs. Where Docker's own times would mislead, Headroom uses a better one: its own observation for volumes and the stop time for containers.

## Consequences

Docker removals can't be restored, and History records them by kind, with the size Docker reported, instead of by path. Sizes for volumes and containers removed by name come from the usage report read just before; if that report is unavailable the removal is still recorded, with its size marked unknown. Untagged images are pruned before tagged ones, so History credits each kind separately. Sizes in Settings are Docker's rounded estimates and layers shared between images can make the freed space differ.

Volumes are recognized as anonymous only when they carry Docker's anonymous label and have the 64-character hex name Docker gives every anonymous volume. A named volume someone labelled by hand stays.

Space freed inside Docker's disk image returns to macOS when Docker Desktop compacts the image, which it does on its own schedule. Free space on the Mac can lag behind what History says was reclaimed.

Only the `docker` command and whichever daemon its current context points at are covered. Other contexts, Podman, and remote daemons are left alone.
