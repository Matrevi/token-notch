import XCTest
@testable import TokenCore

/// 日志目录搬到外置硬盘、原处留软链接的场景。
final class RelocatedLogsTests: XCTestCase {
    var dir: URL!
    let fm = FileManager.default
    var home: String { dir.path + "/home/projects" }
    var disk: String { dir.path + "/disk" }

    override func setUpWithError() throws {
        dir = fm.temporaryDirectory.appendingPathComponent("tn-move-\(UUID().uuidString)")
        try fm.createDirectory(at: dir.appendingPathComponent("home"), withIntermediateDirectories: true)
        dir = URL(fileURLWithPath: Ingestor.canonical(dir.path))
    }

    override func tearDownWithError() throws { try? fm.removeItem(at: dir) }

    func entry(_ id: String) -> String {
        #"{"type":"assistant","timestamp":"2026-11-22T01:00:04Z","requestId":"r\#(id)","cwd":"/p/demo","message":{"id":"\#(id)","model":"claude-sonnet-5-5","usage":{"input_tokens":1,"cache_read_input_tokens":10,"cache_creation_input_tokens":0,"output_tokens":5}}}"# + "\n"
    }

    func append(_ s: String, to path: String) throws {
        if !fm.fileExists(atPath: path) {
            try fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            fm.createFile(atPath: path, contents: nil)
        }
        let fh = try XCTUnwrap(FileHandle(forWritingAtPath: path))
        try fh.seekToEnd()
        try fh.write(contentsOf: Data(s.utf8))
        try fh.close()
    }

    func ingestor() throws -> Ingestor {
        Ingestor(store: try Store(path: dir.path + "/t.db"),
                 sources: [LogSource(agent: .claude, roots: [URL(fileURLWithPath: home)])], runningHomes: { [] })
    }

    func testMovedWhileRunning() throws {
        try append(entry("a") + entry("b"), to: home + "/p/s.jsonl")
        let ing = try ingestor()
        XCTAssertEqual(try ing.scanAll().events, 2)
        XCTAssertEqual(ing.watchPaths, [home])
        XCTAssertFalse(try ing.discoverRoots())

        // 搬到硬盘，原处换成软链接，之后继续写
        try fm.moveItem(atPath: home, toPath: disk)
        try fm.createSymbolicLink(atPath: home, withDestinationPath: disk)
        try append(entry("c"), to: home + "/p/s.jsonl")
        XCTAssertTrue(try ing.discoverRoots(), "监听要跟到新位置")
        XCTAssertEqual(ing.watchPaths, [disk])
        XCTAssertEqual(try ing.scanAll().events, 1, "只读新增的一行，不从头重读")

        // 文件监听报的是真实路径，要对上同一个游标
        try append(entry("d"), to: disk + "/p/s.jsonl")
        XCTAssertEqual(ing.agent(for: disk + "/p/s.jsonl"), .claude)
        XCTAssertEqual(try ing.ingest(paths: [disk + "/p/s.jsonl"]).events, 1)
        XCTAssertEqual(try ing.store.eventCount(), 4)
        XCTAssertEqual(try ing.store.cursorPaths(agent: .claude), [home + "/p/s.jsonl"])

        // 重启后也接着原来的游标
        XCTAssertEqual(try ingestor().scanAll().filesRead, 0)
        // 又搬回来
        try fm.removeItem(atPath: home)
        try fm.moveItem(atPath: disk, toPath: home)
        XCTAssertTrue(try ing.discoverRoots())
        XCTAssertEqual(try ing.scanAll().events, 0)
    }

    func testDiskMountedAfterLaunchAndReplugged() throws {
        try fm.createSymbolicLink(atPath: home, withDestinationPath: disk)
        let ing = try ingestor()                       // 硬盘还没挂上
        XCTAssertEqual(ing.watchPaths, [])
        XCTAssertEqual(try ing.scanAll().events, 0)

        try append(entry("a"), to: disk + "/p/s.jsonl")
        XCTAssertTrue(try ing.discoverRoots())
        XCTAssertEqual(try ing.scanAll().events, 1)

        // 拔掉：不监听、不报错、已有数据还在
        try fm.moveItem(atPath: disk, toPath: disk + ".off")
        XCTAssertTrue(try ing.discoverRoots())
        XCTAssertEqual(ing.watchPaths, [])
        XCTAssertEqual(try ing.scanAll().events, 0)
        XCTAssertEqual(try ing.store.eventCount(), 1)

        // 插回来：接着读
        try fm.moveItem(atPath: disk + ".off", toPath: disk)
        try append(entry("b"), to: disk + "/p/s.jsonl")
        XCTAssertTrue(try ing.discoverRoots())
        XCTAssertEqual(try ing.scanAll().events, 1)
        XCTAssertEqual(try ing.store.eventCount(), 2)
    }

    /// 两个配置路径指向同一处，只读一遍。
    func testSameDirectoryTwiceIsReadOnce() throws {
        try append(entry("a"), to: disk + "/p/s.jsonl")
        try fm.createSymbolicLink(atPath: home, withDestinationPath: disk)
        let ing = Ingestor(store: try Store(path: dir.path + "/t.db"),
                           sources: [LogSource(agent: .claude, roots: [URL(fileURLWithPath: home), URL(fileURLWithPath: disk)])],
                           runningHomes: { [] })
        XCTAssertEqual(try ing.scanAll().filesRead, 1)
        XCTAssertEqual(ing.watchPaths, [disk])
    }

    /// Antigravity 只有 brain 搬走，旁边记项目目录的数据库还在原处。
    func testAntigravityKeepsProjectWhenOnlyBrainMoved() throws {
        let root = dir.path + "/home/antigravity"
        try fm.createDirectory(atPath: root, withIntermediateDirectories: true)
        let db = try SQLiteDB(path: root + "/conversation_summaries.db")
        try db.exec("""
            CREATE TABLE conversation_summaries (conversation_id TEXT, workspace_uris TEXT, parent_conversation_id TEXT);
            INSERT INTO conversation_summaries VALUES ('c1', '["file:///p/demo"]', '');
            """)
        let relative = ".system_generated/logs/transcript_full.jsonl"
        try append(Self.antigravityLine + "\n", to: disk + "/c1/" + relative)
        try fm.createSymbolicLink(atPath: root + "/brain", withDestinationPath: disk)
        let ing = Ingestor(store: try Store(path: dir.path + "/t.db"),
                           sources: [LogSource(agent: .antigravity, roots: [URL(fileURLWithPath: root + "/brain")],
                                               match: .perSession(relative))], runningHomes: { [] })
        XCTAssertEqual(try ing.scanAll().events, 1)
        XCTAssertEqual(try ing.store.db.query("SELECT cwd FROM events").first?[0].text, "/p/demo")
    }

    static let antigravityLine = #"{"step_index":3,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-11-18T04:36:42Z","input_tokens":10,"cache_read_tokens":90,"output_tokens":5}"#
}
