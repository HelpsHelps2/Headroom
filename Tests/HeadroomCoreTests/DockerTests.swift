import XCTest
@testable import HeadroomCore

/// Answers like the `docker` command and records what it was asked to do.
final class FakeDocker: @unchecked Sendable {
    struct Volume { var name: String, anonymous: Bool, links: Int, size: String, created: String? }
    private let lock = NSLock()
    private var asked: [[String]] = []
    private var isRunning = true
    private var refused: Set<String> = []
    private let volumes: [Volume]

    init(volumes: [Volume] = FakeDocker.volumes) { self.volumes = volumes }
    static let now = ISO8601DateFormatter().date(from: "2026-12-03T12:00:00Z")!
    static let volumes: [Volume] = [
        .init(name: "anon-old", anonymous: true, links: 0, size: "6.272GB", created: "2026-11-01T10:00:00Z"),
        .init(name: "anon-new", anonymous: true, links: 0, size: "1GB", created: "2026-12-03T11:00:00Z"),
        .init(name: "anon-used", anonymous: true, links: 1, size: "2GB", created: "2026-11-01T10:00:00Z"),
        .init(name: "named-data", anonymous: false, links: 0, size: "1.268GB", created: "2026-11-01T10:00:00Z"),
    ]

    var running: Bool {
        get { lock.withLock { isRunning } }
        set { lock.withLock { isRunning = newValue } }
    }
    /// Volumes `docker volume rm` refuses, as it does for one a container started using.
    var busy: Set<String> {
        get { lock.withLock { refused } }
        set { lock.withLock { refused = newValue } }
    }
    var calls: [[String]] { lock.withLock { asked } }
    /// Only the commands that remove something.
    var removals: [[String]] { calls.filter { $0.contains("prune") || $0.contains("rm") } }
    func removal(_ words: String...) -> [String]? { removals.first { Array($0.prefix(words.count)) == words } }
    func forget() { lock.withLock { asked = [] } }

    func run(_ arguments: [String], _ timeout: Int) throws -> CommandResult {
        lock.withLock { asked.append(arguments) }
        guard running else { return .init(status: 1, output: "", error: "Cannot connect to the Docker daemon") }
        func ok(_ text: String) -> CommandResult { .init(status: 0, output: text + "\n", error: "") }
        switch Array(arguments.prefix(2)) {
        case ["system", "df"]: return ok(usage)
        case ["volume", "ls"]: return ok(volumes.filter { $0.links == 0 }.map(\.name).joined(separator: "\n"))
        case ["volume", "inspect"]:
            let wanted = Set(arguments.dropFirst(2))
            let details = volumes.filter { wanted.contains($0.name) }.map { volume -> String in
                let created = volume.created.map { "\"CreatedAt\":\"\($0)\"," } ?? ""
                let labels = volume.anonymous ? "{\"com.docker.volume.anonymous\":\"\"}" : "{\"com.docker.compose.project\":\"shop\"}"
                return "{\"Name\":\"\(volume.name)\",\(created)\"Labels\":\(labels)}"
            }
            return ok("[" + details.joined(separator: ",") + "]")
        case ["volume", "rm"]:
            let names = arguments.dropFirst(2), gone = names.filter { !busy.contains($0) }
            return .init(status: gone.count == names.count ? 0 : 1, output: gone.joined(separator: "\n") + "\n", error: "")
        case ["container", "prune"]: return ok("Deleted Containers:\n4f1c\n\nTotal reclaimed space: 30.8MB")
        case ["image", "prune"]: return ok("Deleted Images:\nuntagged: a\n\nTotal reclaimed space: " + (arguments.contains("-a") ? "812MB" : "412MB"))
        case ["builder", "prune"]: return ok("ID\tRECLAIMABLE\tSIZE\tLAST ACCESSED\nabc\ttrue\t1.84GB\t3 days ago\nTotal:\t1.84GB")
        default: return .init(status: 125, output: "", error: "unknown command")
        }
    }

