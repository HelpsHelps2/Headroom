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
    public enum State: String, Codable, Sendable { case notInstalled, notRunning, ready }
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

/// Reads and prunes through the person's own `docker` command. Docker decides what is unused at the moment of
/// removal, and Headroom never starts the daemon: a stopped Docker has nothing to say and nothing is removed.
public struct Docker: Sendable {
    typealias Runner = @Sendable (_ arguments: [String], _ timeout: Int) throws -> CommandResult
    /// Docker marks volumes created without a name with this label, and its own prune removes only those.
    static let anonymousLabel = "com.docker.volume.anonymous"
    let runner: Runner?

    init(runner: Runner?) { self.runner = runner }
    public init(home: String = FileManager.default.homeDirectoryForCurrentUser.path) {
        let places = ["/usr/local/bin/docker", "/opt/homebrew/bin/docker", home + "/.docker/bin/docker",
                      "/Applications/Docker.app/Contents/Resources/bin/docker"]
        guard let docker = places.first(where: FileManager.default.isExecutableFile(atPath:)) else { runner = nil; return }
        runner = { try Command.run(docker, $0, timeout: $1) }
    }

    private func output(_ arguments: [String], timeout: Int = 30) -> String? {
        guard let result = try? runner?(arguments, timeout), result.status == 0 else { return nil }
        return result.output
    }

    public func report() -> DockerReport {
        guard runner != nil else { return .init(state: .notInstalled) }
        guard let text = output(["system", "df", "-v", "--format", "{{json .}}"]),
              let usage = try? JSONDecoder().decode(Usage.self, from: Data(text.utf8)) else { return .init(state: .notRunning) }
        var sizes: [DockerCategory: Int64] = [:], named: Int64 = 0
        for container in usage.Containers ?? [] where !["running", "paused", "restarting"].contains(container.State ?? "") {
            sizes[.containers, default: 0] += Self.bytes(container.Size)
        }
        for image in usage.Images ?? [] where (Int(image.Containers?.text ?? "") ?? 1) == 0 {
            let untagged = image.Repository == "<none>" && image.Tag == "<none>"
            sizes[untagged ? .images : .unusedImages, default: 0] += Self.bytes(image.UniqueSize ?? image.Size)
        }
        for volume in usage.Volumes ?? [] where (Int(volume.Links?.text ?? "") ?? 1) == 0 {
            if Self.isAnonymous(labels: volume.Labels) { sizes[.volumes, default: 0] += Self.bytes(volume.Size) } else { named += Self.bytes(volume.Size) }
        }
        for cache in usage.BuildCache ?? [] where cache.InUse?.text != "true" { sizes[.buildCache, default: 0] += Self.bytes(cache.Size) }
        return .init(state: .ready, reclaimable: Dictionary(uniqueKeysWithValues: sizes.map { ($0.key.rawValue, $0.value) }), namedVolumes: named)
    }

    /// Removes what Docker reports unused in the given categories and returns what each gave back.
    /// `unusedFor` is the automatic wait: only data at least that old goes. A person's own cleanup passes nil.
    public func reclaim(_ categories: Set<DockerCategory>, unusedFor: TimeInterval? = nil, now: Date = Date()) -> [DockerCategory: Int64] {
        var freed: [DockerCategory: Int64] = [:]
        let age = unusedFor.map { ["--filter", "until=\(max(1, Int($0 / 60)))m"] } ?? []
        func prune(_ category: DockerCategory, _ arguments: [String]) {
            guard categories.contains(category), let text = output(arguments + ["-f"] + age, timeout: 600) else { return }
            freed[category, default: 0] += Self.reclaimed(text)
        }
        // Volumes first: only the ones already unused when the report was read go, not ones a container removed below was holding.
        if categories.contains(.volumes) { freed[.volumes] = removeVolumes(unusedFor: unusedFor, now: now) }
        prune(.containers, ["container", "prune"])
        // `-a` covers untagged images too, so the two image categories are one command when both are wanted.
        if categories.contains(.unusedImages) { prune(.unusedImages, ["image", "prune", "-a"]) } else { prune(.images, ["image", "prune"]) }
        // `-a` here means every unused record, which is what the report counts. Without it Docker leaves all but dangling ones.
        prune(.buildCache, ["builder", "prune", "-a"])
        return freed.filter { $0.value > 0 }
    }

