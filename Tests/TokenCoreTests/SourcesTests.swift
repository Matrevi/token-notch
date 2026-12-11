import XCTest
@testable import TokenCore

final class SourcesTests: XCTestCase {
    var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("tn-src-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        dir = URL(fileURLWithPath: Ingestor.canonical(dir.path))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    func line(_ s: String) -> Data { Data(s.utf8) }

    // MARK: pi

    func testPiUsage() {
        var p = PiParser()
        var out = ParseOutput()
        let path = "/h/.pi/agent/sessions/--Users-me-proj--/2026-12-11T05-03-49-433Z_01a2637c.jsonl"
        for l in [
            #"{"type":"session","version":3,"id":"01a2637c","timestamp":"2026-12-11T05:03:49.433Z","cwd":"/Users/me/proj"}"#,
            #"{"type":"message","id":"u1","timestamp":"2026-12-11T05:04:15.018Z","message":{"role":"user","content":[{"type":"text","text":"hi"}],"timestamp":1796965455016}}"#,
            // 出错的响应用量为 0，不算
            #"{"type":"message","id":"e1","timestamp":"2026-12-11T05:04:16.000Z","message":{"role":"assistant","content":[],"model":"gemini-4-neon","usage":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0,"totalTokens":0},"stopReason":"error","durationMs":900,"timestamp":1796965455100}}"#,
            #"{"type":"message","id":"900d2c7d","timestamp":"2026-12-11T05:04:23.872Z","message":{"role":"assistant","content":[],"model":"gemini-4-hydrogen","provider":"google-ai-ultra","usage":{"input":224,"output":1102,"cacheRead":2000,"cacheWrite":0,"reasoning":728,"totalTokens":3326},"stopReason":"stop","durationMs":8848,"responseId":"","timestamp":1796965455024}}"#,
            #"{"type":"message","id":"b6830f69","timestamp":"2026-12-11T05:05:23.000Z","message":{"role":"assistant","content":[],"model":"gemini-4-neon","usage":{"input":10,"output":5,"cacheRead":0,"cacheWrite":0},"durationMs":1989,"responseId":"0e94a297","timestamp":1796965521000}}"#,
        ] { p.consume(line: line(l), path: path, into: &out) }
        XCTAssertEqual(out.events.count, 2)
        let e = out.events[0]
        XCTAssertEqual(e.key, "pi:01a2637c:900d2c7d")
        XCTAssertEqual(e.agent, .pi)
        XCTAssertEqual(e.model, "gemini-4-hydrogen")
        XCTAssertEqual(e.cwd, "/Users/me/proj")
        XCTAssertEqual(e.input, 224)
        XCTAssertEqual(e.cacheRead, 2000)
        XCTAssertEqual(e.output, 1102)
        XCTAssertEqual(e.total, 3326)
        XCTAssertEqual(e.genMs, 8848)
        XCTAssertEqual(e.ts, Time.parseMs("2026-12-11T05:04:23.872Z"))
        XCTAssertEqual(out.events[1].key, "pi:0e94a297", "有 responseId 时按它去重")
        XCTAssertEqual(PiParser.session(of: path), "01a2637c")
    }

    // MARK: 目录模式

    func testRootPatternsAreDiscovered() throws {
        let fm = FileManager.default
        for d in ["homes/a/sessions", "homes/b", "homes/.hidden/sessions"] {
            try fm.createDirectory(at: dir.appendingPathComponent(d), withIntermediateDirectories: true)
        }
        XCTAssertEqual(LogSource.expand(dir.path + "/homes/*/sessions"), [dir.path + "/homes/a/sessions"])
        XCTAssertEqual(LogSource.expand(dir.path + "/missing/*/sessions"), [])

        let ing = Ingestor(store: try Store(path: dir.appendingPathComponent("t.db").path),
                           sources: [LogSource(agent: .pi, roots: [], rootPatterns: [dir.path + "/homes/*/sessions"])],
                           runningHomes: { [] })
        XCTAssertTrue(try ing.discoverRoots())
        XCTAssertEqual(ing.sources[0].roots.map(\.path), [dir.path + "/homes/a/sessions"])
        XCTAssertFalse(try ing.discoverRoots(), "找过的不再算新增")
        try fm.createDirectory(at: dir.appendingPathComponent("homes/c/sessions"), withIntermediateDirectories: true)
        XCTAssertTrue(try ing.discoverRoots(), "后来新建的实例也找得到")
        XCTAssertEqual(ing.sources[0].roots.count, 2)
    }

    // MARK: Codex 压缩归档

    func testCodexCompressedRollout() throws {
        guard let exe = Zstd.executable else { throw XCTSkip("本机没有 zstd") }
        let day = dir.appendingPathComponent("sessions/2026/11/30")
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        let sid = "01a22e2b-229c-7aa2-a12a-93f84a345d9a"
        let log = """
        {"type":"session_meta","timestamp":"2026-11-30T01:00:00Z","payload":{"id":"\(sid)","cwd":"/p"}}
        {"type":"event_msg","timestamp":"2026-11-30T01:00:03Z","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":100,"cached_input_tokens":0,"output_tokens":50}}}}
        {"type":"event_msg","timestamp":"2026-11-30T01:00:09Z","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":300,"cached_input_tokens":100,"output_tokens":80}}}}

        """
        let plain = day.appendingPathComponent("rollout-2026-11-30T01-00-00-\(sid).jsonl")
        // 先只写了前两行时导入过一次
        try log.split(separator: "\n").prefix(2).joined(separator: "\n").appending("\n").write(to: plain, atomically: true, encoding: .utf8)
        let store = try Store(path: dir.appendingPathComponent("t.db").path)
        let ing = Ingestor(store: store, sources: [LogSource(agent: .codex, roots: [dir.appendingPathComponent("sessions")],
                                                              match: .codexRollout)], runningHomes: { [] })
        XCTAssertEqual(try ing.scanAll().events, 1)

        // 会话结束后 Codex 把完整日志压缩成 .zst，删掉原文件
        try FileManager.default.removeItem(at: plain)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = ["-q", "-o", plain.path + ".zst"]
        let i = Pipe()
        p.standardInput = i
        try p.run()
        try i.fileHandleForWriting.write(contentsOf: Data(log.utf8))
        try i.fileHandleForWriting.close()
        p.waitUntilExit()

        try ing.scanAll()
        XCTAssertEqual(try store.eventCount(), 2, "已经导入的那条不重复计数，没导入过的补上")
        let r = try store.db.query("SELECT SUM(input + cache_read + cache_write + output) FROM events").first
        XCTAssertEqual(r?[0].int, 380)
    }
}