    private var usage: String {
        let listed = volumes.map { volume in
            let labels = volume.anonymous ? "com.docker.volume.anonymous=" : "com.docker.compose.project=shop,com.docker.compose.volume=data"
            return "{\"Name\":\"\(volume.name)\",\"Labels\":\"\(labels)\",\"Links\":\"\(volume.links)\",\"Size\":\"\(volume.size)\"}"
        }
        return """
        {"Images":[{"Repository":"postgres","Tag":"16","Containers":"0","Size":"645.6MB","UniqueSize":"400MB"},\
        {"Repository":"<none>","Tag":"<none>","Containers":"0","Size":"1.2GB","UniqueSize":"412MB"},\
        {"Repository":"rust","Tag":"1-slim","Containers":"1","Size":"900MB","UniqueSize":"900MB"}],\
        "Containers":[{"State":"exited","Size":"30.8MB (virtual 462MB)"},{"State":"running","Size":"5MB (virtual 1GB)"}],\
        "Volumes":[\(listed.joined(separator: ","))],\
        "BuildCache":[{"InUse":"false","Size":"1.84GB"},{"InUse":"true","Size":"3GB"}]}
        """
    }
}

final class DockerTests: XCTestCase {
    private let all = Set(DockerCategory.allCases)

    func testReportSeparatesWhatCanGoFromWhatStays() {
        let report = Docker(runner: FakeDocker().run).report()
        XCTAssertEqual(report.state, .ready)
        XCTAssertEqual(report.bytes(.volumes), 7_272_000_000, "only anonymous volumes nothing uses")
        XCTAssertEqual(report.bytes(.images), 412_000_000, "an untagged image's own layers")
        XCTAssertEqual(report.bytes(.unusedImages), 400_000_000, "a tagged image no container uses")
        XCTAssertEqual(report.bytes(.buildCache), 1_840_000_000)
        XCTAssertEqual(report.bytes(.containers), 30_800_000, "the running container isn't counted")
        XCTAssertEqual(report.namedVolumes, 1_268_000_000)
        XCTAssertEqual(report.bytes(DockerPreferences().categories), 7_272_000_000 + 412_000_000 + 1_840_000_000)
        XCTAssertEqual(report.bytes(DockerPreferences(thorough: true).categories), report.reclaimable.values.reduce(0, +))
    }

    func testMissingOrStoppedDockerRemovesNothing() {
        let missing = Docker(runner: nil)
        XCTAssertEqual(missing.report().state, .notInstalled)
        XCTAssertTrue(missing.reclaim(all).isEmpty)
        let fake = FakeDocker(); fake.running = false
        let stopped = Docker(runner: fake.run)
        XCTAssertEqual(stopped.report().state, .notRunning)
        XCTAssertTrue(stopped.reclaim(all).isEmpty)
        XCTAssertNil(fake.removal("volume", "rm"), "nothing is listed, so nothing is named for removal")
    }

    func testNamedVolumesAreNeverRemoved() {
        let fake = FakeDocker()
        let freed = Docker(runner: fake.run).reclaim(all)
        XCTAssertEqual(fake.removal("volume", "rm"), ["volume", "rm", "anon-old", "anon-new"])
        XCTAssertFalse(fake.calls.contains { $0.prefix(2) == ["volume", "prune"] }, "older Docker versions prune named volumes")
        XCTAssertEqual(freed[.volumes], 7_272_000_000)
    }

    func testVolumeDockerRefusesIsNotCounted() {
        let fake = FakeDocker(); fake.busy = ["anon-new"]
        let freed = Docker(runner: fake.run).reclaim([.volumes])
        XCTAssertEqual(freed, [.volumes: 6_272_000_000])
        XCTAssertFalse(fake.removal("volume", "rm")?.contains { $0 == "-f" || $0 == "--force" } ?? true)
    }

    func testOptionalCategoriesNeedTheirSwitch() {
        let fake = FakeDocker()
        let standard = Docker(runner: fake.run).reclaim(DockerPreferences().categories)
        XCTAssertNil(fake.removal("container", "prune"))
        XCTAssertEqual(fake.removal("image", "prune"), ["image", "prune", "-f"])
        XCTAssertEqual(fake.removal("builder", "prune"), ["builder", "prune", "-a", "-f"], "the report counts all unused cache, not only dangling")
        XCTAssertEqual(standard, [.volumes: 7_272_000_000, .images: 412_000_000, .buildCache: 1_840_000_000])

        fake.forget()
        let thorough = Docker(runner: fake.run).reclaim(DockerPreferences(thorough: true).categories)
        XCTAssertEqual(fake.removal("container", "prune"), ["container", "prune", "-f"])
        XCTAssertEqual(fake.removal("image", "prune"), ["image", "prune", "-a", "-f"])
        XCTAssertEqual(thorough[.containers], 30_800_000)
        XCTAssertEqual(thorough[.unusedImages], 812_000_000)
    }

