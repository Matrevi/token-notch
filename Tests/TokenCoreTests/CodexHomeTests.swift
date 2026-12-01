import XCTest
@testable import TokenCore

final class CodexHomeTests: XCTestCase {
    var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("tn-home-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        dir = URL(fileURLWithPath: Ingestor.canonical(dir.path))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    /// 建一个有一条用量的 home，返回它的路径。
    @discardableResult
    func makeHome(_ relative: String, session: String) throws -> String {
        let home = dir.appendingPathComponent(relative)
        let day = home.appendingPathComponent("sessions/2026/11/30")
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        let log = """
        {"type":"session_meta","timestamp":"2026-11-30T01:00:00Z","payload":{"id":"\(session)","cwd":"/workspace"}}
        {"type":"event_msg","timestamp":"2026-11-30T01:00:03Z","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":100,"cached_input_tokens":0,"output_tokens":50}}}}

        """
        try log.write(to: day.appendingPathComponent("rollout-2026-11-30T01-00-00-\(session).jsonl"), atomically: true, encoding: .utf8)
        return home.path
    }

    func source() -> LogSource {
        LogSource(agent: .codex, roots: [dir.appendingPathComponent("main/.codex/sessions")], discoversHomes: true)
    }

    func testDiscoversRunningHomesAndSiblings() throws {
        try makeHome("main/.codex", session: "main")
        let a = try makeHome("agents/cod-a/codex_home", session: "a")
        try makeHome("agents/cod-b/codex_home", session: "b")      // 已退出，没有进程
        try makeHome("other/.codex", session: "other")             // 隐藏目录不展开相邻目录
        let path = dir.appendingPathComponent("t.db").path
        let store = try Store(path: path)
        let main = dir.appendingPathComponent("main/.codex").path
        let ing = Ingestor(store: store, sources: [source()], runningHomes: { [a, main] })
        XCTAssertTrue(try ing.discoverRoots())
        try ing.scanAll()
        let sessions = { try store.db.query("SELECT session FROM events ORDER BY 1").map { $0[0].text } }
        XCTAssertEqual(try sessions(), ["a", "b", "main"])
        XCTAssertFalse(try ing.discoverRoots())                    // 没有新增

        // 后来出现的 agent
        try makeHome("agents/cod-c/codex_home", session: "c")
        XCTAssertTrue(try ing.discoverRoots())
        try ing.scanAll()
        XCTAssertEqual(try sessions(), ["a", "b", "c", "main"])

        // 重启后进程都不在了：从库里的路径恢复
        let again = Ingestor(store: try Store(path: path), sources: [source()], runningHomes: { [] })
        XCTAssertTrue(try again.discoverRoots())
        XCTAssertEqual(again.agent(for: a + "/sessions/x.jsonl"), .codex)
    }

    func testHomeWithoutSessionsIsPickedUpLater() throws {
        let home = dir.appendingPathComponent("solo/home")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let ing = Ingestor(store: try Store(path: dir.appendingPathComponent("t.db").path), sources: [source()],
                           runningHomes: { [home.path] })
        XCTAssertFalse(try ing.discoverRoots())
        try makeHome("solo/home", session: "s")
        XCTAssertTrue(try ing.discoverRoots())
    }

    func testReadsEnvironmentOfRunningProcess() throws {
        XCTAssertNil(CodexHomes.environment(-1, "CODEX_HOME"))
        XCTAssertEqual(CodexHomes.environment(getpid(), "HOME"), ProcessInfo.processInfo.environment["HOME"])
    }

    /// 耗时从请求发出算到响应收完，不含后面的工具执行，也不含两个回合之间的空闲。
    func testGenTimeExcludesToolsAndIdle() {
        var p = CodexParser()
        func feed(_ s: String) -> UsageEvent? { p.consume(line: Data(s.utf8), path: "/r.jsonl") }
        func usage(_ ts: String, _ out: Int) -> UsageEvent? {
            feed(#"{"type":"event_msg","timestamp":"2026-11-30T01:\#(ts)Z","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":\#(out * 10),"cached_input_tokens":0,"output_tokens":\#(out)}}}}"#)
        }
        func end(_ ts: String) { _ = feed(#"{"type":"token_usage_record","timestamp":"2026-11-30T01:\#(ts)Z","payload":{}}"#) }
        func user(_ ts: String) { _ = feed(#"{"type":"event_msg","timestamp":"2026-11-30T01:\#(ts)Z","payload":{"type":"item_completed","item":{"type":"UserMessage"}}}"#) }
        func started(_ ts: String) { _ = feed(#"{"type":"event_msg","timestamp":"2026-11-30T01:\#(ts)Z","payload":{"type":"task_started"}}"#) }

        started("00:00"); user("00:01")
        end("00:05")
        XCTAssertEqual(usage("00:40", 100)?.genMs, 4000)     // 后 35 秒是工具
        end("00:46")
        XCTAssertEqual(usage("00:46", 200)?.genMs, 6000)     // 从上一次 token_count 起
        XCTAssertNil(usage("00:48", 200))                    // 累计值没变：请求从这里才发出
        end("00:51")
        XCTAssertEqual(usage("00:52", 250)?.genMs, 3000)
        end("00:55")                                         // 被打断，没有 token_count
        started("05:00"); user("05:00")                      // 空闲几分钟后的新回合
        XCTAssertEqual(usage("05:03", 300)?.genMs, 3000)     // 没有 record，退回 token_count
    }

    /// 升级到 v6：日志还在的会话清掉旧的偏大耗时、重读重算；日志没了的保留。
    func testMigrationRecomputesGenTime() throws {
        let sid = "01a22e2b-229c-7aa2-a12a-93f84a345d9a"
        let home = try makeHome("main/.codex", session: sid)
        let path = dir.appendingPathComponent("t.db").path
        do {
            let store = try Store(path: path)
            let log = home + "/sessions/2026/11/30/rollout-2026-11-30T01-00-00-\(sid).jsonl"
            try store.save(.init(path: log, agent: .codex, offset: 1, fingerprint: 0, mtime: 0, state: nil))
            try store.upsert([sid, "gone"].map {
                UsageEvent(key: "codex:\($0):100:50", agent: .codex, ts: 1, model: "m", cwd: "", session: $0,
                           input: 100, cacheRead: 0, cacheWrite: 0, output: 50, genMs: 99_000)
            })
            try store.db.exec("PRAGMA user_version = 5;")
        }
        let store = try Store(path: path)
        let rows = try store.db.query("SELECT session, COALESCE(gen_ms, 0) FROM events ORDER BY 1")
        XCTAssertEqual(rows.map { $0[1].int }, [0, 99_000])
        XCTAssertTrue(try store.cursorPaths(agent: .codex).isEmpty)
    }
}
