import XCTest
@testable import HeadroomCore

final class AgentContextTests: XCTestCase {
    func database(_ f: RepositoryFixture, _ name: String, _ sql: String) throws {
        let path = f.home.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        let result = try Command.run("/usr/bin/sqlite3", [path.path, sql])
        XCTAssertEqual(result.status, 0, result.error)
    }
    func t3(_ f: RepositoryFixture, records: [[String: Any]], active: [String] = [], deleted: [String] = []) throws {
        func quote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "''") + "'" }
        var sql = "CREATE TABLE projection_projects(project_id TEXT, workspace_root TEXT); CREATE TABLE orchestration_v2_projection_threads(thread_id TEXT, project_id TEXT, payload_json TEXT, archived_at TEXT, deleted_at TEXT); CREATE TABLE orchestration_v2_projection_runs(thread_id TEXT, status TEXT);"
        for record in records {
            let json = String(decoding: try JSONSerialization.data(withJSONObject: record), as: UTF8.self)
            let id = record["id"] as! String
            sql += "INSERT INTO orchestration_v2_projection_threads VALUES(\(quote(id)),NULL,\(quote(json)),NULL,\(deleted.contains(id) ? "'2026-11-20T12:00:00Z'" : "NULL"));"
        }
        for id in active { sql += "INSERT INTO orchestration_v2_projection_runs VALUES(\(quote(id)),'running');" }
        try database(f, ".t3/userdata/statev2.sqlite", sql)
    }
    func testAbsentIntegrationsDoNotRequireAnyAgent() throws {
        let f = try RepositoryFixture(), context = AgentContextReader(home: f.home.path).capture()
        XCTAssertTrue(context.sessions.isEmpty); XCTAssertTrue(context.failures.isEmpty)
    }
    func testT3ActiveChildProtectsSettledParentAndSharedOwnersPreventCompletion() throws {
        let f = try RepositoryFixture(), tree = try f.worktree("done")
        try t3(f, records: [
            ["id": "parent", "worktreePath": tree.path, "settledOverride": "settled", "settledAt": "2026-11-16T12:00:00Z"],
            ["id": "child", "lineage": ["parentThreadId": "parent"]]
        ], active: ["child"])
        let context = AgentContextReader(home: f.home.path).capture()
        XCTAssertTrue(context.failures.isEmpty)
        XCTAssertEqual(context.protection(tree.path), "Active T3 session")
        XCTAssertFalse(context.completion(tree.path, since: .distantPast))
    }
    func testT3SettlementAndCodexArchiveMustAgreeForSharedWorktree() throws {
        let f = try RepositoryFixture(), tree = try f.worktree("done")
        try t3(f, records: [["id": "parent", "worktreePath": tree.path, "settledOverride": "settled", "settledAt": "2026-11-16T12:00:00Z"]])
        var context = AgentContextReader(home: f.home.path).capture()
        XCTAssertTrue(context.completion(tree.path, since: .distantPast))
        try database(f, ".codex/state_5.sqlite", "CREATE TABLE threads(cwd TEXT,archived INTEGER,archived_at INTEGER,id TEXT); INSERT INTO threads VALUES('\(tree.path)',0,NULL,'codex-thread');")
        context = AgentContextReader(home: f.home.path).capture()
        XCTAssertFalse(context.completion(tree.path, since: .distantPast))
        XCTAssertNil(context.protection(tree.path))
        try database(f, ".codex/state_5.sqlite", "UPDATE threads SET archived=1,archived_at=1794830400;")
        context = AgentContextReader(home: f.home.path).capture()
        XCTAssertTrue(context.completion(tree.path, since: .distantPast))
        XCTAssertFalse(context.completion(tree.path, since: .distantFuture))
    }
    /// The columns current Codex stores use to say who started a thread. `rows` are `(id, archived, originator, thread_source, source)`.
    func codex(_ f: RepositoryFixture, cwd: String, rows: [(String, Int, String, String, String)]) throws {
        var sql = "CREATE TABLE threads(cwd TEXT,archived INTEGER,archived_at INTEGER,id TEXT,originator TEXT,thread_source TEXT,source TEXT);"
        for row in rows {
            sql += "INSERT INTO threads VALUES('\(cwd)',\(row.1),\(row.1 == 1 ? "1794830400" : "NULL"),'\(row.0)','\(row.2)','\(row.3)','\(row.4)');"
        }
        try database(f, ".codex/state_5.sqlite", sql)
    }
    func testCodexSessionsStartedByT3FollowT3Settlement() async throws {
        let f = try RepositoryFixture(), tree = try f.worktree("done")
        try t3(f, records: [["id": "parent", "worktreePath": tree.path, "settledOverride": "settled", "settledAt": "2099-01-01T00:00:00Z"]])
        // T3 never archives the Codex threads it starts, and Codex never archives its review guardians.
        try codex(f, cwd: tree.path, rows: [
            ("provider-session", 0, "T3 Code", "", "vscode"),
            ("guardian", 0, "T3 Code", "guardian_review", #"{"subagent":{"other":"guardian"}}"#),
        ])
        let context = AgentContextReader(home: f.home.path).capture()
        XCTAssertTrue(context.failures.isEmpty)
        XCTAssertEqual(context.summary(tree.path), "T3 finished")
        XCTAssertTrue(context.completion(tree.path, since: .distantPast))
        let engine = try Engine(directory: f.state, home: f.home.path, activity: { .init(paths: []) },
                                pullRequests: .init(provider: { _ in [] }), agents: { AgentContextReader(home: f.home.path).capture() })
        let statuses = try await f.survey(engine)
        XCTAssertEqual(statuses[tree.path]?.verdict, .ready)
    }
    func testCodexSessionsStartedByT3StillWaitForT3ToSettle() throws {
        let f = try RepositoryFixture(), tree = try f.worktree("done")
        try t3(f, records: [["id": "parent", "worktreePath": tree.path]])
        try codex(f, cwd: tree.path, rows: [("provider-session", 0, "T3 Code", "", "vscode")])
        let context = AgentContextReader(home: f.home.path).capture()
        XCTAssertEqual(context.summary(tree.path), "T3 completion unconfirmed")
        XCTAssertFalse(context.completion(tree.path, since: .distantPast))
    }
    func testCodexSessionsStartedByT3CountOnTheirOwnWhenT3RecordsAreGone() throws {
        let f = try RepositoryFixture(), tree = try f.worktree("done")
        try codex(f, cwd: tree.path, rows: [("provider-session", 0, "T3 Code", "", "vscode")])
        let context = AgentContextReader(home: f.home.path).capture()
        XCTAssertEqual(context.summary(tree.path), "Codex completion unconfirmed")
        XCTAssertFalse(context.completion(tree.path, since: .distantPast))
    }
    func testCodexHelperThreadsFollowTheThreadThatStartedThem() throws {
        let f = try RepositoryFixture(), tree = try f.worktree("done")
        let helpers = [
            ("guardian", 0, "Codex Desktop", "guardian_review", #"{"subagent":{"other":"guardian"}}"#),
            ("spawned", 0, "", "subagent", #"{"subagent":{"thread_spawn":{"parent_thread_id":"mine","depth":1}}}"#),
            ("older-guardian", 0, "", "", #"{"subagent":{"other":"guardian"}}"#),
        ]
        try codex(f, cwd: tree.path, rows: [("mine", 1, "Codex Desktop", "user", "vscode")] + helpers)
        var context = AgentContextReader(home: f.home.path).capture()
        XCTAssertEqual(context.matching(tree.path).map(\.id), ["mine"])
        XCTAssertTrue(context.completion(tree.path, since: .distantPast))
        // The person's own thread still has to be archived, whoever else worked alongside it.
        try database(f, ".codex/state_5.sqlite", "UPDATE threads SET archived=0,archived_at=NULL WHERE id='mine';")
        context = AgentContextReader(home: f.home.path).capture()
        XCTAssertFalse(context.completion(tree.path, since: .distantPast))
    }
    /// The verdict a worktree gets once it is past the unused window, so only agent completion can hold it back.
    func agedVerdict(_ f: RepositoryFixture, _ tree: URL) async throws -> WorktreeVerdict? {
        try await f.survey(try f.engine())[tree.path]?.verdict
    }
    func testCodexSessionStartedByT3CountsWhenT3HasNoRecordForItsWorktree() async throws {
        let f = try RepositoryFixture(), tree = try f.worktree("done"), other = try f.worktree("other")
        try t3(f, records: [["id": "elsewhere", "worktreePath": other.path, "settledOverride": "settled", "settledAt": "2099-01-01T00:00:00Z"]])
        try codex(f, cwd: tree.path, rows: [("provider-session", 0, "T3 Code", "", "vscode")])
        let context = AgentContextReader(home: f.home.path).capture()
        XCTAssertTrue(context.failures.isEmpty)
        XCTAssertEqual(context.summary(tree.path), "Codex completion unconfirmed")
        let verdict = try await agedVerdict(f, tree)
        XCTAssertEqual(verdict, .needsLook)
    }
    func testCodexSessionStartedByT3CountsWhenT3StoreIsEmpty() async throws {
        let f = try RepositoryFixture(), tree = try f.worktree("done")
        try t3(f, records: [])
        try codex(f, cwd: tree.path, rows: [("provider-session", 0, "T3 Code", "", "vscode")])
        XCTAssertEqual(AgentContextReader(home: f.home.path).capture().summary(tree.path), "Codex completion unconfirmed")
        let verdict = try await agedVerdict(f, tree)
        XCTAssertEqual(verdict, .needsLook)
    }
    func testLegacyT3StoreAnswersForNoCodexSession() throws {
        let f = try RepositoryFixture(), tree = try f.worktree("done")
        try database(f, ".t3/userdata/state.sqlite", "CREATE TABLE projection_threads(worktree_path TEXT, deleted_at TEXT); INSERT INTO projection_threads VALUES('\(tree.path)',NULL);")
        try codex(f, cwd: tree.path, rows: [("provider-session", 1, "T3 Code", "", "vscode")])
        let context = AgentContextReader(home: f.home.path).capture()
        XCTAssertEqual(context.matching(tree.path).map(\.provider).sorted(), ["Codex", "T3"])
        XCTAssertFalse(context.completion(tree.path, since: .distantPast))
    }
    func testDeletedT3ThreadEndsTheCodexSessionsItStarted() async throws {
        let f = try RepositoryFixture(), tree = try f.worktree("done")
        try t3(f, records: [["id": "gone", "worktreePath": tree.path]], deleted: ["gone"])
        try codex(f, cwd: tree.path, rows: [
            ("provider-session", 0, "T3 Code", "", "vscode"),
            ("guardian", 0, "T3 Code", "guardian_review", #"{"subagent":{"other":"guardian"}}"#),
        ])
        let context = AgentContextReader(home: f.home.path).capture()
        XCTAssertTrue(context.failures.isEmpty)
        XCTAssertTrue(context.matching(tree.path).isEmpty)
        let verdict = try await agedVerdict(f, tree)
        XCTAssertEqual(verdict, .ready)
    }
    func testDeletedT3ThreadWithOnlyAProjectRootEndsNothing() throws {
        let f = try RepositoryFixture(), tree = try f.worktree("done")
        try t3(f, records: [["id": "gone"]], deleted: ["gone"])
        // A project root holding every worktree must not cover all of them once its thread is deleted.
        try database(f, ".t3/userdata/statev2.sqlite", "INSERT INTO projection_projects VALUES('project','\(f.trees.path)'); UPDATE orchestration_v2_projection_threads SET project_id='project';")
        try codex(f, cwd: tree.path, rows: [("provider-session", 0, "T3 Code", "", "vscode")])
        let context = AgentContextReader(home: f.home.path).capture()
        XCTAssertTrue(context.failures.isEmpty)
        XCTAssertEqual(context.summary(tree.path), "Codex completion unconfirmed")
    }
    func testHelperWithNothingAnsweringForItsPathStillCounts() async throws {
        let f = try RepositoryFixture(), tree = try f.worktree("done"), other = try f.worktree("other")
        let guardian = ("guardian", 0, "T3 Code", "guardian_review", #"{"subagent":{"other":"guardian"}}"#)
        try codex(f, cwd: tree.path, rows: [guardian])
        XCTAssertEqual(AgentContextReader(home: f.home.path).capture().matching(tree.path).map(\.id), ["guardian"])
        var verdict = try await agedVerdict(f, tree)
        XCTAssertEqual(verdict, .needsLook)
        // A T3 record for another worktree doesn't answer for this one.
        try t3(f, records: [["id": "elsewhere", "worktreePath": other.path, "settledOverride": "settled", "settledAt": "2099-01-01T00:00:00Z"]])
        XCTAssertEqual(AgentContextReader(home: f.home.path).capture().matching(tree.path).map(\.id), ["guardian"])
        verdict = try await agedVerdict(f, tree)
        XCTAssertEqual(verdict, .needsLook)
    }
    func testCodexDesktopGuardianAloneStillCounts() async throws {
        let f = try RepositoryFixture(), tree = try f.worktree("done")
        try codex(f, cwd: tree.path, rows: [("guardian", 0, "Codex Desktop", "guardian_review", #"{"subagent":{"other":"guardian"}}"#)])
        XCTAssertEqual(AgentContextReader(home: f.home.path).capture().summary(tree.path), "Codex completion unconfirmed")
        let verdict = try await agedVerdict(f, tree)
        XCTAssertEqual(verdict, .needsLook)
    }
    func testSubagentFollowsTheThreadBesideIt() async throws {
        let f = try RepositoryFixture(), tree = try f.worktree("done")
        let subagent = ("spawned", 0, "Codex Desktop", "subagent", #"{"subagent":{"thread_spawn":{"parent_thread_id":"mine","depth":1}}}"#)
        try codex(f, cwd: tree.path, rows: [("mine", 0, "Codex Desktop", "user", "vscode"), subagent])
        var context = AgentContextReader(home: f.home.path).capture()
        XCTAssertEqual(context.matching(tree.path).map(\.id), ["mine"])
        var verdict = try await agedVerdict(f, tree)
        XCTAssertEqual(verdict, .needsLook)
        try database(f, ".codex/state_5.sqlite", "UPDATE threads SET archived=1,archived_at=1794830400 WHERE id='mine';")
        context = AgentContextReader(home: f.home.path).capture()
        XCTAssertTrue(context.completion(tree.path, since: .distantPast))
        verdict = try await agedVerdict(f, tree)
        XCTAssertEqual(verdict, .ready)
    }
    func testCodexStoreWithoutThreadSourceCountsEveryThread() async throws {
        let f = try RepositoryFixture(), tree = try f.worktree("done")
        try t3(f, records: [["id": "parent", "worktreePath": tree.path, "settledOverride": "settled", "settledAt": "2099-01-01T00:00:00Z"]])
        try database(f, ".codex/state_5.sqlite", """
            CREATE TABLE threads(cwd TEXT,archived INTEGER,archived_at INTEGER,id TEXT,originator TEXT,source TEXT);
            INSERT INTO threads VALUES('\(tree.path)',0,NULL,'provider-session','T3 Code','vscode');
            INSERT INTO threads VALUES('\(tree.path)',0,NULL,'spawned','T3 Code','{"subagent":{"other":"guardian"}}');
            """)
        let context = AgentContextReader(home: f.home.path).capture()
        XCTAssertTrue(context.failures.isEmpty)
        XCTAssertEqual(context.matching(tree.path).compactMap(\.id).sorted(), ["parent", "provider-session", "spawned"])
        let verdict = try await agedVerdict(f, tree)
        XCTAssertEqual(verdict, .needsLook)
    }
    func testUnsupportedInstalledSchemaIsNotInactivity() throws {
        let f = try RepositoryFixture()
        try database(f, ".codex/state_999.sqlite", "CREATE TABLE changed_schema(id TEXT);")
        let context = AgentContextReader(home: f.home.path).capture()
        XCTAssertFalse(context.failures.isEmpty)
        XCTAssertNotNil(context.protection(f.trees.path))
    }
    func testClaudeLiveSessionProtectsEvenWhenItsResponseEnded() throws {
        let f = try RepositoryFixture(), tree = try f.worktree("done")
        let directory = f.home.appendingPathComponent(".claude/sessions")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let json: [String: Any] = ["cwd": tree.path, "pid": ProcessInfo.processInfo.processIdentifier, "status": "idle"]
        try JSONSerialization.data(withJSONObject: json).write(to: directory.appendingPathComponent("session.json"))
        let context = AgentContextReader(home: f.home.path).capture()
        XCTAssertTrue(context.failures.isEmpty)
        XCTAssertEqual(context.protection(tree.path), "Active Claude Code session")
        XCTAssertFalse(context.completion(tree.path, since: .distantPast))
    }
    func testRecentWorkRequiresSelectionAndCanActuallyBeRemoved() async throws {
        let f = try RepositoryFixture(), tree = try f.worktree("done"), engine = try f.engine(later: 0)
        let statuses = try await f.survey(engine)
        XCTAssertEqual(statuses[tree.path]?.verdict, .needsLook)
        do { _ = try await engine.planWorktreeRemoval(tops: [tree.path]); XCTFail("Must explicitly select recent work") } catch {}
        let plan = try await engine.planWorktreeRemoval(tops: [tree.path], approvingIgnored: [tree.path])
        let entries = try await engine.removeWorktrees(plan)
        XCTAssertEqual(entries.first?.outcome, "Cleaned", entries.first?.detail ?? "")
        XCTAssertFalse(f.exists(tree))
    }
    func testFinishedContextRecommendsRecentMergedWorkButNeverUnmergedWork() async throws {
        let f = try RepositoryFixture(), done = try f.worktree("done"), local = try f.worktree("local", commits: 1)
        let context = AgentContext(sessions: [done, local].map { .init(path: $0.path, provider: "Fixture", state: .finished, finishedAt: .distantFuture) })
        let engine = try Engine(directory: f.state, home: f.home.path, activity: { .init(paths: []) },
                                pullRequests: .init(provider: { _ in [] }), agents: { context })
        let statuses = try await f.survey(engine)
        XCTAssertEqual(statuses[done.path]?.verdict, .ready)
        XCTAssertEqual(statuses[local.path]?.rule, .onlyOnThisMac)
    }
    func testSessionResumingAfterReviewBlocksDeletion() async throws {
        let f = try RepositoryFixture(), tree = try f.worktree("done")
        let context = Locked(AgentContext())
        let engine = try Engine(directory: f.state, home: f.home.path, activity: { .init(paths: []) },
                                pullRequests: .init(provider: { _ in [] }), agents: { context.with { $0 } })
        _ = try await f.survey(engine)
        let plan = try await engine.planWorktreeRemoval(tops: [tree.path], approvingIgnored: [tree.path])
        context.with { $0 = .init(sessions: [.init(path: tree.path, provider: "T3", state: .active)]) }
        let entries = try await engine.removeWorktrees(plan)
        XCTAssertEqual(entries.first?.outcome, "Skipped")
        XCTAssertTrue(f.exists(tree))
    }
    func testRecentNestedRepositoryStillBlocksRemoval() async throws {
        let f = try RepositoryFixture(), tree = try f.worktree("done")
        let nested = tree.appendingPathComponent("build/nested")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try f.run(nested, "init", "-q")
        let statuses = try await f.survey(try f.engine(later: 0))
        XCTAssertEqual(statuses[tree.path]?.rule, .nestedWorktree)
    }
    func testAgentResumingAlsoProtectsBuildOutput() async throws {
        let f = try Fixture(), context = Locked(AgentContext())
        let engine = try Engine(directory: f.state, home: f.home.path, activity: { .init(paths: []) }, agents: { context.with { $0 } })
        try await engine.save(f.preferences())
        _ = try await engine.scan()
        let plan = try await engine.plan(paths: [f.target.path])
        context.with { $0 = .init(sessions: [.init(path: f.project.path, provider: "T3", state: .active)]) }
        let entries = try await engine.execute(plan)
        XCTAssertEqual(entries.first?.outcome, "Skipped")
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.target.path))
    }
    func testUnreadableAgentMetadataBlocksCleanupInsteadOfAssumingIdle() async throws {
        let f = try Fixture()
        let engine = try Engine(directory: f.state, home: f.home.path, activity: { .init(paths: []) },
                                agents: { .init(failures: ["Couldn't inspect session metadata"]) })
        try await engine.save(f.preferences())
        let inventory = try await engine.scan()
        XCTAssertFalse(try XCTUnwrap(inventory.artifacts.first).eligible)
    }
    func testSharedUnknownOwnerSuppressesRecommendationAndPathsDoNotPrefixMatch() {
        let context = AgentContext(sessions: [
            .init(path: "/trees/one", provider: "T3", state: .finished, finishedAt: .distantFuture),
            .init(path: "/trees/one/package", provider: "Codex", state: .unknown),
            .init(path: "/trees/one-more", provider: "Claude Code", state: .active)
        ])
        XCTAssertFalse(context.completion("/trees/one", since: .distantPast))
        XCTAssertNil(context.protection("/trees/one"))
        XCTAssertNotNil(context.protection("/trees/one-more"))
    }

    func testInaccessibleStoreIsNotMistakenForAnAbsentIntegration() throws {
        let f = try RepositoryFixture(), directory = f.home.appendingPathComponent(".t3")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }
        XCTAssertFalse(AgentContextReader(home: f.home.path).capture().failures.isEmpty)
    }

    func testNewUnknownOwnerWithSameSummaryInvalidatesReview() async throws {
        let f = try RepositoryFixture(), tree = try f.worktree("done")
        let original = AgentContext.Session(path: tree.path, provider: "Codex", state: .unknown, id: "first")
        let context = Locked(AgentContext(sessions: [original]))
        let engine = try Engine(directory: f.state, home: f.home.path, activity: { .init(paths: []) },
                                pullRequests: .init(provider: { _ in [] }), agents: { context.with { $0 } })
        _ = try await f.survey(engine)
        let plan = try await engine.planWorktreeRemoval(tops: [tree.path], approvingIgnored: [tree.path])
        context.with { $0.sessions.append(.init(path: tree.path, provider: "Codex", state: .unknown, id: "second")) }
        let entries = try await engine.removeWorktrees(plan)
        XCTAssertEqual(entries.first?.outcome, "Skipped")
        XCTAssertEqual(entries.first?.detail, "Its agent context changed since review.")
        XCTAssertTrue(f.exists(tree))
    }
    func testBrokenT3LineageDoesNotBecomeMissingEvidence() throws {
        let f = try RepositoryFixture()
        try t3(f, records: [["id": "child", "lineage": ["parentThreadId": "missing"]]], active: ["child"])
        XCTAssertFalse(AgentContextReader(home: f.home.path).capture().failures.isEmpty)
    }
    func testRevisionIgnoresRecordOrderingButNotOwnership() {
        let a = AgentContext.Session(path: "/tree", provider: "T3", state: .unknown, id: "a")
        let b = AgentContext.Session(path: "/tree", provider: "T3", state: .unknown, id: "b")
        XCTAssertEqual(AgentContext(sessions: [a,b]).revision("/tree"), AgentContext(sessions: [b,a]).revision("/tree"))
        XCTAssertNotEqual(AgentContext(sessions: [a]).revision("/tree"), AgentContext(sessions: [a,b]).revision("/tree"))
    }

    func testAncestorAgentProtectsOutputDuringScan() async throws {
        let f = try Fixture()
        let context = AgentContext(sessions: [.init(path: f.project.deletingLastPathComponent().path, provider: "T3", state: .active)])
        let engine = try Engine(directory: f.state, home: f.home.path, activity: { .init(paths: []) }, agents: { context })
        try await engine.save(f.preferences())
        let inventory = try await engine.scan()
        let artifact = try XCTUnwrap(inventory.artifacts.first)
        XCTAssertFalse(artifact.eligible)
        XCTAssertTrue(artifact.reasons.contains("Active T3 session"))
    }
    func testAncestorAgentStartingAfterReviewBlocksManualAndAutomaticOutputRemoval() async throws {
        for automatic in [false, true] {
            let f = try Fixture(), context = Locked(AgentContext()), clock = Clock()
            let engine = try Engine(directory: f.state, home: f.home.path, activity: { .init(paths: []) },
                                    clock: { clock.now() }, agents: { context.with { $0 } })
            var preferences = f.preferences()
            preferences.scheduled = true; preferences.roots[0].automatic = true; preferences.keepHours = 1
            try await engine.save(preferences)
            _ = try await engine.scan()
            // Stay below the observation-gap boundary; SQLite date round-trips can shift it by a fraction.
            for _ in 0..<14 { clock.advance(300); _ = try await engine.scan() }
            let plan = try await engine.plan(paths: [f.target.path], automatic: automatic)
            context.with { $0 = .init(sessions: [.init(path: f.project.deletingLastPathComponent().path, provider: "T3", state: .active)]) }
            let entries = try await engine.execute(plan)
            XCTAssertEqual(entries.first?.outcome, "Skipped", "automatic: \(automatic)")
            XCTAssertTrue(FileManager.default.fileExists(atPath: f.target.path))
        }
    }

    func testAgentOverlapDoesNotBroadenOrdinaryProcessProtection() {
        var snapshot = ActivitySnapshot(paths: ["/projects"])
        XCTAssertNil(snapshot.protection(for: "/projects/repo", target: "/projects/repo/target"))
        snapshot.agents = .init(sessions: [.init(path: "/projects", provider: "T3", state: .active)])
        XCTAssertEqual(snapshot.protection(for: "/projects/repo", target: "/projects/repo/target"), "Active T3 session")
        XCTAssertNil(snapshot.protection(for: "/projects-other/repo", target: "/projects-other/repo/target"))
    }

}