    /// Volumes are removed by name, not with `docker volume prune`: older Docker versions pruned named volumes too, and
    /// prune has no age filter. Each name is checked for Docker's anonymous label first, and `docker volume rm` without
    /// force refuses anything a container still uses.
    private func removeVolumes(unusedFor: TimeInterval?, now: Date) -> Int64 {
        guard let listed = output(["volume", "ls", "-q", "--filter", "dangling=true"]) else { return 0 }
        let names = listed.split(separator: "\n").map(String.init).filter { !$0.isEmpty && !$0.hasPrefix("-") }
        guard !names.isEmpty, let text = output(["volume", "inspect"] + names),
              let details = try? JSONDecoder().decode([VolumeDetail].self, from: Data(text.utf8)) else { return 0 }
        let chosen = details.filter { detail in
            guard detail.Labels?[Self.anonymousLabel] != nil else { return false }
            guard let unusedFor else { return true }
            // An unreadable creation time is not an old one.
            guard let created = detail.CreatedAt.flatMap(ISO8601DateFormatter().date(from:)) else { return false }
            return now.timeIntervalSince(created) >= unusedFor
        }.map(\.Name)
        guard !chosen.isEmpty else { return 0 }
        let sizes = (output(["system", "df", "-v", "--format", "{{json .}}"]).flatMap { try? JSONDecoder().decode(Usage.self, from: Data($0.utf8)) })?.Volumes ?? []
        // Without force. A failure for one name still removes the others, and the names it printed are the ones that went.
        let removed = Set(((try? runner?(["volume", "rm"] + chosen, 600))?.output ?? "").split(separator: "\n").map(String.init))
        return sizes.filter { removed.contains($0.Name ?? "") }.reduce(0) { $0 + Self.bytes($1.Size) }
    }

    static func isAnonymous(labels: String?) -> Bool {
        (labels ?? "").split(separator: ",").contains { $0 == anonymousLabel || $0.hasPrefix(anonymousLabel + "=") }
    }
    /// `Total reclaimed space: 7.217GB` from a prune command.
    static func reclaimed(_ text: String) -> Int64 {
        guard let line = text.split(separator: "\n").last(where: { $0.lowercased().hasPrefix("total") }),
              let value = line.split(separator: ":").last else { return 0 }
        return bytes(String(value))
    }
    /// Docker prints decimal sizes such as `6.272GB`, `645.6MB`, `0B`, or `30.8MB (virtual 462MB)`.
    static func bytes(_ text: String?) -> Int64 {
        guard let token = text?.trimmingCharacters(in: .whitespaces).split(separator: " ").first else { return 0 }
        let units: [(String, Double)] = [("TB", 1e12), ("GB", 1e9), ("MB", 1e6), ("kB", 1e3), ("KB", 1e3), ("B", 1)]
        for (suffix, scale) in units where token.hasSuffix(suffix) {
            guard let value = Double(token.dropLast(suffix.count)), value >= 0 else { return 0 }
            return Int64(value * scale)
        }
        return 0
    }

    /// Docker's templates print counts and flags as text, but a version that printed them as numbers shouldn't read as "not running".
    private struct Loose: Decodable {
        var text: String
        init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer()
            if let string = try? value.decode(String.self) { text = string }
            else if let flag = try? value.decode(Bool.self) { text = flag ? "true" : "false" }
            else { text = String(try value.decode(Int.self)) }
        }
    }
    // Field names are Docker's own.
    private struct Usage: Decodable {
        struct Image: Decodable { var Repository: String?, Tag: String?, Containers: Loose?, Size: String?, UniqueSize: String? }
        struct Container: Decodable { var State: String?, Size: String? }
        struct Volume: Decodable { var Name: String?, Labels: String?, Links: Loose?, Size: String? }
        struct Cache: Decodable { var InUse: Loose?, Size: String? }
        var Images: [Image]?, Containers: [Container]?, Volumes: [Volume]?, BuildCache: [Cache]?
    }
    private struct VolumeDetail: Decodable { var Name: String, CreatedAt: String?, Labels: [String: String]? }
}
