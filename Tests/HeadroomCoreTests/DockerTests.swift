import XCTest
@testable import HeadroomCore

/// Answers like the `docker` command where Headroom depends on it, keeps what it removes gone, and records what it
/// was asked. `volume ls` applies its filters, `volume inspect` and `docker inspect` print what they found and exit 1
/// for a missing name, and a volume counts as used while any container, stopped or not, holds it.
@dynamicMemberLookup
final class FakeDocker: @unchecked Sendable {
    struct Volume {
        var name: String, labels: [String: String], links = 0, size: String
        static func anonymous(_ name: String, _ size: String, links: Int = 0) -> Volume {
            .init(name: name, labels: [Docker.anonymousLabel: ""], links: links, size: size)
        }
        static func named(_ name: String, _ size: String, labels: [String: String] = ["com.docker.compose.project": "shop"]) -> Volume {
            .init(name: name, labels: labels, size: size)
        }
    }
    struct Container {
        var id: String, state: String, created: Date, started: Date?, finished: Date?, size: String, volumes: [String] = []
        /// Replaces the finished time Docker prints, to model one that can't be read.
        var finishedText: String?
    }
    enum Usage { case normal, garbage, hangs }
    struct State {
        var volumes: [Volume], containers: [Container]
        var calls: [[String]] = []
        var running = true, versionHangs = false, usage = Usage.normal
        /// Volumes `docker volume rm` refuses, as it does for one a container started using.
        var busy: Set<String> = []
        /// Volumes listed by `volume ls` that are gone by the time they are inspected.
        var vanishing: Set<String> = []
        /// Prunes find nothing.
        var empty = false
        var buildx = true, driver = "docker", endpoint = "desktop-linux"
        /// Where the current context's daemon is. Anything but a local socket is another machine.
        var host = "unix:///Users/someone/.docker/run/docker.sock"
    }
    private let lock = NSLock()
    private var s: State
    let base: Date

    static let now = ISO8601DateFormatter().date(from: "2026-12-03T12:00:00Z")!
    static func id(_ digit: Character) -> String { String(repeating: digit, count: 64) }
    static let old = id("a"), new = id("b"), used = id("c"), stopped = id("e"), live = id("f")
    static let volumes: [Volume] = [
        .anonymous(old, "6.272GB"), .anonymous(new, "1GB"), .anonymous(used, "2GB", links: 1),
        .named("named-data", "1.268GB"),
        // A named volume someone gave Docker's anonymous label. Only its name gives it away.
        .named("labelled-data", "500MB", labels: ["com.docker.compose.project": "shop", Docker.anonymousLabel: ""]),
    ]

    init(volumes: [Volume] = FakeDocker.volumes, containers: [Container]? = nil, now: Date = FakeDocker.now) {
        base = now
        s = State(volumes: volumes, containers: containers ?? [
            .init(id: Self.stopped, state: "exited", created: now - 30 * 86400, started: now - 30 * 86400, finished: now - 29 * 86400, size: "30.8MB"),
            .init(id: Self.live, state: "running", created: now - 86400, started: now - 86400, finished: nil, size: "5MB"),
        ])
    }
    subscript<T>(dynamicMember key: WritableKeyPath<State, T>) -> T {
        get { lock.withLock { s[keyPath: key] } }
        set { lock.withLock { s[keyPath: key] = newValue } }
    }
    /// Only the commands that remove something.
    var removals: [[String]] { self.calls.filter { $0.contains("prune") || $0.contains("rm") } }
    func removal(_ words: String...) -> [String]? { removals.first { Array($0.prefix(words.count)) == words } }
    func forget() { self.calls = [] }
    var volumeNames: [String] { self.volumes.map(\.name) }