    func testAutomaticCleanupLeavesNewData() {
        let fake = FakeDocker()
        _ = Docker(runner: fake.run).reclaim(all, unusedFor: 24 * 3600, now: FakeDocker.now)
        XCTAssertEqual(fake.removal("volume", "rm"), ["volume", "rm", "anon-old"], "the volume made an hour ago stays")
        for command in [["container", "prune"], ["image", "prune"], ["builder", "prune"]] {
            XCTAssertEqual(fake.removal(command[0], command[1])?.suffix(2), ["--filter", "until=1440m"])
        }
    }

    func testVolumeWithoutAReadableAgeIsNotOld() {
        let fake = FakeDocker(volumes: [.init(name: "anon", anonymous: true, links: 0, size: "1GB", created: nil),
                                        .init(name: "odd", anonymous: true, links: 0, size: "1GB", created: "last week")])
        XCTAssertTrue(Docker(runner: fake.run).reclaim([.volumes], unusedFor: 3600, now: FakeDocker.now).isEmpty)
        XCTAssertNil(fake.removal("volume", "rm"))
        // A person's own cleanup has no wait, so the age doesn't matter.
        XCTAssertEqual(Docker(runner: fake.run).reclaim([.volumes]), [.volumes: 2_000_000_000])
    }

    func testSizesAndTotalsParse() {
        XCTAssertEqual(Docker.bytes("6.272GB"), 6_272_000_000)
        XCTAssertEqual(Docker.bytes("30.8MB (virtual 462MB)"), 30_800_000)
        XCTAssertEqual(Docker.bytes("12kB"), 12_000)
        XCTAssertEqual(Docker.bytes("0B"), 0)
        XCTAssertEqual(Docker.bytes("1.5TB"), 1_500_000_000_000)
        XCTAssertEqual(Docker.bytes(nil), 0)
        XCTAssertEqual(Docker.bytes("N/A"), 0)
        XCTAssertEqual(Docker.bytes("-1GB"), 0)
        XCTAssertEqual(Docker.reclaimed("Deleted Volumes:\nabc\n\nTotal reclaimed space: 7.217GB\n"), 7_217_000_000)
        XCTAssertEqual(Docker.reclaimed("ID\tRECLAIMABLE\nabc\ttrue\nTotal:\t17.2MB\n"), 17_200_000)
        XCTAssertEqual(Docker.reclaimed(""), 0)
        XCTAssertTrue(Docker.isAnonymous(labels: "a=b,com.docker.volume.anonymous="))
        XCTAssertTrue(Docker.isAnonymous(labels: "com.docker.volume.anonymous"))
        XCTAssertFalse(Docker.isAnonymous(labels: "com.docker.volume.anonymous.not=1"))
        XCTAssertFalse(Docker.isAnonymous(labels: nil))
    }

