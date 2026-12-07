# Headroom

[![License: Apache-2.0](https://img.shields.io/badge/license-Apache--2.0-blue.svg)](LICENSE)
[![CI](https://github.com/HelpsHelps2/Headroom/actions/workflows/ci.yml/badge.svg)](https://github.com/HelpsHelps2/Headroom/actions/workflows/ci.yml)
[![Latest release](https://img.shields.io/github/v/release/HelpsHelps2/Headroom)](https://github.com/HelpsHelps2/Headroom/releases/latest)

Headroom finds stale build output across your repositories and agent worktrees and gives the space back. It removes `node_modules` and Cargo `target` folders from worktrees nobody is using, and leaves source, branches, lockfiles, and shared compiler and package caches alone. It can also remove whole worktrees whose work is already merged, always after your review, and clean up Docker data nothing uses.

It is a native Mac menu bar utility with one narrow window: a disk ring, one button, and a review of exactly what will be deleted.

<p align="center">
  <img src="docs/images/disk.png" width="250" alt="Disk tab: a ring showing stale build output and a Reclaim button">
  <img src="docs/images/review.png" width="250" alt="Review plan listing each folder to delete, grouped by worktree">
  <img src="docs/images/worktrees.png" width="250" alt="Worktrees tab: a branch graph with sizes and the reason anything is kept">
</p>

Downloads: [GitHub Releases](https://github.com/HelpsHelps2/Headroom/releases)

## Build from source

Requires Apple Silicon, macOS 26+, and the currently validated Xcode 27 / Swift 6.4 toolchain.

```sh
bash scripts/build-app.sh
open dist/Headroom.app
```

Headroom lives in the menu bar and opens its window at launch. Choose **Add folder** and pick the folders that hold your repositories or worktrees (for example `~/code` or `~/.t3/worktrees`). The first scan takes about a minute for a few hundred worktrees. Nothing is deleted until you press **Reclaim**, review the plan, and confirm.

```sh
bash scripts/test.sh
open dist/Headroom.app --args --demo
dist/Headroom.app/Contents/MacOS/Headroom --demo --snapshot /tmp/headroom-shots
```

Demo mode uses labeled example data and simulates cleanup without deleting anything. `--snapshot` captures every screen in light and dark appearances; without `--demo` it captures a real inventory read-only and skips the sweep screens.

## What it removes

A folder is eligible only when every check passes. Otherwise it is kept and the interface says why.

- **Shared rules:** inside a Git worktree under a watched folder; not written for 24 hours (configurable, and you can skip it for worktrees you select); no process has an open file or working directory in the worktree; not pinned; worktree not locked; nothing inside is tracked by Git; no symbolic link in its path; on the same volume. Everything is checked again immediately before deletion, and the folder's identity, size, and file count must match the review.
- **`node_modules`:** beside a `package.json`, with a lockfile in the project or above it in the same worktree, ignored by Git, and containing an actual install. Symbolic links inside are removed, never followed, so workspace packages and `.bin` targets survive. Hard-linked store files are not counted as reclaimable.
- **Cargo `target`:** a standard private layout (`debug`, `release`, `tmp`, `rust-analyzer`) with Cargo build evidence in either the layout Cargo used before 1.100 or the one it uses since, no output redirection in Cargo configuration or environment, and no held Cargo build lock. Anything else inside, such as a Postgres `pgdata` directory, keeps the folder.

Never touched: `~/.cargo`, sccache, `~/.npm`, `~/.bun`, pnpm and Yarn stores, and any path in the matching environment variables.

## What can remove a whole worktree

The **Merged** filter on the Worktrees tab offers a worktree only when every rule passes. Everything else appears under **Kept** with its reason, and **The rules** shows how many worktrees each rule keeps right now. This never runs automatically.

- **Merged:** its commit is in origin's default branch, `main`, `master`, or `staging`, or is part of a pull request merged into one of them. A matching branch name doesn't count. Pull requests are read with your own GitHub CLI (`gh`) when you have it; without it, or offline, only branches are checked and the rest stay.
- **Nothing uncommitted:** no changed or untracked files, including ones a repository's settings hide from `git status`.
- **No mandatory age limit:** recently used worktrees can be selected immediately. They start unchecked unless all known agent sessions explicitly finished after the latest file change, commit, or checkout. Without agent context, seven days of inactivity is only a recommendation threshold.
- **Nothing has it open:** no terminal, editor, running process, or known active agent session.
- **Not protected:** not the main checkout, not marked Always Keep, and not locked in Git.
- **Nothing else inside:** no other worktree, repository, or submodule anywhere in its folders, including ignored ones like build output.

If any check can't finish, the worktree stays.

Optional local integrations add context; no agent app is required:

- **T3 Code:** reads settlement/archive metadata and run state, including child tasks and all threads sharing a worktree. Older database layouts provide context without claiming completion.
- **Codex:** reads thread working directories and explicit archive timestamps from its local state database. An unarchived thread is not assumed finished. Nothing ever archives threads T3 Code started or review guardians and spawned subagents, so a T3-started thread follows T3's record when T3 has one for its folder, and a helper follows another thread in its folder, or one that contains it, when there is one. Without that, they count like any other thread. Live process checks still apply to archived threads.
- **Claude Code:** reads local session registration files and checks their processes. Idle but live sessions protect their worktrees; stale registration files do not establish completion. Claude has no completion signal used by this adapter.

Headroom reads only metadata, not conversations or credentials, and never modifies agent databases. It supports standard local locations plus `CODEX_HOME` and `CLAUDE_CONFIG_DIR`. Missing integrations are optional; unreadable or unsupported installed metadata keeps cleanup blocked until inspection succeeds. Unknown completion starts the worktree unchecked. Worktrees with other ignored files also remain unchecked. Agent context is read again before deletion. Automatic build-output cleanup retains its configured inactivity wait; agent completion never authorizes automatic whole-worktree removal.


Removal runs `git worktree remove` without `--force`, after applying every rule again. The branch and commits stay, and History has a **Restore** button that recreates the worktree. If nothing else holds a commit, Headroom keeps it with a private `refs/headroom/restore/` ref. Ignored files can't be restored. `.env` and `.env.*` files don't block removal, but the review names them. Build output and test results don't block it either. Other ignored files, such as screenshots, leave the worktree unchecked until you choose it.

## Docker

Containers that agents start for databases and tests leave data inside Docker's disk image, where a folder scan can't see it. When a `docker` command is installed, Settings shows how much of it nothing uses, and **Clean…** removes it after a confirmation that lists each kind with its size.

- **Included:** untagged images, anonymous volumes no container uses, and unused build cache.
- **Only if you turn it on:** stopped containers, whose own files go with them, and tagged images no container uses, which are pulled or built again when needed.
- **Never:** named volumes, which usually hold a database, and anything a container is using. Headroom never starts Docker, and cleans nothing while it is stopped.

**Clean with automatic cleanup** is off by default and asks for confirmation when you turn it on. With it on, Docker follows the automatic schedule: at most once per **Clean at most every**, earlier only when space is low and **Clean right away when low** is on, and not at all while automatic cleanup is off or paused. Turning it on starts the interval and removes nothing. **Clean when unused for** means something different for each kind, because Docker keeps different times for each:

- **Anonymous volumes:** Headroom has seen them unused for that long. Docker doesn't record when a volume stopped being used, so Headroom watches for itself: it notes each unused one at every check, about five minutes apart, and removes it at the first run at least that long after it was first noted. Quitting Headroom starts that wait over, because nothing was watching; so does losing the connection to a Docker on another machine, or this Mac sleeping while that one runs on. A stopped Docker on this Mac doesn't. A volume a stopped container held becomes unused only once the container is removed, so it waits another full period after that.
- **Stopped containers:** stopped for that long, going by when each one exited.
- **Build cache:** not used for that long.
- **Images:** created that long ago. Docker doesn't track when an image was last used.

Cleaning by hand has no wait. Headroom removes through `docker` itself, so Docker decides what is unused at that moment. Build cache is pruned on the builder Docker's own disk usage report measures, the one named after the current Docker context, never on a builder `docker buildx use` picked. These removals can't be restored. Docker Desktop returns the freed space to macOS when it next compacts its disk image, so free space can lag behind History.

Headroom looks for `docker` in `/usr/local/bin`, `/opt/homebrew/bin`, `/opt/local/bin`, `~/.docker/bin`, `~/.rd/bin`, and `/Applications/Docker.app/Contents/Resources/bin`.

## Using it

- **Scanning:** the arrow at the top left spins while Headroom scans. Click it, or press ⌘R, to scan now.
- **Disk:** the ring is your disk. Amber is stale build output. The center button opens the review. **Clean now** (on the Disk screen and in the menu bar menu) reviews stale output together with output built in the last 24 hours, for when you need the space today.
- **Review:** a diff of the plan grouped by worktree. Click a line to exclude it. The terminal button copies the plan as a `headroom-cli` command.
- **Worktrees:** every repository's worktrees as branch graphs. Check worktrees to review just those; Shift-click selects a range. Stale rows and rows only waiting out the 24 hours can be checked, and checking a waiting row removes it now. Other kept rows are locked and show the reason, for example `in use by bun · pid 51807`. Right-click a row to quit the process holding it, always keep it, or reveal it in Finder.
- **Sweeping:** folders are removed one at a time. A folder that becomes active mid-run is skipped. **Stop after this folder** stops between folders.
- **History:** space reclaimed this month, free space over 14 days, and every run with what it skipped.
- **Updates:** Headroom checks for a new version once a day and installs it in the background when it is idle. Each update must be signed with the project's update key and the same Developer ID. Turn automatic installs off, or check now, in Settings.
- **Menu bar:** free space next to the ring, updated every 10 seconds. The ring is normal with plenty of room, amber under twice your low-space level, and red under it, which is 100 GB and 50 GB by default.
- **Low disk space:** Headroom asks for notification permission when it opens. Notifications only work from the Applications folder, because macOS refuses them elsewhere. When free space falls under the level you choose in Settings (50 GB by default, or off), Headroom checks once a minute and sends a notification saying how much build output can be cleaned. With **Clean right away when low** on, it cleans first and alerts only if that didn't fix it. That option is off by default, and it can start a cleanup sooner than **Clean at most every**, largest folders first, until free space reaches twice the level. It still cleans only eligible output in folders marked automatic, after the unused wait. Low space never relaxes a protection.
- **Automatic cleanup:** off by default. Turning it on asks for confirmation, then deletes eligible build output without a review, in watched folders marked automatic, once nothing has built, installed, or opened files in the project for the time you choose. It cleans at most as often as you choose, and never removes whole worktrees. It requires observations no more than ten minutes apart while the Mac is awake, so Headroom rescans every five minutes while it is on, at background priority; otherwise it rescans every 30 minutes and when you open the window.

Deletion is permanent. Expect to run `npm install` (or your package manager) or a fresh build in a cleaned worktree. Sizes are allocated-size estimates; APFS clones and snapshots can make actual freed space differ.

## CLI

The bundled `headroom-cli` uses the same inventory, protections, and history as the app:

```sh
dist/Headroom.app/Contents/MacOS/headroom-cli scan
dist/Headroom.app/Contents/MacOS/headroom-cli worktrees
dist/Headroom.app/Contents/MacOS/headroom-cli history
dist/Headroom.app/Contents/MacOS/headroom-cli docker
dist/Headroom.app/Contents/MacOS/headroom-cli clean --yes /absolute/path/node_modules /absolute/path/target
```

`scan [folder ...]` replaces the watched folders with manual-only ones. `worktrees [folder ...]` does the same and reports each worktree's verdict and reason; removing them happens in the app. `docker` reports what Docker can give back, and `docker --yes` removes the kinds your settings include, without the automatic wait, as cleaning by hand in the app does. Set `HEADROOM_STATE_DIR` to use a separate database, for example to inspect folders read-only without changing the app's settings.

## Limits

Protection is observation-based and best effort: a build can start after the final check. Unknown or incomplete observations always keep a folder. Only `node_modules`, Cargo `target`, and Docker data are supported; SwiftPM `.build`, Xcode DerivedData, `.next`, and `dist` are deferred. A brand-new untracked `package.json` is found once something is staged or committed in that worktree.

Local builds are ad-hoc signed; releases are Developer ID signed and notarized ([Releasing](docs/releasing.md)). Open at login needs the app installed in Applications. The separate authenticated XPC worker described in the architecture is not implemented; the app's engine and the CLI share one core and exclude each other with a file lease.

## Planning

- [Product brief](docs/product-brief.md)
- [Architecture](docs/architecture.md)
- [Decision records](docs/decisions/README.md)
- [Implementation plan](docs/implementation-plan.md)
- [Local validation and remaining limits](docs/validation.md)
- [Releasing](docs/releasing.md)
- [Design references](docs/design/utility-round-2.html)

## Contributing

Headroom is open source and welcomes issues and pull requests. Read [CONTRIBUTING.md](CONTRIBUTING.md) first and follow the [code of conduct](CODE_OF_CONDUCT.md). Report anything deleted that should have been kept privately, as described in [SECURITY.md](SECURITY.md).

## License

Apache-2.0. See [LICENSE](LICENSE) and [NOTICE](NOTICE). The complete local feature set is open source, works offline, and requires no account.
