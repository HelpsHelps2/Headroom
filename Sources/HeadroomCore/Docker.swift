import Foundation

/// What Docker can give back. Named volumes are never a category: they hold data nothing can rebuild.
public enum DockerCategory: String, Codable, CaseIterable, Sendable {
    case containers, images, volumes, buildCache, unusedImages
    public var title: String {
        switch self {
        case .containers: "Stopped containers"
        case .images: "Untagged images"
        case .volumes: "Unused anonymous volumes"
        case .buildCache: "Build cache"
        case .unusedImages: "Images no container uses"
        }
    }
    /// A stopped container can be started again and a tagged image saves a pull or rebuild, so a person turns these on.
    public var optional: Bool { self == .containers || self == .unusedImages }
    /// Data nothing refers to any more.
    public static let standard: Set<DockerCategory> = [.images, .volumes, .buildCache]
}

public struct DockerPreferences: Codable, Equatable, Sendable {
    /// Reclaims with automatic cleanup, on the same schedule and unused wait.
    public var automatic = false
    /// Also removes stopped containers and tagged images that no container uses.
    public var thorough = false
    public init(automatic: Bool = false, thorough: Bool = false) { self.automatic = automatic; self.thorough = thorough }
    public var categories: Set<DockerCategory> { thorough ? Set(DockerCategory.allCases) : DockerCategory.standard }
}

public struct DockerReport: Codable, Equatable, Sendable {
    /// `unreadable`: the daemon answered, but its disk usage didn't arrive in time or couldn't be read. That says nothing
    /// about what is unused, so it is kept apart from a stopped Docker.
    public enum State: String, Codable, Sendable { case notInstalled, notRunning, unreadable, ready }
    public var state: State
    /// Estimated bytes per category, keyed by `DockerCategory.rawValue`. Docker reports rounded sizes.
    public var reclaimable: [String: Int64]
    /// Named volumes nothing is using. Shown so their absence from the total is explained, never removed.
    public var namedVolumes: Int64
    public init(state: State, reclaimable: [String: Int64] = [:], namedVolumes: Int64 = 0) {
        self.state = state; self.reclaimable = reclaimable; self.namedVolumes = namedVolumes
    }
    public func bytes(_ category: DockerCategory) -> Int64 { reclaimable[category.rawValue] ?? 0 }
    public func bytes(_ categories: Set<DockerCategory>) -> Int64 { categories.reduce(0) { $0 + bytes($1) } }
}

/// What a cleanup removed. A kind is present once anything of it went, even when Docker gave no size for it, so a
/// removal is never left out of History for want of a number.
public struct DockerReclaim: Equatable, Sendable {
    public var bytes: [DockerCategory: Int64] = [:]
    /// Kinds with a removal whose size couldn't be read in full. Their bytes are what could be read.
    public var unsized: Set<DockerCategory> = []
    public init(bytes: [DockerCategory: Int64] = [:], unsized: Set<DockerCategory> = []) { self.bytes = bytes; self.unsized = unsized }
    public var isEmpty: Bool { bytes.isEmpty }
    mutating func add(_ category: DockerCategory, _ bytes: Int64, sized: Bool) {
        self.bytes[category, default: 0] += bytes
        if !sized { unsized.insert(category) }
    }
}

/// Reads and prunes through the person's own `docker` command. Docker decides what is unused at the moment of
/// removal, and Headroom never starts the daemon: a stopped Docker has nothing to say and nothing is removed.
public struct Docker: Sendable {
    typealias Runner = @Sendable (_ arguments: [String], _ timeout: Int) throws -> CommandResult
    /// Docker marks volumes created without a name with this label, and its own prune removes only those.
    static let anonymousLabel = "com.docker.volume.anonymous"
    let runner: Runner?