    private func links(_ volume: Volume) -> Int { volume.links + s.containers.filter { $0.volumes.contains(volume.name) }.count }
    private static func time(_ date: Date?) -> String {
        // Docker prints nanoseconds, and its zero time for never.
        date.map { ISO8601DateFormatter().string(from: $0).replacingOccurrences(of: "Z", with: ".123456789Z") } ?? "0001-01-01T00:00:00Z"
    }
    private static func json(_ value: Any) -> String { String(decoding: try! JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]), as: UTF8.self) }
    private static func filters(_ arguments: [String]) -> [(String, String)] {
        zip(arguments, arguments.dropFirst()).filter { $0.0 == "--filter" }.map { pair in
            let parts = pair.1.split(separator: "=", maxSplits: 1).map(String.init)
            return (parts[0], parts.count > 1 ? parts[1] : "")
        }
    }

    func run(_ arguments: [String], _ timeout: Int) throws -> CommandResult {
        lock.lock(); defer { lock.unlock() }
        s.calls.append(arguments)
        func ok(_ text: String) -> CommandResult { .init(status: 0, output: text + "\n", error: "") }
        let down = CommandResult(status: 1, output: "", error: "Cannot connect to the Docker daemon at unix:///var/run/docker.sock. Is the docker daemon running?")
        // These answer without a daemon.
        switch Array(arguments.prefix(2)) {
        case ["buildx", "version"]: return s.buildx ? ok("github.com/docker/buildx v0.37.1") : .init(status: 1, output: "", error: "docker: unknown command: docker buildx")
        case ["context", "inspect"]: return ok(arguments.last == "{{.Endpoints.docker.Host}}" ? s.host : "desktop-linux")
        default: break
        }
        if arguments.first == "version" {
            if s.versionHangs { throw HeadroomError.message("Inspection timed out: docker.") }
            return s.running ? ok("29.8.1") : .init(status: 1, output: "\n", error: down.error)
        }
        guard s.running else { return down }
        if arguments.first == "rm" {
            var gone: [String] = []
            for id in arguments.dropFirst() {
                guard let index = s.containers.firstIndex(where: { $0.id == id }), s.containers[index].state != "running" else { continue }
                s.containers.remove(at: index); gone.append(id)
            }
            return .init(status: gone.count == arguments.count - 1 ? 0 : 1, output: gone.map { $0 + "\n" }.joined(), error: "")
        }
        switch Array(arguments.prefix(2)) {
        case ["system", "df"]:
            switch s.usage {
            case .normal: return ok(usage)
            case .garbage: return ok("{\"Images\":[{")
            case .hangs: throw HeadroomError.message("Inspection timed out: docker.")
            }
        case ["volume", "ls"]:
            var listed = s.volumes
            for (key, value) in Self.filters(arguments) {
                switch key {
                case "dangling": listed = listed.filter { (links($0) == 0) == (value == "true") }
                case "label": listed = listed.filter { $0.labels[value] != nil }
                default: return .init(status: 125, output: "", error: "invalid filter '\(key)'")
                }
            }
            return ok(listed.map(\.name).joined(separator: "\n"))
        case ["volume", "inspect"]:
            let wanted = Array(arguments.dropFirst(2))
            let found = wanted.compactMap { name in s.vanishing.contains(name) ? nil : s.volumes.first { $0.name == name } }
            let text = Self.json(found.map { ["Name": $0.name, "Labels": $0.labels, "Driver": "local", "Scope": "local"] as [String: Any] })
            return .init(status: found.count == wanted.count ? 0 : 1, output: text + "\n", error: found.count == wanted.count ? "" : "Error response from daemon: get x: no such volume")
        case ["volume", "rm"]:
            var gone: [String] = []
            for name in arguments.dropFirst(2) {
                guard let index = s.volumes.firstIndex(where: { $0.name == name }), !s.busy.contains(name), links(s.volumes[index]) == 0 else { continue }
                s.volumes.remove(at: index); gone.append(name)
            }
            return .init(status: gone.count == arguments.count - 2 ? 0 : 1, output: gone.map { $0 + "\n" }.joined(), error: "")
        case ["ps", "-a"]:
            let statuses = Set(Self.filters(arguments).filter { $0.0 == "status" }.map(\.1))
            return ok(s.containers.filter { statuses.isEmpty || statuses.contains($0.state) }.map(\.id).joined(separator: "\n"))
        case ["inspect", "--type"]:
            let wanted = Array(arguments.dropFirst(3))
            let found = wanted.compactMap { id in s.containers.first { $0.id == id } }
            let text = Self.json(found.map { container -> [String: Any] in
                ["Id": container.id, "Created": Self.time(container.created),
                 "State": ["Status": container.state, "Running": container.state == "running", "Paused": false, "Restarting": false,
                           "StartedAt": Self.time(container.started), "FinishedAt": container.finishedText ?? Self.time(container.finished)] as [String: Any]]
            })
            return .init(status: found.count == wanted.count ? 0 : 1, output: text + "\n", error: "")
        case ["container", "prune"]:
            let gone = s.containers.filter { $0.state != "running" }
            s.containers.removeAll { $0.state != "running" }
            let total = gone.reduce(0) { $0 + Docker.bytes($1.size) }
            return ok("Deleted Containers:\n" + gone.map { $0.id + "\n" }.joined() + "\nTotal reclaimed space: \(Double(total) / 1e6)MB")
        case ["image", "prune"]:
            if s.empty { return ok("Total reclaimed space: 0B") }
            return ok(arguments.contains("-a") ? "Deleted Images:\nuntagged: postgres:16\ndeleted: sha256:9f\n\nTotal reclaimed space: 400MB"
                                               : "Deleted Images:\ndeleted: sha256:4e\n\nTotal reclaimed space: 412MB")
        case ["buildx", "prune"], ["builder", "prune"]:
            return ok(s.empty ? "Total:\t0B" : "ID\tRECLAIMABLE\tSIZE\tLAST ACCESSED\nabc123\ttrue\t1.84GB\t3 days ago\nTotal:\t1.84GB")
        case ["buildx", "inspect"]:
            guard arguments.last == "desktop-linux" else { return .init(status: 1, output: "", error: "no builder found") }
            return ok("Name:   desktop-linux\nDriver: \(s.driver)\n\nNodes:\nName:             desktop-linux\nEndpoint:         \(s.endpoint)\nStatus:           running\n")
        default: return .init(status: 125, output: "", error: "unknown command")
        }
    }

    private var usage: String {
        let volumes = s.volumes.map { volume -> [String: Any] in
            ["Name": volume.name, "Labels": volume.labels.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ","),
             "Links": "\(links(volume))", "Size": volume.size]
        }
        let containers = s.containers.map { ["ID": $0.id, "State": $0.state, "Size": $0.size + " (virtual 462MB)"] }
        return """
        {"Images":[{"Repository":"postgres","Tag":"16","Containers":"0","Size":"645.6MB","UniqueSize":"400MB"},\
        {"Repository":"<none>","Tag":"<none>","Containers":"0","Size":"1.2GB","UniqueSize":"412MB"},\
        {"Repository":"rust","Tag":"1-slim","Containers":"1","Size":"900MB","UniqueSize":"900MB"}],\
        "Containers":\(Self.json(containers)),"Volumes":\(Self.json(volumes)),\
        "BuildCache":[{"InUse":"false","Size":"1.84GB"},{"InUse":"true","Size":"3GB"}]}
        """
    }
}

/// Holds the operation lease from inside the engine's next clock reading once the fixture's output is gone, which is
/// the first reading after folder cleanup released it: the start of the Docker step.
final class LeaseThief: @unchecked Sendable {
    private let lock = NSLock()
    private var lease: ProcessLease?, done = false
    private let path: String, target: String
    init(_ f: Fixture) { path = f.state.appendingPathComponent("operation.lock").path; target = f.target.path }
    func check() {
        lock.withLock {
            guard !done, !FileManager.default.fileExists(atPath: target) else { return }
            lease = try? ProcessLease(path: path); done = lease != nil
        }
    }
    var holding: Bool { lock.withLock { lease != nil } }
    func release() { lock.withLock { lease = nil } }
}

final class DockerTests: XCTestCase {
    private let all = Set(DockerCategory.allCases)
    private let hour: TimeInterval = 3600

