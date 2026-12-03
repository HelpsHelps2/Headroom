import Foundation

public actor Engine {
    private let store: StateStore
    private let scanner: Scanner
    private let directory: URL
    private let activityProvider: @Sendable () -> ActivitySnapshot
    private let clock: @Sendable () -> Date
    private var inventory = Inventory.empty
    private let discovery = DiscoveryCache()
    private let inspector: WorktreeInspector
    private let docker: Docker
    private let home: String
    private var worktrees: [WorktreeStatus] = []
    /// Times the Mac slept while this process kept running. Nothing can use a folder then, so these do not break observation.
    private var sleeps: [DateInterval] = []
    /// A low-space run that removed nothing is not retried every check, which would only fill History with the same skips.
    private var lowSpaceRetry: Date = .distantPast
    private var dockerRetry: Date = .distantPast
    static let lowSpaceBackoff: TimeInterval = 3600
    /// Longest unobserved awake stretch that keeps an observation continuous.
    static let gapLimit: TimeInterval = 600

    public init(directory: URL = Paths.defaultState,
                home: String = FileManager.default.homeDirectoryForCurrentUser.path,
                activity: @escaping @Sendable () -> ActivitySnapshot = { ActivitySnapshot.capture() },
                clock: @escaping @Sendable () -> Date = { Date() },
                pullRequests: PullRequestCache = PullRequestCache(),
                agents: (@Sendable () -> AgentContext)? = nil,
                docker: Docker? = nil) throws {
        self.directory = directory; self.store = try StateStore(directory: directory)
        self.docker = docker ?? Docker(home: home); self.home = home
        let contexts: @Sendable () -> AgentContext = agents ?? { AgentContextReader(home: home).capture() }
        self.scanner = Scanner(home: home)
        self.activityProvider = {
            var snapshot = activity()
            let context = contexts()
            snapshot.agents = context
            snapshot.failure = snapshot.failure ?? context.failures.first
            return snapshot
        }
        self.clock = clock
        self.inspector = WorktreeInspector(pullRequests: pullRequests, agents: contexts)
    }
    public func preferences() throws -> Preferences { try store.preferences() }
    public func save(_ preferences: Preferences) throws {
        let lease = try ProcessLease(path: directory.appendingPathComponent("operation.lock").path)
        defer { withExtendedLifetime(lease) {} }
        try store.save(preferences)
        // The app runs no schedule checks while automatic cleanup is off, so the Docker interval is dropped here, when
        // the setting changes. Turning it back on then starts a fresh interval instead of cleaning at the next check.
        if !preferences.cleansDockerAutomatically { try store.forgetDocker() }
    }
    public func history() throws -> [HistoryEntry] { try store.history() }
    public func space(since: Date) throws -> [SpaceSample] { try store.space(since: since) }
    /// Records a sleep the calling process lived through. Only a process that stayed running can vouch that it watched.
    public func recordSleep(_ interval: DateInterval) {
        sleeps.append(interval)
        sleeps = Array(sleeps.suffix(64))
    }
    /// True when every awake stretch between `seen` and `now` is within `gapLimit`, counting recorded sleeps as watched.
    static func continuous(seen: Date, now: Date, sleeps: [DateInterval], gapLimit: TimeInterval = gapLimit) -> Bool {
        guard now >= seen else { return false }
        var cursor = seen
        for sleep in sleeps.sorted(by: { $0.start < $1.start }) where sleep.end > cursor && sleep.start < now {
            if sleep.start.timeIntervalSince(cursor) > gapLimit { return false }
            cursor = max(cursor, sleep.end)
        }
        return now.timeIntervalSince(cursor) <= gapLimit
    }
    public func scan(progress: Scanner.Progress? = nil) throws -> Inventory {
        let lease = try ProcessLease(path: directory.appendingPathComponent("operation.lock").path)
        defer { withExtendedLifetime(lease) {} }
        try store.recoverInterrupted()
        let preferences = try store.preferences(), now = clock()
        try store.pruneObservations(now: now)
        var result = scanner.scan(preferences: preferences, activity: activityProvider(), now: now, progress: progress, discovery: discovery)
        let sleeps = self.sleeps
        for index in result.artifacts.indices {
            let since = try store.observed(result.artifacts[index], now: now) { Self.continuous(seen: $0, now: now, sleeps: sleeps) }
            result.artifacts[index].firstObserved = since
        }
        inventory = result
        try store.recordSpace(.init(date: now, capacity: result.capacity, available: result.available))
        return result
    }
    /// `skippingWait` lets a person remove chosen output before the keep window ends. Automatic cleanup never skips it.
    public func plan(paths: Set<String>, skippingWait: Set<String> = [], automatic: Bool = false) throws -> CleanupPlan {
        let preferences = try store.preferences(), now = clock()
        guard now.timeIntervalSince(inventory.scannedAt) < 300 else { throw HeadroomError.message("Scan again before preparing cleanup.") }
        let skipping = automatic ? [] : skippingWait.intersection(paths)
        let candidates = inventory.artifacts.filter { artifact in
            guard paths.contains(artifact.path) else { return false }
            if automatic { return artifact.eligibleForAutomaticCleanup(in: preferences, now: now) }
            return artifact.eligible(skippingWait: skipping.contains(artifact.path))
        }
        guard !candidates.isEmpty else { throw HeadroomError.message("No selected output is eligible. Protected items stay in place.") }
        return .init(id: UUID(), createdAt: now, candidates: candidates, preferences: preferences, automatic: automatic,
                     skippingWait: skipping.intersection(candidates.map(\.path)))
    }
    /// Cleans what automatic cleanup may remove, at most once per interval. A check with nothing ready does not use up
    /// the interval, so output that becomes idle later is cleaned at the next check instead of a full interval later.
    public func runScheduleIfDue() throws -> [HistoryEntry] {
        let output = try cleanOutputIfDue()
        // Folder entries are already in History. A Docker step that can't run, for instance because another Headroom
        // process holds the lease, must not hide them from the caller. Its interval stays open for the next check.
        do { return try output + cleanDockerIfDue() } catch {
            if output.isEmpty { throw error }
            return output
        }
    }
    private func cleanOutputIfDue() throws -> [HistoryEntry] {
        let preferences = try store.preferences(), now = clock()
        guard preferences.scheduled, !preferences.paused else { return [] }
        let eligible = inventory.artifacts.filter { $0.eligibleForAutomaticCleanup(in: preferences, now: now) }
        let started = try store.scheduleStarted()
        guard try claimSchedule(interval: preferences.intervalHours * 3600, ready: !eligible.isEmpty) else {
            // The first check after turning it on only starts the interval, and low space does not change that.
            return started ? try cleanForLowSpace(eligible: eligible, preferences: preferences, now: now) : []
        }
        return try execute(plan(paths: Set(eligible.map(\.path)), automatic: true))
    }
    /// Runs before the interval is up when the person opted in and free space is low. It only narrows what the schedule
    /// would remove anyway: the candidates have already passed every check, including the wait.
    private func cleanForLowSpace(eligible: [Artifact], preferences: Preferences, now: Date) throws -> [HistoryEntry] {
        let space = DiskSpace(capacity: inventory.capacity, available: inventory.available)
        guard preferences.cleansWhenLow, now >= lowSpaceRetry, LowSpace.isLow(space, preferences),
              let diskPath = preferences.roots.first?.path,
              let disk = try? FileInspection.metadata(URL(fileURLWithPath: diskPath).resolvingSymlinksInPath().path) else { return [] }
        // Free space is measured on one volume. Output on another would not help it.
        let sameVolume = eligible.filter { $0.identity.device == UInt64(disk.st_dev) }
        let chosen = LowSpace.selection(from: sameVolume, space: space, preferences: preferences)
        guard !chosen.isEmpty else { return [] }
        let entries = try execute(plan(paths: Set(chosen.map(\.path)), automatic: true))
        if !entries.contains(where: { $0.outcome == "Cleaned" }) { lowSpaceRetry = now.addingTimeInterval(Self.lowSpaceBackoff) }
        return entries
    }
    private func claimSchedule(interval: TimeInterval, ready: Bool) throws -> Bool {
        let lease = try ProcessLease(path: directory.appendingPathComponent("operation.lock").path)
        defer { withExtendedLifetime(lease) {} }
        return try store.scheduleDue(now: clock(), interval: interval, ready: ready)
    }
    // MARK: Docker

    /// Read-only, and off the actor: Docker can take seconds to answer.
    public nonisolated func dockerReport() -> DockerReport { docker.report() }
    /// A person's own cleanup, without the automatic wait. `categories` is exactly what they confirmed, not the stored
    /// setting, which can change while a confirmation is open.
    public func reclaimDocker(_ categories: Set<DockerCategory>) throws -> [HistoryEntry] {
        let lease = try ProcessLease(path: directory.appendingPathComponent("operation.lock").path)
        defer { withExtendedLifetime(lease) {} }
        switch docker.daemon() {
        case .ready: break
        case .notInstalled: throw HeadroomError.message("Docker isn't installed.")
        case .notRunning: throw HeadroomError.message("Docker isn't running, so there is nothing to clean.")
        case .unreadable: throw HeadroomError.message("Docker didn't answer. Nothing was removed. Try again in a moment.")
        }
        return try record(docker.reclaim(categories), automatic: false)
    }
    private func cleanDockerIfDue() throws -> [HistoryEntry] {
        let preferences = try store.preferences(), now = clock()
        guard preferences.cleansDockerAutomatically else { return [] }
        // With no watched folder nothing is scanned, so the last scan's reading is missing or from before the folders
        // were removed. The scanner measures the home volume then too.
        let scanned = !preferences.roots.isEmpty && inventory.capacity > 0
        let space = scanned ? DiskSpace(capacity: inventory.capacity, available: inventory.available) : DiskSpace.read(path: home)
        let early = preferences.cleansWhenLow && LowSpace.isLow(space, preferences) && now >= dockerRetry
        let wait = preferences.keepHours * 3600, categories = preferences.docker.categories
        // Every check looks, not only a due one, so a volume used and dropped between runs is noticed.
        let unused = categories.contains(.volumes) ? try observeDockerVolumes(now: now) : [:]
        // The claim and the run share one lease, so a lease held elsewhere leaves the interval open instead of using it up.
        let lease = try ProcessLease(path: directory.appendingPathComponent("operation.lock").path)
        defer { withExtendedLifetime(lease) {} }
        // A stopped Docker doesn't use up the interval: the first check after it starts cleans.
        let docker = docker
        guard try store.dockerDue(now: now, interval: preferences.intervalHours * 3600, early: early,
                                  ready: { docker.daemon() == .ready }) else { return [] }
        let volumes = Set(unused.filter { now.timeIntervalSince($0.value) >= wait }.keys)
        let entries = try record(docker.reclaim(categories, unusedFor: wait, volumes: volumes, now: now), automatic: true)
        if early, entries.isEmpty { dockerRetry = now.addingTimeInterval(Self.lowSpaceBackoff) }
        return entries
    }
    /// Docker records no time a volume stopped being used, and its creation time says nothing about that. As with
    /// folders (0002), Headroom goes by its own observation: a volume goes once these checks have seen it unused for
    /// the whole wait, without a gap in the watching. A quit, a crash, or checks that couldn't list volumes break that
    /// and every wait starts over, because a container may have used a volume meanwhile. A stopped daemon doesn't:
    /// nothing can use a volume then. Nor does this Mac's sleep, for a daemon on this Mac. A daemon on another machine
    /// keeps running through it, so there a sleep is a gap like any other.
    /// Returns the unused anonymous volumes and when each was first seen so.
    private func observeDockerVolumes(now: Date) throws -> [String: Date] {
        let sleeps = sleeps.isEmpty || docker.isLocal() ? sleeps : []
        let unused: [String]?
        switch docker.daemon() {
        case .ready:
            guard let listed = docker.unusedAnonymousVolumes() else { return [:] }
            unused = listed
        case .notRunning: unused = nil
        case .notInstalled, .unreadable: return [:]
        }
        return try store.observeUnusedVolumes(unused, now: now) { Self.continuous(seen: $0, now: now, sleeps: sleeps) }
    }
    private func record(_ result: DockerReclaim, automatic: Bool) throws -> [HistoryEntry] {
        let run = UUID().uuidString
        let entries = DockerCategory.allCases.compactMap { category -> HistoryEntry? in
            guard let bytes = result.bytes[category] else { return nil }
            return .init(id: UUID().uuidString, date: clock(), path: HistoryEntry.dockerPrefix + category.title, outcome: "Cleaned",
                         detail: result.unsized.contains(category) ? HistoryEntry.dockerUnsized : "Removed with Docker's own cleanup. Named volumes were kept.",
                         bytes: bytes, run: run, automatic: automatic)
        }
        for entry in entries { try store.record(entry) }
        return entries
    }

    // MARK: Whole worktrees

    /// Applies the worktree rules to everything the last scan found. Read-only, and off the actor so scans can continue meanwhile.
    public func surveyWorktrees() async throws -> [WorktreeStatus] {
        let roots = inventory.worktrees
        guard !roots.isEmpty else { return worktrees }
        let preferences = try store.preferences(), artifacts = inventory.artifacts, now = clock()
        let activity = activityProvider(), inspector = self.inspector
        let result = await Task.detached(priority: .utility) {
            inspector.survey(roots: roots, preferences: preferences, activity: activity, artifacts: artifacts, now: now)
        }.value
        worktrees = result
        return result
    }
    /// There is deliberately no automatic path to this: removing a worktree always follows a person's review.
    public func planWorktreeRemoval(tops: Set<String>, approvingIgnored: Set<String> = []) throws -> WorktreeRemovalPlan {
        try planWorktreeRemoval(reviewed: worktrees.filter { tops.contains($0.top) }, approvingIgnored: approvingIgnored)
    }
    /// Plans from the statuses a person actually saw, not the latest survey, which may have refreshed during the review.
    /// `approvingIgnored` also records explicit selection of recent work or uncertain agent completion.
    public func planWorktreeRemoval(reviewed: [WorktreeStatus], approvingIgnored: Set<String> = []) throws -> WorktreeRemovalPlan {
        let candidates = reviewed.filter { $0.verdict == .ready || ($0.verdict == .needsLook && approvingIgnored.contains($0.top)) }
        guard !candidates.isEmpty else { throw HeadroomError.message("No selected worktree can be removed. Scan again and review the reasons.") }
        return .init(candidates: candidates, approvedIgnored: approvingIgnored.intersection(candidates.map(\.top)))
    }
    /// Removes reviewed worktrees one at a time, applying every rule again immediately before each one.
    public func removeWorktrees(_ plan: WorktreeRemovalPlan, progress: (@Sendable (HistoryEntry) -> Void)? = nil) throws -> [HistoryEntry] {
        let lease = try ProcessLease(path: directory.appendingPathComponent("operation.lock").path)
        defer { withExtendedLifetime(lease) {} }
        let preferences = try store.preferences(), run = UUID().uuidString, known = Array(inventory.worktrees.keys)
        var entries: [HistoryEntry] = []
        for reviewed in plan.candidates {
            if Task<Never, Never>.isCancelled { break }
            var entry = HistoryEntry(id: UUID().uuidString, date: clock(), path: reviewed.top, outcome: "Skipped", detail: "", bytes: 0, run: run, automatic: false)
            do {
                guard preferences.roots.contains(where: { $0.path == reviewed.root && Paths.contains($0.path, reviewed.top) }) else {
                    throw HeadroomError.message("Worktree is outside its approved scan root.")
                }
                let repository = inspector.repository(top: reviewed.top, now: clock())
                let fresh = inspector.inspect(top: reviewed.top, root: reviewed.root, repository: repository, preferences: preferences,
                                              activity: activityProvider(), artifacts: inventory.artifacts, known: known, now: clock())
                guard fresh.verdict != .kept else { throw HeadroomError.message(fresh.reason ?? "It no longer meets the rules.") }
                guard (fresh.lastUsed ?? .distantPast) <= (reviewed.lastUsed ?? .distantPast) else { throw HeadroomError.message("Its files or checkout changed since review.") }
                guard fresh.agentRevision == reviewed.agentRevision else { throw HeadroomError.message("Its agent context changed since review.") }
                guard fresh.head == reviewed.head else { throw HeadroomError.message("Its commit changed since review.") }
                // Everything unrestorable that goes must have been on the review screen.
                guard Set(fresh.envFiles).isSubset(of: reviewed.envFiles), Set(fresh.otherIgnored).isSubset(of: reviewed.otherIgnored),
                      fresh.verdict == .ready || plan.approvedIgnored.contains(reviewed.top) else {
                    throw HeadroomError.message("Its review requirements changed. Review the worktree again.")
                }
                if let repository { try inspector.preserveCommit(top: fresh.top, head: fresh.head, repository: repository) }
                let restore = WorktreeRestore(top: fresh.top, common: fresh.common, branch: fresh.branch, head: fresh.head)
                entry.restore = restore
                entry.outcome = "Cleaning"; entry.detail = "Removing the worktree."
                try store.record(entry)
                // Never --force: Git makes its own check and refuses changes, locks, and submodules.
                let result = try Command.git(fresh.common, WorktreeInspector.removeArguments(top: fresh.top), timeout: 900)
                guard result.status == 0 else {
                    let exists = FileManager.default.fileExists(atPath: fresh.top + "/.git")
                    entry.outcome = exists ? "Skipped" : "Interrupted"; entry.restore = nil
                    throw HeadroomError.message(result.error.trimmingCharacters(in: .whitespacesAndNewlines))
                }
                entry.outcome = "Cleaned"; entry.bytes = fresh.bytes
                var detail = fresh.branch.map { "Worktree removed. Branch \($0) stays." } ?? "Worktree removed. Its commit stays in the repository."
                let gone = fresh.envFiles + fresh.otherIgnored
                if !gone.isEmpty { detail += " Also removed: \(gone.joined(separator: ", "))." }
                entry.detail = detail
            } catch {
                if entry.outcome == "Cleaning" { entry.outcome = "Interrupted" }
                entry.detail = error.localizedDescription
            }
            try store.record(entry); entries.append(entry)
            progress?(entry)
        }
        worktrees.removeAll { status in entries.contains { $0.path == status.top && $0.outcome == "Cleaned" } }
        inventory = .empty
        if let space = try? FileManager.default.attributesOfFileSystem(forPath: plan.candidates.first?.root ?? "/") {
            try? store.recordSpace(.init(date: clock(), capacity: (space[.systemSize] as? NSNumber)?.int64Value ?? 0,
                                         available: (space[.systemFreeSize] as? NSNumber)?.int64Value ?? 0))
        }
        return entries
    }
    /// Recreates a removed worktree from its branch, or at its commit if the branch is gone. Ignored files do not come back.
    public func restoreWorktree(_ restore: WorktreeRestore) throws {
        let lease = try ProcessLease(path: directory.appendingPathComponent("operation.lock").path)
        defer { withExtendedLifetime(lease) {} }
        guard !FileManager.default.fileExists(atPath: restore.top) else { throw HeadroomError.message("Something already exists at \(restore.top).") }
        var arguments = ["worktree", "add", "--detach", restore.top, restore.head]
        if let branch = restore.branch, try Command.git(restore.common, ["rev-parse", "-q", "--verify", "refs/heads/\(branch)"]).status == 0 {
            arguments = ["worktree", "add", restore.top, branch]
        }
        let result = try Command.git(restore.common, arguments, timeout: 600)
        guard result.status == 0 else { throw HeadroomError.message(result.error.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    /// Runs a reviewed plan one folder at a time. Cancelling the calling task stops before the next folder.
    /// `progress` fires once per finished folder; `activity` reports verification and removal inside the current folder.
    public func execute(_ plan: CleanupPlan, progress: (@Sendable (HistoryEntry) -> Void)? = nil,
                        activity: (@Sendable (CleanupActivity) -> Void)? = nil) throws -> [HistoryEntry] {
        let lease = try ProcessLease(path: directory.appendingPathComponent("operation.lock").path)
        defer { withExtendedLifetime(lease) {} }
        let preferences = try store.preferences()
        guard preferences == plan.preferences, clock().timeIntervalSince(plan.createdAt) >= 0,
              clock().timeIntervalSince(plan.createdAt) < 300 else { throw HeadroomError.message("Settings or the review expired. Prepare a new cleanup plan.") }
        var entries: [HistoryEntry] = []
        for artifact in plan.candidates {
            if Task<Never, Never>.isCancelled { break }
            var entry = HistoryEntry(id: UUID().uuidString, date: clock(), path: artifact.path, outcome: "Skipped", detail: "", bytes: 0,
                                     run: plan.id.uuidString, automatic: plan.automatic)
            do {
                guard preferences.roots.contains(where: { $0.path == artifact.root && Paths.contains($0.path, artifact.project) }),
                      URL(fileURLWithPath: artifact.project).resolvingSymlinksInPath().path == artifact.project else {
                    throw HeadroomError.message("Project is outside its approved scan root.")
                }
                activity?(.verifying(path: artifact.path))
                // Re-inspect the entire artifact and live activity immediately before deletion.
                let fresh = try scanner.inspect(kind: artifact.kind, project: artifact.project, root: artifact.root, preferences: preferences, activity: activityProvider(), now: clock())
                guard fresh.eligible(skippingWait: plan.skippingWait.contains(fresh.path)) else { throw HeadroomError.message(fresh.reasons.joined(separator: " ")) }
                guard fresh.identity == artifact.identity, fresh.latestWrite == artifact.latestWrite,
                      fresh.files == artifact.files, fresh.bytes == artifact.bytes else { throw HeadroomError.message("Output changed since review. Scan again.") }
                // Inspecting a large tree can take time. Check for processes that opened it during verification.
                let live = activityProvider()
                if let reason = live.protection(for: fresh.worktree?.top ?? fresh.project, target: fresh.path) {
                    throw HeadroomError.message(reason)
                }
                // Take the Cargo locks after observing processes so our own descriptors don't appear as users.
                let locks = fresh.kind == .cargo ? try CargoLocks(target: fresh.path) : nil
                defer { withExtendedLifetime(locks) {} }
                entry.outcome = "Cleaning"; entry.detail = "Permanent removal of verified \(fresh.kind.directory) output."
                try store.record(entry)
                activity?(.removing(path: artifact.path, bytes: 0))
                try ContainedDeletion.remove(fresh) { bytes in activity?(.removing(path: artifact.path, bytes: bytes)) }
                entry.outcome = "Cleaned"; entry.bytes = fresh.bytes
                entry.detail = fresh.kind == .node
                    ? "Dependencies removed. Package caches were preserved. Reinstall before the next build."
                    : "Build output removed. Shared compiler caches were preserved. Rebuilding may be required."
                if !fresh.eligible { entry.detail += " Removed before the keep window ended, as you chose." }
            } catch {
                entry.outcome = entry.outcome == "Cleaning" ? "Interrupted" : "Skipped"
                entry.detail = error.localizedDescription
            }
            try store.record(entry); entries.append(entry)
            progress?(entry)
        }
        inventory = .empty
        if let space = try? FileManager.default.attributesOfFileSystem(forPath: plan.candidates.first?.project ?? "/") {
            try? store.recordSpace(.init(date: clock(), capacity: (space[.systemSize] as? NSNumber)?.int64Value ?? 0,
                                         available: (space[.systemFreeSize] as? NSNumber)?.int64Value ?? 0))
        }
        return entries
    }
}