    func testSettingsFromBeforeDockerStillLoad() throws {
        let old = #"{"roots":[{"path":"/p","automatic":true}],"pinned":[],"keepHours":6,"scheduled":true,"intervalHours":6,"paused":false}"#
        var p = try JSONDecoder().decode(Preferences.self, from: Data(old.utf8))
        XCTAssertEqual(p.docker, DockerPreferences())
        XCTAssertFalse(p.cleansDockerAutomatically, "Docker cleanup is never turned on by an update")
        p.docker = .init(automatic: true, thorough: true)
        XCTAssertEqual(try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(p)), p)
    }

    // MARK: Through the engine

    private func engine(_ f: Fixture, _ fake: FakeDocker, _ clock: Clock) throws -> Engine {
        try Engine(directory: f.state, home: f.home.path, activity: { .init(paths: []) }, clock: { clock.now() }, docker: Docker(runner: fake.run))
    }
    /// Automatic cleanup on with Docker included: every hour, leaving anything newer than two hours.
    private func automatic(_ f: Fixture) -> Preferences {
        var p = f.preferences(); p.scheduled = true; p.intervalHours = 1; p.keepHours = 2; p.docker.automatic = true
        return p
    }
    /// Scans and runs the schedule every five minutes, as the app does.
    private func run(_ engine: Engine, _ clock: Clock, minutes: Int) async throws -> [HistoryEntry] {
        var entries: [HistoryEntry] = []
        for _ in 0..<(minutes / 5) {
            clock.advance(300)
            _ = try await engine.scan()
            entries += try await engine.runScheduleIfDue()
        }
        return entries.filter { $0.path.hasPrefix(HistoryEntry.dockerPrefix) }
    }

    func testCleanupByHandIsRecordedInHistory() async throws {
        let f = try Fixture(), fake = FakeDocker(), engine = try engine(f, fake, Clock())
        try await engine.save(f.preferences())
        let entries = try await engine.reclaimDocker()
        XCTAssertEqual(entries.map(\.path), ["Docker · Untagged images", "Docker · Unused anonymous volumes", "Docker · Build cache"])
        XCTAssertEqual(entries.map(\.bytes), [412_000_000, 7_272_000_000, 1_840_000_000])
        XCTAssertTrue(entries.allSatisfy { $0.outcome == "Cleaned" && !$0.automatic && $0.run == entries[0].run })
        XCTAssertNil(fake.removal("builder", "prune")?.firstIndex(of: "--filter"), "a person's own cleanup has no wait")
        let history = try await engine.history()
        XCTAssertEqual(Set(history.map(\.id)), Set(entries.map(\.id)))
    }

    func testCleanupByHandSaysWhenDockerIsStopped() async throws {
        let f = try Fixture(), fake = FakeDocker(), engine = try engine(f, fake, Clock())
        fake.running = false
        do { _ = try await engine.reclaimDocker(); XCTFail("expected an error") } catch {
            XCTAssertEqual(error.localizedDescription, "Docker isn't running, so there is nothing to clean.")
        }
        XCTAssertTrue(fake.removals.isEmpty)
    }

    func testAutomaticCleanupWaitsOneIntervalAfterTurningOn() async throws {
        let f = try Fixture(), fake = FakeDocker(), clock = Clock(), engine = try engine(f, fake, clock)
        try await engine.save(automatic(f))
        _ = try await engine.scan()
        let first = try await engine.runScheduleIfDue()
        XCTAssertTrue(first.isEmpty)
        let waiting = try await run(engine, clock, minutes: 55)
        XCTAssertTrue(waiting.isEmpty)
        XCTAssertTrue(fake.removals.isEmpty, "turning it on removes nothing")

        let cleaned = try await run(engine, clock, minutes: 5)
        XCTAssertEqual(cleaned.count, 3)
        XCTAssertTrue(cleaned.allSatisfy(\.automatic))
        XCTAssertEqual(fake.removal("builder", "prune"), ["builder", "prune", "-a", "-f", "--filter", "until=120m"])
        XCTAssertNil(fake.removal("container", "prune"), "stopped containers need their own switch")

        fake.forget()
        let again = try await run(engine, clock, minutes: 55)
        XCTAssertTrue(again.isEmpty)
        XCTAssertTrue(fake.removals.isEmpty, "at most once per interval")
    }

    func testAutomaticCleanupNeedsNoWatchedFolder() async throws {
        let f = try Fixture(), fake = FakeDocker(), clock = Clock(), engine = try engine(f, fake, clock)
        var p = automatic(f); p.roots = []
        try await engine.save(p)
        // Without folders the app has nothing to scan and only runs the schedule.
        _ = try await engine.runScheduleIfDue()
        var entries: [HistoryEntry] = []
        for _ in 0..<12 { clock.advance(300); entries += try await engine.runScheduleIfDue() }
        XCTAssertEqual(entries.map(\.path), ["Docker · Untagged images", "Docker · Unused anonymous volumes", "Docker · Build cache"])
    }

    func testLowSpaceCleansDockerWithNoWatchedFolder() async throws {
        let f = try Fixture(), fake = FakeDocker(), clock = Clock(), engine = try engine(f, fake, clock)
        var p = automatic(f); p.roots = []; p.intervalHours = 24; p.lowSpaceGB = 100_000; p.cleansWhenLow = true
        try await engine.save(p)
        // Nothing is scanned without folders, so the engine has to read free space itself.
        let first = try await engine.runScheduleIfDue()
        XCTAssertTrue(first.isEmpty)
        clock.advance(300)
        let cleaned = try await engine.runScheduleIfDue()
        XCTAssertEqual(cleaned.count, 3)
    }

    func testDockerFollowsAutomaticCleanup() async throws {
        let changes: [(inout Preferences) -> Void] = [{ $0.scheduled = false }, { $0.paused = true }, { $0.docker.automatic = false }]
        for change in changes {
            let f = try Fixture(), fake = FakeDocker(), clock = Clock(), engine = try engine(f, fake, clock)
            var p = automatic(f); change(&p)
            try await engine.save(p)
            let entries = try await run(engine, clock, minutes: 180)
            XCTAssertTrue(entries.isEmpty)
            XCTAssertTrue(fake.calls.isEmpty, "Docker isn't even asked")
        }
    }

    func testStoppedDockerDoesNotUseUpTheInterval() async throws {
        let f = try Fixture(), fake = FakeDocker(), clock = Clock(), engine = try engine(f, fake, clock)
        try await engine.save(automatic(f))
        _ = try await engine.runScheduleIfDue()
        fake.running = false
        let stopped = try await run(engine, clock, minutes: 90)
        XCTAssertTrue(stopped.isEmpty)
        fake.running = true
        let started = try await run(engine, clock, minutes: 5)
        XCTAssertEqual(started.count, 3, "cleaned at the first check after Docker starts")
    }

    func testTurningCleanupBackOnStartsAFreshInterval() async throws {
        // The app stops checking the schedule while automatic cleanup is off or paused, so nothing runs in between.
        let changes: [(inout Preferences) -> Void] = [{ $0.scheduled = false }, { $0.paused = true }, { $0.docker.automatic = false }]
        for change in changes {
            let f = try Fixture(), fake = FakeDocker(), clock = Clock(), engine = try engine(f, fake, clock)
            let on = automatic(f)
            try await engine.save(on)
            _ = try await engine.runScheduleIfDue()
            var off = on; change(&off)
            try await engine.save(off)
            clock.advance(3 * 3600)
            try await engine.save(on)
            let early = try await run(engine, clock, minutes: 55)
            XCTAssertTrue(early.isEmpty, "long overdue by the old clock, but it was off")
            XCTAssertTrue(fake.removals.isEmpty)
            let due = try await run(engine, clock, minutes: 10)
            XCTAssertEqual(due.count, 3)
        }
    }
    func testSwitchingDockerOffAndOnBetweenChecksStartsAFreshInterval() async throws {
        let f = try Fixture(), fake = FakeDocker(), clock = Clock(), engine = try engine(f, fake, clock)
        var p = automatic(f)
        try await engine.save(p)
        _ = try await engine.runScheduleIfDue()
        _ = try await run(engine, clock, minutes: 55)
        p.docker.automatic = false; try await engine.save(p)
        p.docker.automatic = true; try await engine.save(p)
        let entries = try await run(engine, clock, minutes: 55)
        XCTAssertTrue(entries.isEmpty)
        XCTAssertTrue(fake.removals.isEmpty)
    }

    func testLowSpaceCleansDockerBeforeTheInterval() async throws {
        let f = try Fixture(), fake = FakeDocker(), clock = Clock(), engine = try engine(f, fake, clock)
        var p = automatic(f); p.intervalHours = 24; p.lowSpaceGB = 100_000; p.cleansWhenLow = true
        try await engine.save(p)
        _ = try await engine.scan()
        let first = try await engine.runScheduleIfDue()
        XCTAssertTrue(first.isEmpty, "the first check still only starts the clock")
        let cleaned = try await run(engine, clock, minutes: 5)
        XCTAssertEqual(cleaned.count, 3)
        XCTAssertEqual(fake.removal("image", "prune")?.suffix(2), ["--filter", "until=120m"], "the wait still applies")
    }
}