    func testReportSeparatesWhatCanGoFromWhatStays() {
        let report = Docker(runner: FakeDocker().run).report()
        XCTAssertEqual(report.state, .ready)
        XCTAssertEqual(report.bytes(.volumes), 7_272_000_000, "only anonymous volumes nothing uses")
        XCTAssertEqual(report.bytes(.images), 412_000_000, "an untagged image's own layers")
        XCTAssertEqual(report.bytes(.unusedImages), 400_000_000, "a tagged image no container uses")
        XCTAssertEqual(report.bytes(.buildCache), 1_840_000_000)
        XCTAssertEqual(report.bytes(.containers), 30_800_000, "the running container isn't counted")
        XCTAssertEqual(report.namedVolumes, 1_768_000_000, "a named volume with the anonymous label is still named")
        XCTAssertEqual(report.bytes(DockerPreferences().categories), 7_272_000_000 + 412_000_000 + 1_840_000_000)
        XCTAssertEqual(report.bytes(DockerPreferences(thorough: true).categories), report.reclaimable.values.reduce(0, +))
    }

    /// `docker system df -v --format '{{json .}}'` from Docker Desktop 29.8.1, trimmed, with names replaced.
    /// Both anonymous volumes are in use by running containers and there is no build cache.
    static let captured = #"""
    {"Images":[{"Containers":"0","CreatedAt":"2026-11-23 23:19:38 -0600 CST","CreatedSince":"9 days ago","Digest":"","ID":"sha256:1111111111111111111111111111111111111111111111111111111111111111","Repository":"example/toolchain","SharedSize":"0B","Size":"1.15GB","Tag":"1-slim","UniqueSize":"1.15GB"},
    {"Containers":"0","CreatedAt":"2026-11-12 14:57:40 -0600 CST","CreatedSince":"2 weeks ago","Digest":"","ID":"sha256:2222222222222222222222222222222222222222222222222222222222222222","Repository":"example/db","SharedSize":"13.5MB","Size":"412MB","Tag":"16-alpine","UniqueSize":"398.4MB"},
    {"Containers":"4","CreatedAt":"2026-10-05 20:36:10 -0500 CDT","CreatedSince":"8 weeks ago","Digest":"","ID":"sha256:5555555555555555555555555555555555555555555555555555555555555555","Repository":"example/db","SharedSize":"0B","Size":"1.31GB","Tag":"17","UniqueSize":"1.313GB"}],
    "Containers":[{"Command":"\"docker-entrypoint.sh postgres\"","CreatedAt":"2026-12-03 11:51:22 -0600 CST","HealthStatus":"none","ID":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","Image":"example/db:17","Labels":"desktop.docker.io/ports.scheme=v2","LocalVolumes":"1","Mounts":"1111111111111111111111111111111111111111111111111111111111111111","Names":"db-test-1","Networks":"bridge","Platform":null,"Ports":"127.0.0.1:55430->5432/tcp","RunningFor":"3 minutes ago","Size":"10.3MB","State":"running","Status":"Up 3 minutes"},
    {"Command":"\"docker-entrypoint.sh postgres\"","CreatedAt":"2026-12-03 11:48:38 -0600 CST","HealthStatus":"none","ID":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","Image":"example/db:17","Labels":"desktop.docker.io/ports.scheme=v2","LocalVolumes":"1","Mounts":"2222222222222222222222222222222222222222222222222222222222222222","Names":"db-test-2","Networks":"bridge","Platform":null,"Ports":"127.0.0.1:55431->5432/tcp","RunningFor":"6 minutes ago","Size":"20.5kB","State":"running","Status":"Up 6 minutes"}],
    "Volumes":[{"Availability":"N/A","Driver":"local","Group":"N/A","Labels":"com.docker.volume.anonymous=","Links":"1","Mountpoint":"/var/lib/docker/volumes/1111111111111111111111111111111111111111111111111111111111111111/_data","Name":"1111111111111111111111111111111111111111111111111111111111111111","Scope":"local","Size":"8.614GB","Status":"N/A"},
    {"Availability":"N/A","Driver":"local","Group":"N/A","Labels":"com.docker.volume.anonymous=","Links":"1","Mountpoint":"/var/lib/docker/volumes/2222222222222222222222222222222222222222222222222222222222222222/_data","Name":"2222222222222222222222222222222222222222222222222222222222222222","Scope":"local","Size":"118.8MB","Status":"N/A"},
    {"Availability":"N/A","Driver":"local","Group":"N/A","Labels":"com.docker.compose.config-hash=0000000000000000000000000000000000000000000000000000000000000000,com.docker.compose.project=shop,com.docker.compose.version=2.30.0,com.docker.compose.volume=db_data","Links":"0","Mountpoint":"/var/lib/docker/volumes/shop_db_data/_data","Name":"shop_db_data","Scope":"local","Size":"542.4MB","Status":"N/A"},
    {"Availability":"N/A","Driver":"local","Group":"N/A","Labels":"com.docker.compose.config-hash=0000000000000000000000000000000000000000000000000000000000000000,com.docker.compose.project=shop,com.docker.compose.version=2.30.0,com.docker.compose.volume=db_logs","Links":"0","Mountpoint":"/var/lib/docker/volumes/shop_db_logs/_data","Name":"shop_db_logs","Scope":"local","Size":"296.7kB","Status":"N/A"},
    {"Availability":"N/A","Driver":"local","Group":"N/A","Labels":"com.docker.compose.config-hash=0000000000000000000000000000000000000000000000000000000000000000,com.docker.compose.project=orders,com.docker.compose.version=2.30.0,com.docker.compose.volume=pgdata","Links":"0","Mountpoint":"/var/lib/docker/volumes/orders_pgdata/_data","Name":"orders_pgdata","Scope":"local","Size":"645.6MB","Status":"N/A"}],
    "BuildCache":[]}
    """#

    func testReportFromCapturedOutput() {
        let runner: Docker.Runner = { arguments, _ in
            arguments.first == "version" ? .init(status: 0, output: "29.8.1\n", error: "") : .init(status: 0, output: Self.captured + "\n", error: "")
        }
        let report = Docker(runner: runner).report()
        XCTAssertEqual(report.state, .ready)
        XCTAssertEqual(report.bytes(.volumes), 0, "both anonymous volumes have a container")
        XCTAssertEqual(report.namedVolumes, 542_400_000 + 296_700 + 645_600_000)
        XCTAssertEqual(report.bytes(.unusedImages), 1_150_000_000 + 398_400_000, "the image four containers use stays")
        XCTAssertEqual(report.bytes(.images), 0)
        XCTAssertEqual(report.bytes(.containers), 0, "both containers are running")
        XCTAssertEqual(report.bytes(.buildCache), 0)
    }

    func testMissingOrStoppedDockerRemovesNothing() {
        let missing = Docker(runner: nil)
        XCTAssertEqual(missing.report().state, .notInstalled)
        XCTAssertTrue(missing.reclaim(all).isEmpty)
        let fake = FakeDocker(); fake.running = false
        let stopped = Docker(runner: fake.run)
        XCTAssertEqual(stopped.report().state, .notRunning)
        XCTAssertTrue(stopped.reclaim(all).isEmpty)
        XCTAssertTrue(fake.removals.isEmpty)
        XCTAssertFalse(fake.calls.contains { $0.prefix(2) == ["system", "df"] }, "the daemon check comes first and is cheap")
    }

    func testAnUnreadableAnswerIsNotAStoppedDocker() {
        let fake = FakeDocker()
        fake.usage = .hangs
        XCTAssertEqual(Docker(runner: fake.run).report().state, .unreadable)
        XCTAssertEqual(fake.calls.last, ["system", "df", "-v", "--format", "{{json .}}"])
        fake.usage = .garbage
        XCTAssertEqual(Docker(runner: fake.run).report().state, .unreadable)
        fake.usage = .normal; fake.versionHangs = true
        XCTAssertEqual(Docker(runner: fake.run).report().state, .unreadable, "a hung client doesn't prove the daemon stopped")
        fake.versionHangs = false; fake.running = false
        XCTAssertEqual(Docker(runner: fake.run).report().state, .notRunning)
        fake.host = "ssh://build@example.invalid"
        XCTAssertEqual(Docker(runner: fake.run).report().state, .unreadable, "an unreachable remote daemon may still be running containers")
        fake.host = "tcp://192.0.2.10:2376"
        XCTAssertEqual(Docker(runner: fake.run).report().state, .unreadable)
    }

    func testDiskUsageGetsTwoMinutes() {
        let asked = Locked<[Int]>([])
        let fake = FakeDocker()
        _ = Docker(runner: { arguments, timeout in asked.with { $0.append(timeout) }; return try fake.run(arguments, timeout) }).report()
        XCTAssertEqual(asked.with { $0 }.last, 120)
    }

    func testNamedVolumesAreNeverRemoved() {
        let fake = FakeDocker()
        let freed = Docker(runner: fake.run).reclaim(all)
        XCTAssertEqual(fake.removal("volume", "rm"), ["volume", "rm", FakeDocker.old, FakeDocker.new])
        XCTAssertEqual(fake.calls.first { $0.prefix(2) == ["volume", "ls"] },
                       ["volume", "ls", "-q", "--filter", "dangling=true", "--filter", "label=com.docker.volume.anonymous"])
        XCTAssertFalse(fake.calls.contains { $0.prefix(2) == ["volume", "prune"] }, "older Docker versions prune named volumes")
        XCTAssertEqual(Set(fake.volumeNames), [FakeDocker.used, "named-data", "labelled-data"])
        XCTAssertEqual(freed.bytes[.volumes], 7_272_000_000)
    }

    func testAnonymousMeansDockersLabelAndDockersName() {
        let hex = FakeDocker.old
        XCTAssertTrue(Docker.isAnonymous(name: hex, labels: "a=b,com.docker.volume.anonymous="))
        XCTAssertTrue(Docker.isAnonymous(name: hex, labels: "com.docker.volume.anonymous"))
        XCTAssertFalse(Docker.isAnonymous(name: hex, labels: "com.docker.volume.anonymous.not=1"))
        XCTAssertFalse(Docker.isAnonymous(name: hex, labels: nil))
        // The report's labels are one comma-joined string, so a value with a comma in it can read as Docker's label.
        XCTAssertFalse(Docker.isAnonymous(name: "shop_data", labels: "note=x,com.docker.volume.anonymous"))
        XCTAssertFalse(Docker.isAnonymous(name: String(hex.dropLast()), labels: "com.docker.volume.anonymous="))
        XCTAssertFalse(Docker.isAnonymous(name: hex.uppercased(), labels: "com.docker.volume.anonymous="))
        // A volume someone named with hex but without the label isn't anonymous either.
        let fake = FakeDocker(volumes: [.named(FakeDocker.id("d"), "1GB"), FakeDocker.volumes[4]])
        XCTAssertTrue(Docker(runner: fake.run).reclaim([.volumes]).isEmpty)
        XCTAssertNil(fake.removal("volume", "rm"))
    }

    func testOneVolumeGoneBeforeInspectionDoesNotStopTheRest() {
        let fake = FakeDocker(); fake.vanishing = [FakeDocker.new]
        let freed = Docker(runner: fake.run).reclaim([.volumes])
        XCTAssertEqual(fake.removal("volume", "rm"), ["volume", "rm", FakeDocker.old])
        XCTAssertEqual(freed, .init(bytes: [.volumes: 6_272_000_000]))
    }

    func testVolumeDockerRefusesIsNotCounted() {
        let fake = FakeDocker(); fake.busy = [FakeDocker.new]
        let freed = Docker(runner: fake.run).reclaim([.volumes])
        XCTAssertEqual(freed, .init(bytes: [.volumes: 6_272_000_000]))
        XCTAssertFalse(fake.removal("volume", "rm")?.contains { $0 == "-f" || $0 == "--force" } ?? true)
    }

    func testAutomaticRunRemovesOnlyTheVolumesItWasGiven() {
        let fake = FakeDocker()
        XCTAssertNil(Docker(runner: fake.run).reclaim([.volumes], unusedFor: hour, now: FakeDocker.now).bytes[.volumes], "with a wait and no observation, none")
        XCTAssertNil(fake.removal("volume", "rm"))
        // A name that is no longer unused, or not anonymous, is never removed even if it is given.
        fake.busy = []
        let freed = Docker(runner: fake.run).reclaim([.volumes], unusedFor: hour, volumes: [FakeDocker.old, FakeDocker.used, "named-data"], now: FakeDocker.now)
        XCTAssertEqual(fake.removal("volume", "rm"), ["volume", "rm", FakeDocker.old])
        XCTAssertEqual(freed.bytes[.volumes], 6_272_000_000)
    }

    func testOptionalCategoriesNeedTheirSwitch() {
        let fake = FakeDocker()
        let standard = Docker(runner: fake.run).reclaim(DockerPreferences().categories)
        XCTAssertNil(fake.removal("container", "prune"))
        XCTAssertEqual(fake.calls.filter { $0.prefix(2) == ["image", "prune"] }, [["image", "prune", "-f"]])
        XCTAssertEqual(standard, .init(bytes: [.volumes: 7_272_000_000, .images: 412_000_000, .buildCache: 1_840_000_000]))

        fake.forget()
        let thorough = Docker(runner: fake.run).reclaim(DockerPreferences(thorough: true).categories)
        XCTAssertEqual(fake.removal("container", "prune"), ["container", "prune", "-f"])
        XCTAssertEqual(fake.calls.filter { $0.prefix(2) == ["image", "prune"] }, [["image", "prune", "-f"], ["image", "prune", "-a", "-f"]],
                       "untagged images go first, so the tagged ones are counted apart")
        XCTAssertEqual(thorough.bytes[.containers], 30_800_000)
        XCTAssertEqual(thorough.bytes[.images], 412_000_000)
        XCTAssertEqual(thorough.bytes[.unusedImages], 400_000_000)
    }

    func testBuildCacheIsPrunedOnTheDaemonsOwnBuilder() {
        let fake = FakeDocker()
        _ = Docker(runner: fake.run).reclaim([.buildCache])
        XCTAssertEqual(fake.removal("buildx", "prune"), ["buildx", "prune", "--builder", "desktop-linux", "-a", "-f"],
                       "the builder named after the current context, not whichever one `buildx use` chose")
        XCTAssertNil(fake.removal("builder", "prune"))

        let plain = FakeDocker(); plain.buildx = false
        XCTAssertEqual(Docker(runner: plain.run).reclaim([.buildCache]), .init(bytes: [.buildCache: 1_840_000_000]))
        XCTAssertEqual(plain.removal("builder", "prune"), ["builder", "prune", "-a", "-f"], "without buildx the plain command reaches the daemon")

        for (driver, endpoint) in [("docker-container", "desktop-linux"), ("docker", "default")] {
            let other = FakeDocker(); other.driver = driver; other.endpoint = endpoint
            let freed = Docker(runner: other.run).reclaim([.buildCache, .images])
            XCTAssertEqual(freed, .init(bytes: [.images: 412_000_000]), "build cache is left alone when the builder isn't the daemon's")
            XCTAssertNil(other.removal("buildx", "prune")); XCTAssertNil(other.removal("builder", "prune"))
        }
    }

    func testAutomaticImagesAndBuildCacheUseTheWait() {
        let fake = FakeDocker()
        _ = Docker(runner: fake.run).reclaim(all, unusedFor: 24 * hour, volumes: [], now: FakeDocker.now)
        XCTAssertEqual(fake.removal("buildx", "prune")?.suffix(2), ["--filter", "until=1440m"])
        for prune in fake.calls.filter({ $0.prefix(2) == ["image", "prune"] }) { XCTAssertEqual(prune.suffix(2), ["--filter", "until=1440m"]) }
        XCTAssertNil(fake.removal("container", "prune"), "creation time says nothing about when a container stopped")
    }

    func testAutomaticContainerCleanupGoesByWhenEachStopped() {
        let now = FakeDocker.now, long = now - 10 * 86400
        func id(_ digit: Character) -> String { FakeDocker.id(digit) }
        let fake = FakeDocker(volumes: [], containers: [
            .init(id: id("1"), state: "exited", created: long, started: long, finished: now - 60, size: "1MB"),
            .init(id: id("2"), state: "exited", created: long, started: long, finished: now - 3 * hour, size: "2MB"),
            .init(id: id("3"), state: "created", created: now - 3 * hour, started: nil, finished: nil, size: "3MB"),
            .init(id: id("4"), state: "created", created: now - 600, started: nil, finished: nil, size: "4MB"),
            .init(id: id("5"), state: "exited", created: long, started: long, finished: long, size: "5MB", finishedText: "yesterday"),
            .init(id: id("6"), state: "running", created: long, started: long, finished: nil, size: "6MB"),
        ])
        let freed = Docker(runner: fake.run).reclaim([.containers], unusedFor: 2 * hour, now: now)
        XCTAssertEqual(fake.removal("rm"), ["rm", id("2"), id("3")],
                       "made long ago but stopped a minute ago stays; never started goes by creation; an unreadable time stays")
        XCTAssertEqual(freed, .init(bytes: [.containers: 5_000_000]), "sizes from the report read before removal")
        XCTAssertNil(fake.removal("container", "prune"))
    }

    func testRemovalWithoutReadableSizesIsStillReported() {
        let fake = FakeDocker(); fake.usage = .garbage
        let freed = Docker(runner: fake.run).reclaim([.volumes, .containers], unusedFor: hour, volumes: [FakeDocker.old], now: FakeDocker.now)
        XCTAssertEqual(freed, .init(bytes: [.volumes: 0, .containers: 0], unsized: [.volumes, .containers]))
        XCTAssertEqual(fake.removal("volume", "rm"), ["volume", "rm", FakeDocker.old])
        XCTAssertEqual(fake.removal("rm"), ["rm", FakeDocker.stopped])
    }

    func testSizesTotalsAndTimesParse() {
        XCTAssertEqual(Docker.bytes("6.272GB"), 6_272_000_000)
        XCTAssertEqual(Docker.bytes("30.8MB (virtual 462MB)"), 30_800_000)
        XCTAssertEqual(Docker.bytes("12kB"), 12_000)
        XCTAssertEqual(Docker.bytes("0B"), 0)
        XCTAssertEqual(Docker.bytes("1.5TB"), 1_500_000_000_000)
        XCTAssertEqual(Docker.bytes(nil), 0)
        XCTAssertEqual(Docker.bytes("N/A"), 0)
        XCTAssertNil(Docker.size("N/A"))
        XCTAssertEqual(Docker.bytes("-1GB"), 0)
        XCTAssertTrue(Docker.pruned("Deleted Volumes:\nabc\n\nTotal reclaimed space: 7.217GB\n") == (true, 7_217_000_000, true))
        XCTAssertTrue(Docker.pruned("ID\tRECLAIMABLE\tSIZE\nabc\ttrue\t17.2MB\nTotal:\t17.2MB\n") == (true, 17_200_000, true))
        XCTAssertTrue(Docker.pruned("Deleted Containers:\n4f1c\n\nTotal reclaimed space: 0B\n") == (true, 0, true), "removed, if small")
        XCTAssertTrue(Docker.pruned("Total reclaimed space: 0B\n") == (false, 0, true))
        XCTAssertTrue(Docker.pruned("Deleted Images:\ndeleted: sha256:4e\n") == (true, 0, false))
        XCTAssertTrue(Docker.pruned("") == (false, 0, false))
        XCTAssertEqual(Docker.date("2026-12-03T17:51:22.821250879Z"), ISO8601DateFormatter().date(from: "2026-12-03T17:51:22Z"))
        XCTAssertEqual(Docker.date("2026-12-03T11:51:22.8-06:00"), ISO8601DateFormatter().date(from: "2026-12-03T17:51:22Z"))
        XCTAssertNil(Docker.date("0001-01-01T00:00:00Z"))
        XCTAssertNil(Docker.date("yesterday"))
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
        whole(clock)
        return try Engine(directory: f.state, home: f.home.path, activity: { .init(paths: []) }, clock: { clock.now() }, docker: Docker(runner: fake.run))
    }
    /// Starts the clock on a whole second, so five-minute steps add up to exact hours and every check lands where the comments say.
    /// `Date` counts from 2001, and a fraction measured from 1970 is rounded differently, which leaves a sliver behind.
    private func whole(_ clock: Clock) { clock.advance(-clock.now().timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1)) }
    /// Automatic cleanup on with Docker included: every hour, after two hours unused.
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
    private let images = "Docker · Untagged images", volumes = "Docker · Unused anonymous volumes", cache = "Docker · Build cache"

    func testCleanupByHandRemovesWhatWasConfirmed() async throws {
        let f = try Fixture(), fake = FakeDocker(), engine = try engine(f, fake, Clock())
        try await engine.save(f.preferences())
        let entries = try await engine.reclaimDocker(DockerCategory.standard)
        XCTAssertEqual(entries.map(\.path), [images, volumes, cache])
        XCTAssertEqual(entries.map(\.bytes), [412_000_000, 7_272_000_000, 1_840_000_000])
        XCTAssertTrue(entries.allSatisfy { $0.outcome == "Cleaned" && !$0.automatic && $0.run == entries[0].run })
        XCTAssertNil(fake.removal("buildx", "prune")?.firstIndex(of: "--filter"), "a person's own cleanup has no wait")
        let history = try await engine.history()
        XCTAssertEqual(Set(history.map(\.id)), Set(entries.map(\.id)))

        // The categories passed in, not the stored ones, which may have changed while the confirmation was open.
        fake.forget()
        var p = f.preferences(); p.docker.thorough = true
        try await engine.save(p)
        let confirmed = try await engine.reclaimDocker([.images])
        XCTAssertEqual(confirmed.map(\.path), [images])
        XCTAssertEqual(fake.removals, [["image", "prune", "-f"]])
    }

    func testCleanupByHandSaysWhenDockerIsStoppedOrSilent() async throws {
        let f = try Fixture(), fake = FakeDocker(), engine = try engine(f, fake, Clock())
        fake.running = false
        do { _ = try await engine.reclaimDocker(DockerCategory.standard); XCTFail("expected an error") } catch {
            XCTAssertEqual(error.localizedDescription, "Docker isn't running, so there is nothing to clean.")
        }
        fake.running = true; fake.versionHangs = true
        do { _ = try await engine.reclaimDocker(DockerCategory.standard); XCTFail("expected an error") } catch {
            XCTAssertEqual(error.localizedDescription, "Docker didn't answer. Nothing was removed. Try again in a moment.")
        }
        XCTAssertTrue(fake.removals.isEmpty)
    }

    func testRemovalWithAnUnknownSizeIsInHistory() async throws {
        let f = try Fixture(), fake = FakeDocker(), engine = try engine(f, fake, Clock())
        fake.usage = .garbage
        let entries = try await engine.reclaimDocker([.volumes, .images])
        XCTAssertEqual(entries.map(\.path), [images, volumes])
        XCTAssertEqual(entries.map(\.bytes), [412_000_000, 0])
        XCTAssertEqual(entries[1].detail, HistoryEntry.dockerUnsized)
        let history = try await engine.history()
        XCTAssertEqual(history.count, 2)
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
        XCTAssertEqual(cleaned.map(\.path), [images, cache])
        XCTAssertTrue(cleaned.allSatisfy(\.automatic))
        XCTAssertEqual(fake.removal("buildx", "prune"), ["buildx", "prune", "--builder", "desktop-linux", "-a", "-f", "--filter", "until=120m"])
        XCTAssertNil(fake.removal("volume", "rm"), "volumes have only been seen unused for an hour")
        XCTAssertNil(fake.removal("rm"), "stopped containers need their own switch")

        fake.forget()
        let again = try await run(engine, clock, minutes: 55)
        XCTAssertTrue(again.isEmpty)
        XCTAssertTrue(fake.removals.isEmpty, "at most once per interval")
        XCTAssertTrue(fake.calls.contains { $0.prefix(2) == ["volume", "ls"] }, "volumes are still watched between runs")
    }

    func testVolumesGoOnceHeadroomHasSeenThemUnusedForTheWait() async throws {
        let f = try Fixture(), fake = FakeDocker(), clock = Clock(), engine = try engine(f, fake, clock)
        try await engine.save(automatic(f))
        _ = try await engine.runScheduleIfDue()
        // First seen when the switch went on. The 1 h run is too soon, and the 2 h run is the first at least the wait after.
        _ = try await run(engine, clock, minutes: 115)
        XCTAssertNil(fake.removal("volume", "rm"), "created a month ago, but only seen unused two hours minus a check")
        let due = try await run(engine, clock, minutes: 5)
        XCTAssertEqual(fake.removal("volume", "rm"), ["volume", "rm", FakeDocker.old, FakeDocker.new])
        XCTAssertEqual(due.first { $0.path == volumes }?.bytes, 7_272_000_000)
    }

    func testAVolumeUsedAgainStartsItsWaitOver() async throws {
        let f = try Fixture(), fake = FakeDocker(volumes: [.anonymous(FakeDocker.old, "1GB")]), clock = Clock(), engine = try engine(f, fake, clock)
        try await engine.save(automatic(f))
        _ = try await engine.runScheduleIfDue()
        _ = try await run(engine, clock, minutes: 60)   // seen unused since 0:00
        fake.volumes = [.anonymous(FakeDocker.old, "1GB", links: 1)]
        _ = try await run(engine, clock, minutes: 60)   // in use from 1:05
        fake.volumes = [.anonymous(FakeDocker.old, "1GB")]
        _ = try await run(engine, clock, minutes: 175)  // unused again from 2:05; the 4 h run is five minutes short
        XCTAssertNil(fake.removal("volume", "rm"), "the time before a container used it no longer counts")
        _ = try await run(engine, clock, minutes: 60)
        XCTAssertNotNil(fake.removal("volume", "rm"))
    }

    func testAGapInWatchingStartsEveryWaitOver() async throws {
        let f = try Fixture(), fake = FakeDocker(), clock = Clock(), engine = try engine(f, fake, clock)
        try await engine.save(automatic(f))
        _ = try await engine.runScheduleIfDue()
        _ = try await run(engine, clock, minutes: 60)   // seen unused since 0:00
        // Headroom is closed for an hour. A container could have used a volume and been removed meanwhile.
        clock.advance(3600)
        _ = try await run(engine, clock, minutes: 115)  // back at 2:05, with runs then and at 3:05
        XCTAssertNil(fake.removal("volume", "rm"), "unused since 0:00 on paper, but unwatched for an hour of it")
        _ = try await run(engine, clock, minutes: 60)   // 4:05 is two watched hours after 2:05
        XCTAssertEqual(fake.removal("volume", "rm"), ["volume", "rm", FakeDocker.old, FakeDocker.new])
    }

    func testAStoppedDockerDoesNotBreakTheWait() async throws {
        let f = try Fixture(), fake = FakeDocker(), clock = Clock(), engine = try engine(f, fake, clock)
        try await engine.save(automatic(f))
        _ = try await engine.runScheduleIfDue()
        _ = try await run(engine, clock, minutes: 30)   // seen unused since 0:00
        fake.running = false
        _ = try await run(engine, clock, minutes: 60)   // nothing can use a volume while the daemon is down
        fake.running = true
        _ = try await run(engine, clock, minutes: 65)   // the open 1 h run happens at 1:35, the next at 2:35
        XCTAssertEqual(fake.removal("volume", "rm"), ["volume", "rm", FakeDocker.old, FakeDocker.new], "watched since 0:00, Docker stopped or not")
    }

    func testStoppedContainerFirstThenItsVolumeAfterAnotherWait() async throws {
        let f = try Fixture(), clock = Clock(), data = FakeDocker.id("9")
        whole(clock)
        let now = clock.now()
        let fake = FakeDocker(volumes: [.anonymous(data, "3GB")], containers: [
            .init(id: FakeDocker.stopped, state: "exited", created: now - 30 * 86400, started: now - 30 * 86400, finished: now - 29 * 86400, size: "30.8MB", volumes: [data]),
        ])
        let engine = try engine(f, fake, clock)
        var p = automatic(f); p.docker.thorough = true
        try await engine.save(p)
        _ = try await engine.runScheduleIfDue()
        let first = try await run(engine, clock, minutes: 60)
        XCTAssertEqual(fake.removal("rm"), ["rm", FakeDocker.stopped], "without -v: the database's data is not removed with it")
        XCTAssertEqual(first.first { $0.path == "Docker · Stopped containers" }?.bytes, 30_800_000)
        XCTAssertEqual(fake.volumeNames, [data])
        _ = try await run(engine, clock, minutes: 60)
        XCTAssertNil(fake.removal("volume", "rm"), "the next check only sees the volume unused for the first time")
        _ = try await run(engine, clock, minutes: 115)
        XCTAssertNil(fake.removal("volume", "rm"))
        _ = try await run(engine, clock, minutes: 5)
        XCTAssertEqual(fake.removal("volume", "rm"), ["volume", "rm", data])
    }

    func testAutomaticCleanupNeedsNoWatchedFolder() async throws {
        let f = try Fixture(), fake = FakeDocker(), clock = Clock(), engine = try engine(f, fake, clock)
        var p = automatic(f); p.roots = []
        try await engine.save(p)
        // Without folders the app has nothing to scan and only runs the schedule.
        _ = try await engine.runScheduleIfDue()
        var entries: [HistoryEntry] = []
        for _ in 0..<12 { clock.advance(300); entries += try await engine.runScheduleIfDue() }
        XCTAssertEqual(entries.map(\.path), [images, cache])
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
        XCTAssertEqual(cleaned.map(\.path), [images, cache])
    }

    func testDockerFollowsAutomaticCleanup() async throws {
        let changes: [(inout Preferences) -> Void] = [{ $0.scheduled = false }, { $0.paused = true }, { $0.docker.automatic = false }]
        for change in changes {
            let f = try Fixture(), fake = FakeDocker(), clock = Clock(), engine = try engine(f, fake, clock)
            // Low space doesn't override any of these.
            var p = automatic(f); p.lowSpaceGB = 100_000; p.cleansWhenLow = true; change(&p)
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
        fake.running = false; fake.forget()
        let stopped = try await run(engine, clock, minutes: 90)
        XCTAssertTrue(stopped.isEmpty)
        XCTAssertFalse(fake.calls.contains { !["version", "context"].contains($0.first) }, "only the cheap checks, at each check")
        fake.running = true
        let started = try await run(engine, clock, minutes: 5)
        XCTAssertEqual(started.map(\.path), [images, cache], "cleaned at the first check after Docker starts")
    }

    func testLeaseHeldElsewhereKeepsTheIntervalAndTheFolderEntries() async throws {
        let f = try Fixture(), fake = FakeDocker(), clock = Clock(), thief = LeaseThief(f)
        whole(clock)
        let engine = try Engine(directory: f.state, home: f.home.path, activity: { .init(paths: []) },
                                clock: { thief.check(); return clock.now() }, docker: Docker(runner: fake.run))
        var p = automatic(f); p.keepHours = 1; p.roots[0].automatic = true
        try await engine.save(p)
        _ = try await engine.scan()
        _ = try await engine.runScheduleIfDue()
        // Docker is stopped until folder cleanup, so its interval is still open when the lease is taken.
        fake.running = false
        var folders: [HistoryEntry] = []
        for _ in 0..<24 where folders.isEmpty {
            clock.advance(300)
            _ = try await engine.scan()
            let entries = try await engine.runScheduleIfDue()
            folders = entries
            if entries.isEmpty { continue }
            XCTAssertTrue(thief.holding)
            XCTAssertEqual(entries.map(\.outcome), ["Cleaned"], "folder entries come back although the Docker step failed")
            XCTAssertEqual(entries.first?.path, f.target.path)
        }
        XCTAssertFalse(folders.isEmpty)
        fake.forget(); fake.running = true
        thief.release()
        let docker = try await run(engine, clock, minutes: 5)
        // The volumes have been watched since the switch went on, over the one-hour wait, through the stopped stretch.
        XCTAssertEqual(docker.map(\.path), [images, volumes, cache], "the interval stayed open")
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
            XCTAssertEqual(due.map(\.path), [images, cache])
        }
    }

    func testAnUnreachableRemoteDockerBreaksTheWait() async throws {
        let f = try Fixture(), fake = FakeDocker(), clock = Clock(), engine = try engine(f, fake, clock)
        fake.host = "ssh://build@example.invalid"
        try await engine.save(automatic(f))
        _ = try await engine.runScheduleIfDue()
        _ = try await run(engine, clock, minutes: 30)   // seen unused since 0:00
        // The connection drops for an hour. Containers on that machine can use and drop a volume meanwhile.
        fake.running = false
        _ = try await run(engine, clock, minutes: 60)
        fake.running = true
        _ = try await run(engine, clock, minutes: 120)  // back at 1:35, with runs then, at 2:35, and at 3:30 not yet
        XCTAssertNil(fake.removal("volume", "rm"), "unused since 0:00 on paper, but out of sight for an hour of it")
        _ = try await run(engine, clock, minutes: 10)   // the 3:35 run is two watched hours after 1:35
        XCTAssertEqual(fake.removal("volume", "rm"), ["volume", "rm", FakeDocker.old, FakeDocker.new])
    }

    /// Thirty watched minutes, then three hours asleep, then the first check after waking.
    private func sleepThroughTheWait(_ f: Fixture, host: String?) async throws -> (FakeDocker, Engine, Clock) {
        let fake = FakeDocker(), clock = Clock(), engine = try engine(f, fake, clock)
        if let host { fake.host = host }
        try await engine.save(automatic(f))
        _ = try await engine.runScheduleIfDue()
        _ = try await run(engine, clock, minutes: 30)   // seen unused since 0:00
        let asleep = clock.now(); clock.advance(3 * 3600)
        await engine.recordSleep(DateInterval(start: asleep, end: clock.now()))
        _ = try await run(engine, clock, minutes: 5)    // awake at 3:30, checked at 3:35
        return (fake, engine, clock)
    }
    func testSleepCountsAsWatchedForDockerOnThisMac() async throws {
        let (fake, _, _) = try await sleepThroughTheWait(Fixture(), host: nil)
        XCTAssertEqual(fake.removal("volume", "rm"), ["volume", "rm", FakeDocker.old, FakeDocker.new],
                       "Docker slept with the Mac, so nothing used the volumes meanwhile")
    }
    func testSleepBreaksTheWaitForDockerOnAnotherMachine() async throws {
        let f = try Fixture()   // owns the state folder, so it has to outlive the later runs
        let (fake, engine, clock) = try await sleepThroughTheWait(f, host: "ssh://build@example.invalid")
        XCTAssertNil(fake.removal("volume", "rm"), "that machine ran on for three hours nobody watched")
        _ = try await run(engine, clock, minutes: 115)  // runs at 4:35, and at 5:30 not yet
        XCTAssertNil(fake.removal("volume", "rm"))
        _ = try await run(engine, clock, minutes: 10)   // the 5:35 run is two watched hours after 3:35
        XCTAssertEqual(fake.removal("volume", "rm"), ["volume", "rm", FakeDocker.old, FakeDocker.new])
    }

    func testTurningDockerOffForgetsWhatWasSeen() async throws {
        let f = try Fixture(), fake = FakeDocker(), clock = Clock(), engine = try engine(f, fake, clock)
        var p = automatic(f)
        try await engine.save(p)
        _ = try await engine.runScheduleIfDue()
        _ = try await run(engine, clock, minutes: 60)                 // volumes seen unused since 0:00
        p.docker.automatic = false; try await engine.save(p)
        p.docker.automatic = true; try await engine.save(p)
        _ = try await run(engine, clock, minutes: 5)                  // a fresh interval and fresh sightings start at 1:05
        _ = try await run(engine, clock, minutes: 60)                 // the 2:05 run is over two hours after 0:00
        XCTAssertNil(fake.removal("volume", "rm"), "the sightings from before were dropped with the switch")
        _ = try await run(engine, clock, minutes: 60)                 // 3:05 is two hours after 1:05
        XCTAssertNotNil(fake.removal("volume", "rm"))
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
        XCTAssertEqual(cleaned.map(\.path), [images, cache])
        XCTAssertEqual(fake.removal("image", "prune")?.suffix(2), ["--filter", "until=120m"], "the wait still applies")
    }

    func testLowSpaceRunThatRemovesNothingBacksOffForAnHour() async throws {
        let f = try Fixture(), fake = FakeDocker(volumes: [], containers: []), clock = Clock(), engine = try engine(f, fake, clock)
        fake.empty = true
        var p = automatic(f); p.intervalHours = 24; p.lowSpaceGB = 100_000; p.cleansWhenLow = true
        try await engine.save(p)
        _ = try await engine.runScheduleIfDue()
        let early = try await run(engine, clock, minutes: 5)
        XCTAssertTrue(early.isEmpty)
        XCTAssertFalse(fake.removals.isEmpty, "low space started a run")
        fake.forget()
        _ = try await run(engine, clock, minutes: 55)
        XCTAssertTrue(fake.removals.isEmpty, "not retried every check")
        _ = try await run(engine, clock, minutes: 5)
        XCTAssertFalse(fake.removals.isEmpty, "retried an hour later")
    }
}