    init(runner: Runner?) { self.runner = runner }
    public init(home: String = FileManager.default.homeDirectoryForCurrentUser.path) {
        // Docker Desktop, Homebrew, MacPorts, Docker's own user install, and Rancher Desktop. An app's PATH has none of them.
        let places = ["/usr/local/bin/docker", "/opt/homebrew/bin/docker", "/opt/local/bin/docker", home + "/.docker/bin/docker",
                      home + "/.rd/bin/docker", "/Applications/Docker.app/Contents/Resources/bin/docker"]
        guard let docker = places.first(where: FileManager.default.isExecutableFile(atPath:)) else { runner = nil; return }
        runner = { try Command.run(docker, $0, timeout: $1) }
    }

    private func output(_ arguments: [String], timeout: Int = 30) -> String? {
        guard let result = try? runner?(arguments, timeout), result.status == 0 else { return nil }
        return result.output
    }
    /// For commands that print what they could and exit 1 for the rest, such as `docker volume inspect` when one
    /// name has gone since it was listed, or `docker rm` when Docker refuses one of several.
    private func anyOutput(_ arguments: [String], timeout: Int = 30) -> String? { (try? runner?(arguments, timeout))?.output }

    /// Whether the daemon answers, without the slow disk usage read. Its version is the cheapest thing it serves,
    /// and the client prints nothing for it when no daemon answers. A command that hangs isn't proof Docker is stopped,
    /// and neither is a failed connection to another machine, where containers may be running all the same. Only a
    /// socket on this Mac that doesn't answer counts as stopped.
    public func daemon() -> DockerReport.State {
        guard let runner else { return .notInstalled }
        guard let result = try? runner(["version", "--format", "{{.Server.Version}}"], 15) else { return .unreadable }
        if result.status == 0, !result.output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .ready }
        return isLocal() ? .notRunning : .unreadable
    }
    /// Whether the current context's daemon is behind a socket on this Mac. Such a daemon stops and sleeps with the
    /// Mac. One on another machine keeps running whatever this Mac does. Unknown counts as another machine.
    public func isLocal() -> Bool {
        let host = output(["context", "inspect", "--format", "{{.Endpoints.docker.Host}}"])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return host.hasPrefix("unix://")
    }

    public func report() -> DockerReport {
        let state = daemon()
        guard state == .ready else { return .init(state: state) }
        guard let usage = usage() else { return .init(state: .unreadable) }
        var sizes: [DockerCategory: Int64] = [:], named: Int64 = 0
        for container in usage.Containers ?? [] where !["running", "paused", "restarting"].contains(container.State ?? "") {
            sizes[.containers, default: 0] += Self.bytes(container.Size)
        }
        for image in usage.Images ?? [] where (Int(image.Containers?.text ?? "") ?? 1) == 0 {
            let untagged = image.Repository == "<none>" && image.Tag == "<none>"
            sizes[untagged ? .images : .unusedImages, default: 0] += Self.bytes(image.UniqueSize ?? image.Size)
        }
        for volume in usage.Volumes ?? [] where (Int(volume.Links?.text ?? "") ?? 1) == 0 {
            if Self.isAnonymous(name: volume.Name, labels: volume.Labels) { sizes[.volumes, default: 0] += Self.bytes(volume.Size) } else { named += Self.bytes(volume.Size) }
        }
        for cache in usage.BuildCache ?? [] where cache.InUse?.text != "true" { sizes[.buildCache, default: 0] += Self.bytes(cache.Size) }
        return .init(state: .ready, reclaimable: Dictionary(uniqueKeysWithValues: sizes.map { ($0.key.rawValue, $0.value) }), namedVolumes: named)
    }
    /// `docker system df -v` measures every volume, which takes a while on a full disk image.
    private func usage() -> Usage? {
        output(["system", "df", "-v", "--format", "{{json .}}"], timeout: 120).flatMap { try? JSONDecoder().decode(Usage.self, from: Data($0.utf8)) }
    }

    /// Removes what Docker reports unused in the given categories.
    /// `unusedFor` is the automatic wait: containers must have stopped that long ago, build cache gone unused that
    /// long, and images been created that long ago, since Docker doesn't track when an image was last used. Volumes
    /// have no time of their own to go by, so `volumes` names the ones an automatic run may remove: those Headroom
    /// itself has seen unused for the wait. A person's own cleanup passes neither and everything unused goes. With a
    /// wait and no names, no volume goes.
    public func reclaim(_ categories: Set<DockerCategory>, unusedFor: TimeInterval? = nil, volumes: Set<String>? = nil, now: Date = Date()) -> DockerReclaim {
        var result = DockerReclaim()
        // Nothing is attempted against a daemon that doesn't answer, whatever the caller checked before.
        guard daemon() == .ready else { return result }
        let age = unusedFor.map { ["--filter", "until=\(max(1, Int($0 / 60)))m"] } ?? []
        // Sizes come from one report read before anything goes: `docker rm` prints none, and removed data isn't listed after.
        let containersByID = unusedFor != nil && categories.contains(.containers)
        let usage = categories.contains(.volumes) || containersByID ? self.usage() : nil
        func prune(_ category: DockerCategory, _ arguments: [String]) {
            guard categories.contains(category), let text = output(arguments + ["-f"] + age, timeout: 600) else { return }
            let pruned = Self.pruned(text)
            if pruned.removed { result.add(category, pruned.bytes, sized: pruned.sized) }
        }
        // Volumes first: only the ones already unused go, not ones a container removed below was holding.
        if categories.contains(.volumes) { removeVolumes(unusedFor == nil ? volumes : volumes ?? [], sizes: usage, into: &result) }
        if let unusedFor, categories.contains(.containers) {
            removeContainers(stoppedFor: unusedFor, now: now, sizes: usage, into: &result)
        } else { prune(.containers, ["container", "prune"]) }
        // Untagged images first, so History credits them apart from the tagged ones `-a` adds.
        prune(.images, ["image", "prune"])
        prune(.unusedImages, ["image", "prune", "-a"])
        // `-a` here means every unused record, which is what the report counts. Without it Docker leaves some behind.
        if categories.contains(.buildCache), let command = buildCachePrune() { prune(.buildCache, command + ["-a"]) }
        return result
    }

    /// Anonymous volumes no container uses, by name. Nil when Docker can't say, which is never read as "none".
    /// Volumes are removed by name, not with `docker volume prune`: older Docker versions pruned named volumes too.
    public func unusedAnonymousVolumes() -> [String]? {
        // The label filter only narrows the list. Each volume is checked again from its own details.
        guard let listed = output(["volume", "ls", "-q", "--filter", "dangling=true", "--filter", "label=" + Self.anonymousLabel]) else { return nil }
        let names = Self.lines(listed).filter(Self.isHexID)
        guard !names.isEmpty else { return [] }
        // One name gone since the list makes the command exit 1 after printing the rest, so its status is ignored.
        guard let text = anyOutput(["volume", "inspect"] + names),
              let details = try? JSONDecoder().decode([VolumeDetail].self, from: Data(text.utf8)) else { return nil }
        return details.filter { Self.isHexID($0.Name) && $0.Labels?[Self.anonymousLabel] != nil }.map(\.Name)
    }
    private func removeVolumes(_ allowed: Set<String>?, sizes usage: Usage?, into result: inout DockerReclaim) {
        guard var names = unusedAnonymousVolumes() else { return }
        if let allowed { names = names.filter(allowed.contains) }
        guard !names.isEmpty else { return }
        // Without force, so Docker refuses a volume a container has started using. A refusal for one name still
        // removes the others, and the names it printed are the ones that went.
        let removed = Set(Self.lines(anyOutput(["volume", "rm"] + names, timeout: 600)))
        let gone = names.filter(removed.contains)
        guard !gone.isEmpty else { return }
        var sizes: [String: Int64] = [:]
        for volume in usage?.Volumes ?? [] { if let name = volume.Name, let size = Self.size(volume.Size) { sizes[name] = size } }
        result.add(.volumes, gone.reduce(0) { $0 + (sizes[$1] ?? 0) }, sized: gone.allSatisfy { sizes[$0] != nil })
    }

    /// `docker container prune --filter until=` compares creation time, so a container made last week and stopped a
    /// minute ago would go. An automatic run reads when each one stopped and removes by ID: without force, so Docker
    /// refuses one that started again, and without `-v`, so its anonymous volumes wait their own turn.
    private func removeContainers(stoppedFor wait: TimeInterval, now: Date, sizes usage: Usage?, into result: inout DockerReclaim) {
        guard let listed = output(["ps", "-a", "-q", "--no-trunc", "--filter", "status=created", "--filter", "status=exited", "--filter", "status=dead"]) else { return }
        let ids = Self.lines(listed).filter(Self.isHexID)
        guard !ids.isEmpty, let text = anyOutput(["inspect", "--type", "container"] + ids),
              let details = try? JSONDecoder().decode([ContainerDetail].self, from: Data(text.utf8)) else { return }
        let chosen = details.filter { detail in
            guard let state = detail.State, state.Running == false, state.Paused != true, state.Restarting != true,
                  ["created", "exited", "dead"].contains(state.Status ?? "") else { return false }
            // An unreadable time is not an old one.
            guard let stopped = Self.stopped(detail) else { return false }
            return now.timeIntervalSince(stopped) >= wait
        }.map(\.Id)
        guard !chosen.isEmpty else { return }
        let removed = Set(Self.lines(anyOutput(["rm"] + chosen, timeout: 600)))
        let gone = chosen.filter(removed.contains)
        guard !gone.isEmpty else { return }
        var sizes: [String: Int64] = [:]
        for container in usage?.Containers ?? [] { if let id = container.ID, let size = Self.size(container.Size) { sizes[id] = size } }
        result.add(.containers, gone.reduce(0) { $0 + (sizes[$1] ?? 0) }, sized: gone.allSatisfy { sizes[$0] != nil })
    }
    /// When a container stopped. One that never started has Docker's zero time for both, and its creation stands in.
    static func stopped(_ detail: ContainerDetail) -> Date? {
        if let finished = date(detail.State?.FinishedAt) { return finished }
        guard zeroTime(detail.State?.FinishedAt), zeroTime(detail.State?.StartedAt) else { return nil }
        return date(detail.Created)
    }
    private static func zeroTime(_ text: String?) -> Bool { text?.hasPrefix("0001-01-01") == true }
    /// Docker's times are RFC 3339 with nanoseconds, which the system parser doesn't take, and its zero time means never.
    static func date(_ text: String?) -> Date? {
        guard var text, !zeroTime(text) else { return nil }
        if let dot = text.firstIndex(of: "."), let end = text[dot...].dropFirst().firstIndex(where: { !$0.isNumber }) { text.removeSubrange(dot..<end) }
        return ISO8601DateFormatter().date(from: text)
    }

    /// `docker builder prune` is buildx's, and buildx prunes whichever builder `docker buildx use` last chose, which can
    /// be a container or cloud builder, while the report counts the daemon's own cache. Buildx names the daemon's own
    /// builder after the current Docker context (`default` is the builder of the context named `default`, which can be
    /// another daemon), so that builder is named explicitly and must use the docker driver on that context. Without
    /// buildx the plain command goes to the daemon. Nil, and build cache is left alone, when neither can be established.
    func buildCachePrune() -> [String]? {
        guard output(["buildx", "version"]) != nil else { return ["builder", "prune"] }
        guard let context = output(["context", "inspect", "--format", "{{.Name}}"])?.trimmingCharacters(in: .whitespacesAndNewlines),
              !context.isEmpty, !context.hasPrefix("-"), let builder = output(["buildx", "inspect", context]) else { return nil }
        // The first Driver line is the builder's, and each node after it names its endpoint.
        func field(_ name: String) -> String? {
            Self.lines(builder).lazy.compactMap { line -> String? in
                let parts = line.split(separator: ":", maxSplits: 1)
                return parts.count == 2 && parts[0] == name ? parts[1].trimmingCharacters(in: .whitespaces) : nil
            }.first
        }
        guard field("Driver") == "docker", field("Endpoint") == context else { return nil }
        return ["buildx", "prune", "--builder", context]
    }

    static func isAnonymous(name: String?, labels: String?) -> Bool {
        isHexID(name) && (labels ?? "").split(separator: ",").contains { $0 == anonymousLabel || $0.hasPrefix(anonymousLabel + "=") }
    }
    /// Docker names every anonymous volume, like every container ID, with 64 lowercase hex digits. A named volume can
    /// carry the anonymous label, or a label value that reads like it once the report's list is split at commas, but
    /// a person doesn't name a volume like this.
    static func isHexID(_ name: String?) -> Bool {
        guard let name, name.utf8.count == 64 else { return false }
        return name.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    static func lines(_ text: String?) -> [String] {
        (text ?? "").split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
    /// What a prune command printed: whether it removed anything, and the `Total reclaimed space: 7.217GB` or
    /// `Total: 1.84GB` it ended with. Anything listed besides headers and the total is something removed.
    static func pruned(_ text: String) -> (removed: Bool, bytes: Int64, sized: Bool) {
        let rows = Self.lines(text)
        let isTotal = { (line: String) in line.lowercased().hasPrefix("total") }
        let total = rows.last(where: isTotal).flatMap { $0.split(separator: ":").last }.flatMap { size(String($0)) }
        let listed = rows.contains { !isTotal($0) && !$0.hasPrefix("Deleted ") && !$0.hasPrefix("ID") }
        return (listed || (total ?? 0) > 0, total ?? 0, total != nil)
    }
    /// Docker prints decimal sizes such as `6.272GB`, `645.6MB`, `0B`, or `30.8MB (virtual 462MB)`.
    static func bytes(_ text: String?) -> Int64 { size(text) ?? 0 }
    static func size(_ text: String?) -> Int64? {
        guard let token = text?.trimmingCharacters(in: .whitespaces).split(separator: " ").first else { return nil }
        let units: [(String, Double)] = [("TB", 1e12), ("GB", 1e9), ("MB", 1e6), ("kB", 1e3), ("KB", 1e3), ("B", 1)]
        for (suffix, scale) in units where token.hasSuffix(suffix) {
            guard let value = Double(token.dropLast(suffix.count)), value >= 0 else { return nil }
            return Int64(value * scale)
        }
        return nil
    }

    /// Docker's templates print counts and flags as text, but a version that printed them as numbers shouldn't read as unreadable.
    struct Loose: Decodable {
        var text: String
        init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer()
            if let string = try? value.decode(String.self) { text = string }
            else if let flag = try? value.decode(Bool.self) { text = flag ? "true" : "false" }
            else { text = String(try value.decode(Int.self)) }
        }
    }
    // Field names are Docker's own.
    struct Usage: Decodable {
        struct Image: Decodable { var Repository: String?, Tag: String?, Containers: Loose?, Size: String?, UniqueSize: String? }
        struct Container: Decodable { var ID: String?, State: String?, Size: String? }
        struct Volume: Decodable { var Name: String?, Labels: String?, Links: Loose?, Size: String? }
        struct Cache: Decodable { var InUse: Loose?, Size: String? }
        var Images: [Image]?, Containers: [Container]?, Volumes: [Volume]?, BuildCache: [Cache]?
    }
    struct VolumeDetail: Decodable { var Name: String, Labels: [String: String]? }
    struct ContainerDetail: Decodable {
        struct State: Decodable { var Status: String?, Running: Bool?, Paused: Bool?, Restarting: Bool?, StartedAt: String?, FinishedAt: String? }
        var Id: String, Created: String?, State: State?
    }
}
