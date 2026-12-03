import Foundation
import CSQLite
import CryptoKit
import Darwin

/// Optional evidence, never permission to delete. No prompts, messages, credentials, or transcripts are read.
public struct AgentContext: Sendable {
    public enum State: Sendable { case finished, unknown, active }
    public struct Session: Sendable {
        public var id: String?
        public var path: String
        public var provider: String
        public var state: State
        public var finishedAt: Date?
        public init(path: String, provider: String, state: State, finishedAt: Date? = nil, id: String? = nil) {
            self.id = id; self.path = path; self.provider = provider; self.state = state; self.finishedAt = finishedAt
        }
    }
    public var sessions: [Session]
    public var failures: [String]
    public init(sessions: [Session] = [], failures: [String] = []) { self.sessions = sessions; self.failures = failures }
    func matching(_ top: String) -> [Session] {
        sessions.filter { Paths.contains(top, $0.path) || Paths.contains($0.path, top) }
    }
    /// Compare ownership evidence, not UI text: adding another unknown owner must invalidate a review too.
    func revision(_ top: String) -> String {
        let records = matching(top).map { session in
            [session.id ?? "", session.path, session.provider, String(describing: session.state),
             session.finishedAt.map { String($0.timeIntervalSince1970) } ?? ""]
        }.sorted { $0.lexicographicallyPrecedes($1) }
        let data = (try? JSONEncoder().encode(records)) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    func protection(_ top: String) -> String? {
        if let failure = failures.first { return failure }
        return matching(top).first(where: { $0.state == .active }).map { "Active \($0.provider) session" }
    }
    func completion(_ top: String, since: Date) -> Bool {
        let owners = matching(top)
        return !owners.isEmpty && owners.allSatisfy { $0.state == .finished && ($0.finishedAt ?? .distantPast) >= since }
    }
    func summary(_ top: String) -> String? {
        let owners = matching(top)
        guard !owners.isEmpty else { return nil }
        return Set(owners.map(\.provider)).sorted().map { provider in
            let group = owners.filter { $0.provider == provider }
            return provider + (group.allSatisfy { $0.state == .finished } ? " finished" : " completion unconfirmed")
        }.joined(separator: " · ")
    }
}

/// Version-tolerant, read-only adapters. Unsupported installed schemas fail closed; absent tools are optional.
public struct AgentContextReader: Sendable {
    public let home: String
    public init(home: String = FileManager.default.homeDirectoryForCurrentUser.path) { self.home = home }
    public func capture() -> AgentContext {
        var result = AgentContext()
        // T3 is read first: a Codex thread T3 started can follow T3 only where a T3 record from this capture covers it.
        var covered = PathIndex()
        do {
            if let t3 = try t3() { result.sessions += t3.sessions; covered = t3.covered }
        } catch { result.failures.append("Couldn't inspect T3 session metadata") }
        for (name, read) in [("Codex", { try codex(covered: covered) }), ("Claude Code", claude)] {
            do { result.sessions += try read() }
            catch { result.failures.append("Couldn't inspect \(name) session metadata") }
        }
        return result
    }
    private func exists(_ path: String) throws -> Bool {
        var value = stat()
        if lstat(path, &value) == 0 { return true }
        if errno == ENOENT { return false }
        throw MetadataError.invalid
    }
    private func canonical(_ path: String) throws -> String {
        guard path.hasPrefix("/") else { throw MetadataError.invalid }
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }
    private func date(_ text: String?) -> Date? {
        guard let text else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }
    /// Nil when T3 isn't installed. `covered` holds the paths T3 answers for: every thread it still owns, plus
    /// threads the person deleted, which ended them. Deleted threads are never owners themselves.
    private func t3() throws -> (sessions: [AgentContext.Session], covered: PathIndex)? {
        let base = home + "/.t3/userdata/"
        let modern = try exists(base + "statev2.sqlite")
        let path = base + (modern ? "statev2.sqlite" : "state.sqlite")
        guard try exists(path) else { return nil }
        let db = try MetadataDatabase(path)
        if !modern {
            // Older installations still expose explicit settlement, but cannot attest to all delegated runs,
            // so they answer for no Codex thread.
            return (try db.rows("SELECT worktree_path FROM projection_threads WHERE worktree_path IS NOT NULL AND deleted_at IS NULL").map {
                .init(path: try canonical($0[0] ?? ""), provider: "T3", state: .unknown)
            }, PathIndex())
        }
        let rows = try db.rows("""
            SELECT t.thread_id, json_extract(t.payload_json,'$.worktreePath'),
              json_extract(t.payload_json,'$.settledOverride'), json_extract(t.payload_json,'$.settledAt'),
              t.archived_at, t.deleted_at, json_extract(t.payload_json,'$.lineage.parentThreadId'),
              EXISTS(SELECT 1 FROM orchestration_v2_projection_runs r WHERE r.thread_id=t.thread_id
                AND r.status NOT IN ('completed','cancelled','failed','interrupted')), p.workspace_root
            FROM orchestration_v2_projection_threads t LEFT JOIN projection_projects p ON p.project_id=t.project_id
            """)
        let byID = Dictionary(uniqueKeysWithValues: rows.compactMap { row in row[0].map { ($0, row) } })
        func resolve(_ row: [String?], projectRoot: Bool = true) throws -> String? {
            var current = row, visited = Set<String>()
            for _ in 0..<64 {
                if let path = current[1] { return path }
                guard let parent = current[6] else { return projectRoot ? current[8] : nil }
                guard visited.insert(parent).inserted, let next = byID[parent] else { throw MetadataError.invalid }
                current = next
            }
            throw MetadataError.invalid
        }
        var covered = PathIndex()
        let sessions: [AgentContext.Session] = try rows.compactMap { row in
            let active = row[7] == "1"
            if row[5] != nil && !active {
                // Deleting a thread is the person ending it, so it answers for its worktree without being an owner. Only a
                // worktree it names counts: a project root would cover every worktree inside it. Its lineage was never
                // checked before, so one that can't be placed covers nothing instead of failing.
                if let path = try? resolve(row, projectRoot: false), let path = try? canonical(path) { covered.insert(path) }
                return nil
            }
            guard let path = try resolve(row) else {
                if active { throw MetadataError.invalid }
                return nil
            }
            let finished = row[2] == "settled" || row[4] != nil
            return .init(path: try canonical(path), provider: "T3", state: active ? .active : finished ? .finished : .unknown,
                         finishedAt: date(row[4] ?? row[3]), id: row[0])
        }
        sessions.forEach { covered.insert($0.path) }
        return (sessions, covered)
    }
    private func codex(covered: PathIndex) throws -> [AgentContext.Session] {
        let directory = (home == FileManager.default.homeDirectoryForCurrentUser.path ? ProcessInfo.processInfo.environment["CODEX_HOME"] : nil) ?? home + "/.codex"
        guard try exists(directory) else { return [] }
        let names = try FileManager.default.contentsOfDirectory(atPath: directory).filter { $0.hasPrefix("state_") && $0.hasSuffix(".sqlite") }
        guard let name = names.sorted(by: { $0.compare($1, options: .numeric) == .orderedDescending }).first else { return [] }
        let db = try MetadataDatabase(directory + "/" + name)
        // Older Codex stores don't record who started a thread or why. Without both, every thread is its own owner.
        let columns = Set(try db.rows("SELECT name FROM pragma_table_info('threads')").compactMap { $0[0] })
        let attributed = columns.contains("originator") && columns.contains("thread_source")
        func column(_ name: String) -> String { attributed && columns.contains(name) ? name : "NULL" }
        let rows = try db.rows("SELECT cwd, archived, archived_at, id, \(column("originator")), \(column("thread_source")), \(column("source")) FROM threads")
        let threads = try rows.map { row in
            (session: AgentContext.Session(path: try canonical(row[0] ?? ""), provider: "Codex", state: row[1] == "1" ? .finished : .unknown,
                                           finishedAt: row[2].flatMap(Double.init).map { Date(timeIntervalSince1970: $0) }, id: row[3]),
             byT3: row[4] == "T3 Code",
             helper: ["subagent", "guardian_review"].contains(row[5] ?? "") || (row[6] ?? "").hasPrefix("{\"subagent\""))
        }
        // Nothing ever archives threads T3 started or helper threads (review guardians, spawned subagents), so each is
        // left out where something else answers for its path: a T3 record at or above it for a thread T3 started, and
        // for a helper also any other thread at or above it. Every worktree that matches a left-out thread then matches
        // what answers for it, so only a deleted T3 thread can leave it ownerless. Otherwise the thread counts as before.
        var starters = PathIndex()
        threads.filter { !$0.helper }.forEach { starters.insert($0.session.path) }
        return threads.filter { thread in
            if thread.byT3 && covered.covers(thread.session.path) { return false }
            return !(thread.helper && starters.covers(thread.session.path))
        }.map(\.session)
    }
    private func claude() throws -> [AgentContext.Session] {
        let directory = ((home == FileManager.default.homeDirectoryForCurrentUser.path ? ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"] : nil) ?? home + "/.claude") + "/sessions"
        guard try exists(directory) else { return [] }
        let files = try FileManager.default.contentsOfDirectory(atPath: directory).filter { $0.hasSuffix(".json") }
        guard files.count <= 10_000 else { throw MetadataError.invalid }
        return try files.map { file in
            let url = URL(fileURLWithPath: directory + "/" + file)
            guard let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 1_000_000 else { throw MetadataError.invalid }
            guard let record = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any],
                  let cwd = record["cwd"] as? String, let pid = record["pid"] as? Int32, pid > 0 else { throw MetadataError.invalid }
            // EPERM or PID reuse is conservatively active; stale files never imply task completion.
            let alive = kill(pid, 0) == 0 || errno != ESRCH
            return .init(path: try canonical(cwd), provider: "Claude Code", state: alive ? .active : .unknown, id: file)
        }
    }
}

private enum MetadataError: Error { case invalid }
/// Paths that answer for themselves and everything inside them, as `Paths.contains` decides, without comparing every pair.
private struct PathIndex: Sendable {
    private var paths = Set<String>()
    private static func physical(_ path: String) -> String { path.hasPrefix("/var/") || path.hasPrefix("/tmp/") ? "/private" + path : path }
    mutating func insert(_ path: String) { paths.insert(Self.physical(path)) }
    func covers(_ path: String) -> Bool {
        var current = Self.physical(path)
        while true {
            if paths.contains(current) { return true }
            guard current != "/", let slash = current.lastIndex(of: "/") else { return false }
            current = slash == current.startIndex ? "/" : String(current[..<slash])
        }
    }
}
/// Separate connection for every capture; never opens or creates a writable agent database.
private final class MetadataDatabase {
    private var db: OpaquePointer?
    init(_ path: String) throws {
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            sqlite3_close(db); db = nil; throw MetadataError.invalid
        }
        sqlite3_busy_timeout(db, 1000)
    }
    deinit { sqlite3_close(db) }
    func rows(_ sql: String) throws -> [[String?]] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw MetadataError.invalid }
        defer { sqlite3_finalize(statement) }
        var rows: [[String?]] = []
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { return rows }
            guard status == SQLITE_ROW, rows.count < 100_000 else { throw MetadataError.invalid }
            rows.append((0..<sqlite3_column_count(statement)).map { index in
                sqlite3_column_text(statement, index).map { String(cString: $0) }
            })
        }
    }
}
