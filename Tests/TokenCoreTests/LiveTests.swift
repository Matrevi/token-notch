import XCTest
@testable import TokenCore

final class LiveTests: XCTestCase {
    var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("tn-live-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        dir = URL(fileURLWithPath: Ingestor.canonical(dir.path))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    /// 总是此刻的一条累计用量。
    func line(output: Int) -> Data {
        let ts = ISO8601DateFormatter().string(from: Date())
        return Data("""
        {"type":"event_msg","timestamp":"\(ts)","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":100,"cached_input_tokens":0,"output_tokens":\(output)}}}}

        """.utf8)
    }

    /// Codex 整个会话都不关日志，FSEvents 不报中途的写入，也要在几秒内进库。
    func testWritesToFileKeptOpen() throws {
        let log = dir.appendingPathComponent("rollout.jsonl")
        try line(output: 10).write(to: log)
        let store = try Store(path: dir.appendingPathComponent("t.db").path)
        let service = TokenService(store: store, sources: [LogSource(agent: .codex, roots: [dir])])
        let first = expectation(description: "启动时的用量")
        let second = expectation(description: "没关文件时写入的用量")
        first.assertForOverFulfill = false
        second.assertForOverFulfill = false
        service.onSnapshot = { s in
            let today = s.live[.codex]?.today ?? 0
            if today == 110 { first.fulfill() }
            if today == 150 { second.fulfill() }
        }
        service.start()
        defer { service.stop() }
        wait(for: [first], timeout: 10)

        let fh = try FileHandle(forWritingTo: log)
        defer { try? fh.close() }
        try fh.seekToEnd()
        try fh.write(contentsOf: line(output: 50))
        wait(for: [second], timeout: 8)
    }

    func testChangedRecentFiles() throws {
        let fresh = dir.appendingPathComponent("fresh.jsonl")
        let old = dir.appendingPathComponent("old.jsonl")
        for f in [fresh, old] { try line(output: 10).write(to: f) }
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-7200)], ofItemAtPath: old.path)
        let ingestor = Ingestor(store: try Store(path: dir.appendingPathComponent("t.db").path),
                                sources: [LogSource(agent: .codex, roots: [dir])])
        try ingestor.scanAll()
        XCTAssertEqual(ingestor.changedRecentFiles(), [])

        for f in [fresh, old] {
            let fh = try FileHandle(forWritingTo: f)
            try fh.seekToEnd()
            try fh.write(contentsOf: line(output: 50))
            try fh.close()
        }
        XCTAssertEqual(ingestor.changedRecentFiles(), [fresh.path], "很久没写的文件交给全量扫描")
        try ingestor.ingest(paths: [fresh.path])
        XCTAssertEqual(ingestor.changedRecentFiles(), [], "读过就不再报")

        // 重启后：内容没变、不用重读的日志也要接着盯
        let restarted = Ingestor(store: ingestor.store, sources: ingestor.sources)
        try restarted.scanAll()
        let fh = try FileHandle(forWritingTo: fresh)
        try fh.seekToEnd()
        try fh.write(contentsOf: line(output: 80))
        try fh.close()
        XCTAssertEqual(restarted.changedRecentFiles(), [fresh.path])

        // 改写后修改时间是旧的：读过一次就不再反复报
        try line(output: 5).write(to: fresh)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-7200)], ofItemAtPath: fresh.path)
        try restarted.ingest(paths: [fresh.path])
        XCTAssertEqual(restarted.changedRecentFiles(), [])

        try FileManager.default.removeItem(at: fresh)
        XCTAssertEqual(ingestor.changedRecentFiles(), [])
    }

    func testCodexStaysActiveBetweenResponses() {
        let now = Date()
        func stat(_ a: Agent, _ ago: TimeInterval) -> LiveStat {
            LiveStat(agent: a, today: 0, lastActivity: now.addingTimeInterval(-ago), tokPerSec: nil)
        }
        XCTAssertTrue(stat(.codex, 45).isActive(now: now))
        XCTAssertFalse(stat(.codex, 61).isActive(now: now))
        XCTAssertFalse(stat(.claude, 45).isActive(now: now))
    }
}
