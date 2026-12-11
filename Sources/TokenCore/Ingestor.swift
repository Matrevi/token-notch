import Foundation

/// 日志目录下哪些文件算日志。
public enum FileMatch: Sendable {
    case jsonl                  // 任意 *.jsonl
    case codexRollout           // *.jsonl，以及 Codex 压缩归档后的 *.jsonl.zst
    case named(String)          // 固定文件名（目录里还有别的 jsonl）
    case dshSession             // session.v<N>.jsonl[.zstd]
    /// 每个会话一个目录，日志在目录里的固定位置：`<根>/<会话>/<相对路径>`。
    /// 找文件时只列根目录的下一层，不往会话目录里钻（Antigravity 的会话目录里有几万个草稿文件）。
    case perSession(String)

    public func accepts(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent
        switch self {
        case .jsonl: return name.hasSuffix(".jsonl")
        case .codexRollout: return name.hasSuffix(".jsonl") || name.hasSuffix(".jsonl.zst")
        case .named(let n): return name == n
        case .perSession(let relative): return path.hasSuffix("/" + relative)
        case .dshSession:
            return name.hasPrefix("session.v") && (name.hasSuffix(".jsonl") || name.hasSuffix(".jsonl.zstd"))
        }
    }
}

/// 一类 agent 的日志位置。
public struct LogSource: Sendable {
    public var agent: Agent
    public var roots: [URL]
    public var match: FileMatch
    /// 还要找其他 CODEX_HOME 的日志目录，找到就加进 `roots`（见 Ingestor.discoverRoots）
    public var discoversHomes = false
    /// 含一层 `*` 的目录模式，例如别的应用给每个实例单独建的数据目录。
    /// 展开后存在的目录加进 `roots`，和 CODEX_HOME 一起定期重新找。
    public var rootPatterns: [String] = []

    public init(agent: Agent, roots: [URL], match: FileMatch = .jsonl, discoversHomes: Bool = false,
                rootPatterns: [String] = []) {
        self.agent = agent
        self.roots = roots
        self.match = match
        self.discoversHomes = discoversHomes
        self.rootPatterns = rootPatterns
    }

    /// 展开 `rootPatterns`：`<父目录>/*/<相对路径>`，只列父目录的下一层，返回存在的那些。
    static func expand(_ pattern: String) -> [String] {
        guard let star = pattern.range(of: "/*/") else { return [] }
        let parent = String(pattern[..<star.lowerBound])
        let rest = String(pattern[star.upperBound...])
        return ((try? FileManager.default.contentsOfDirectory(atPath: parent)) ?? [])
            .filter { !$0.hasPrefix(".") }
            .map { parent + "/" + $0 + "/" + rest }
            .filter { FileManager.default.fileExists(atPath: $0) }
            .sorted()
    }

    public static var defaults: [LogSource] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let env = ProcessInfo.processInfo.environment
        let dsh = env["DSH_HOME"].map { URL(fileURLWithPath: $0) } ?? home.appendingPathComponent(".dsh")
        let pi = env["PI_CODING_AGENT_DIR"].map { URL(fileURLWithPath: $0) } ?? home.appendingPathComponent(".pi/agent")
        let support = home.appendingPathComponent("Library/Application Support").path
        return [
            LogSource(agent: .claude, roots: [home.appendingPathComponent(".claude/projects")]),
            LogSource(agent: .codex, roots: [home.appendingPathComponent(".codex/sessions"),
                                             home.appendingPathComponent(".codex/archived_sessions")],
                      match: .codexRollout, discoversHomes: true),
            // IDE 写 antigravity/，CLI 写 antigravity-cli/，布局相同
            LogSource(agent: .antigravity, roots: [home.appendingPathComponent(".gemini/antigravity/brain"),
                                                   home.appendingPathComponent(".gemini/antigravity-cli/brain")],
                      match: .perSession(".system_generated/logs/transcript_full.jsonl"),
                      // Orca 给它启动的每个 agy 单独一个数据目录，布局和 ~/.gemini/antigravity-cli 相同
                      rootPatterns: [support + "/orca/agy-sessions/*/brain"]),
            LogSource(agent: .grok, roots: [home.appendingPathComponent(".grok/sessions"),
                                            home.appendingPathComponent(".grok/archived_sessions")],
                      match: .named("updates.jsonl")),
            LogSource(agent: .deepseek, roots: [dsh.appendingPathComponent("sessions")], match: .dshSession),
            // Linger 给内置的 pi 单独一个数据目录
            LogSource(agent: .pi, roots: [pi.appendingPathComponent("sessions")],
                      rootPatterns: [support + "/Linger/computer/state/runtime-homes/pi/*/sessions"]),
        ]
    }
}

public struct IngestResult: Sendable {
    public var filesRead = 0
    public var events = 0
    public var edits = 0
    public var images = 0
    public var touchedAgents: Set<Agent> = []

    mutating func add(_ n: (events: Int, edits: Int, images: Int), agent: Agent) {
        filesRead += 1
        events += n.events
        edits += n.edits
        images += n.images
        if n.events + n.edits + n.images > 0 { touchedAgents.insert(agent) }
    }
}

/// 把日志增量导入 Store。
///
/// 每个文件记一个字节游标：只读游标之后、以换行结尾的完整行。文件变短或游标前
/// 64 字节的指纹对不上（被重写），就从头重读；事件按键去重，所以重读不会重复计数。
public final class Ingestor: @unchecked Sendable {
    let store: Store
    public private(set) var sources: [LogSource]
    /// 已知的 CODEX_HOME（解析过符号链接）；nil 表示还没从库里恢复
    private var codexHomes: Set<String>?
    private let runningHomes: () -> Set<String>
    /// 近期写过的日志和上次读到它时的大小、修改时间（见 changedRecentFiles）
    private var recent: [String: (size: Int64, mtime: Double)] = [:]
    /// 这么久没写过的日志不再盯着；之后又写了，由每分钟的全量扫描重新发现
    static let recentAge: TimeInterval = 1800

    public convenience init(store: Store, sources: [LogSource] = LogSource.defaults) {
        self.init(store: store, sources: sources, runningHomes: CodexHomes.running)
    }

    init(store: Store, sources: [LogSource], runningHomes: @escaping () -> Set<String>) {
        self.store = store
        self.runningHomes = runningHomes
        // 统一成解析过符号链接的路径：目录遍历、FSEvents 和调用方给的路径才能对上同一个游标。
        self.sources = sources.map {
            var s = $0
            s.roots = $0.roots.map { URL(fileURLWithPath: Self.canonical($0.path)) }
            return s
        }
    }

    /// 找一遍 CODEX_HOME，把新出现的日志目录加进来源。返回是否有新增。
    ///
    /// 三个来头：正在运行的 codex 进程；库里已导入日志的路径（进程退出、应用重启后也还记得）；
    /// 与它们布局相同的相邻目录（已退出、从没赶上扫描的 agent）。
    @discardableResult
    public func discoverRoots() throws -> Bool {
        var added = false
        for i in sources.indices {
            var existing = Set(sources[i].roots.map(\.path))
            for dir in sources[i].rootPatterns.flatMap(LogSource.expand) {
                let root = Self.canonical(dir)
                guard existing.insert(root).inserted else { continue }
                sources[i].roots.append(URL(fileURLWithPath: root))
                added = true
            }
        }
        return try discoverCodexHomes() || added
    }

    private func discoverCodexHomes() throws -> Bool {
        guard let i = sources.firstIndex(where: \.discoversHomes) else { return false }
        var homes: Set<String>
        if let known = codexHomes {
            homes = known
        } else {
            homes = Set(try store.cursorPaths(agent: .codex).compactMap(CodexHomes.home(ofLog:)))
        }
        homes.formUnion(runningHomes().map(Self.canonical))
        // 同一组相邻目录只列一次
        var listed: Set<String> = []
        for h in homes {
            let owner = (h as NSString).deletingLastPathComponent
            let group = (owner as NSString).deletingLastPathComponent + "/*/" + (h as NSString).lastPathComponent
            if listed.insert(group).inserted { homes.formUnion(CodexHomes.siblings(of: h)) }
        }
        var existing = Set(sources[i].roots.map(\.path))
        var kept: Set<String> = []
        var added = false
        for h in homes {
            for dir in ["sessions", "archived_sessions"] {
                let path = h + "/" + dir
                // 日志目录要等第一个会话才建；还没有的下次再看
                if existing.contains(path) { kept.insert(h); continue }
                guard FileManager.default.fileExists(atPath: path) else { continue }
                kept.insert(h)
                let root = Self.canonical(path)
                guard existing.insert(root).inserted else { continue }
                sources[i].roots.append(URL(fileURLWithPath: root))
                added = true
            }
        }
        codexHomes = kept
        return added
    }

    /// realpath：/var → /private/var。（URL.resolvingSymlinksInPath 反而会去掉 /private。）
    /// 文件不存在时原样返回。
    static func canonical(_ path: String) -> String {
        guard let r = realpath(path, nil) else { return path }
        defer { free(r) }
        return String(cString: r)
    }

    /// 扫描所有来源，只读有变化的文件。首次运行即全量回填。
    /// `afterSource`：每扫完一类 agent 回调一次（首次回填时让界面先显示已导入的部分）。
    @discardableResult
    public func scanAll(afterSource: ((Agent) -> Void)? = nil) throws -> IngestResult {
        let cursors = try store.cursorIndex()
        var result = IngestResult()
        for source in sources {
            for path in Self.files(under: source.roots, match: source.match) {
                guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                      let size = (attrs[.size] as? NSNumber)?.int64Value else { continue }
                let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
                if let c = cursors[path], c.offset == size, c.mtime == mtime {
                    track(path, size: size, mtime: mtime)   // 重启前刚读完的，接着盯
                    continue
                }
                // JSON 解析产生的临时对象要等池子清空才释放，不包一层的话首次回填会攒到上 GB
                result.add(try autoreleasepool { try ingestFile(path, agent: source.agent) }, agent: source.agent)
            }
            afterSource?(source.agent)
        }
        return result
    }

    /// 只处理给定路径（文件监听回调用）。不属于任何来源的路径忽略。
    @discardableResult
    public func ingest(paths: [String]) throws -> IngestResult {
        var result = IngestResult()
        for path in Set(paths.map(Self.canonical)) {
            guard let source = source(for: path), source.match.accepts(path),
                  FileManager.default.fileExists(atPath: path) else { continue }
            let agent = source.agent
            result.add(try autoreleasepool { try ingestFile(path, agent: agent) }, agent: agent)
        }
        return result
    }

    /// 近期写过的日志里，上次读过之后又变了的。
    ///
    /// FSEvents 只在文件创建和关闭时上报。Codex 整个会话都开着日志文件，中途的写入一次都不报，
    /// 只能自己看大小。只对近期写过的文件各 stat 一次，开销可以忽略。
    public func changedRecentFiles(now: Date = Date()) -> [String] {
        var changed: [String] = []
        for (path, last) in recent {
            var st = stat()
            guard stat(path, &st) == 0 else { recent[path] = nil; continue }
            if Int64(st.st_size) != last.size {
                changed.append(path)
            } else if now.timeIntervalSince1970 - last.mtime > Self.recentAge {
                recent[path] = nil
            }
        }
        return changed
    }

    private func track(_ path: String, size: Int64, mtime: Double) {
        recent[path] = Date().timeIntervalSince1970 - mtime < Self.recentAge ? (size, mtime) : nil
    }

    public func agent(for path: String) -> Agent? {
        source(for: path)?.agent
    }

    func source(for path: String) -> LogSource? {
        let path = Self.canonical(path)
        return sources.first { s in s.roots.contains(where: { path.hasPrefix($0.path + "/") }) }
    }

    static func files(under roots: [URL], match: FileMatch) -> [String] {
        var out: [String] = []
        for root in roots {
            if case .perSession(let relative) = match {
                for session in (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [] {
                    let path = root.path + "/" + session + "/" + relative
                    if FileManager.default.fileExists(atPath: path) { out.append(path) }
                }
                continue
            }
            guard let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { continue }
            for case let url as URL in e where match.accepts(url.path) {
                out.append(url.path)
            }
        }
        return out
    }

    func ingestFile(_ path: String, agent: Agent) throws -> (events: Int, edits: Int, images: Int) {
        switch agent {
        case .claude: return try ingest(path, agent: agent, parser: ClaudeParser.self)
        case .codex: return try ingest(path, agent: agent, parser: CodexParser.self)
        case .antigravity: return try ingest(path, agent: agent, parser: AntigravityParser.self)
        case .grok: return try ingest(path, agent: agent, parser: GrokParser.self)
        case .deepseek: return try ingest(path, agent: agent, parser: DeepSeekParser.self)
        case .pi: return try ingest(path, agent: agent, parser: PiParser.self)
        }
    }

    private func ingest<P: LogParser>(_ path: String, agent: Agent, parser: P.Type) throws -> (events: Int, edits: Int, images: Int) {
        guard let fh = FileHandle(forReadingAtPath: path) else { return (0, 0, 0) }
        defer { try? fh.close() }
        let size = Int64(try fh.seekToEnd())
        let mtime = ((try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date)?
            .timeIntervalSince1970 ?? 0
        track(path, size: size, mtime: mtime)

        var offset: Int64 = 0
        var p = P()
        let saved = try store.cursor(for: path)
        if let c = saved, c.offset <= size,
           c.offset == 0 || Self.fingerprint(fh, end: c.offset) == c.fingerprint {
            offset = c.offset
            // 没有新内容、游标也没变：什么都不用做（文件监听对同一次写入常常连报几次）
            if offset == size, c.mtime == mtime { return (0, 0, 0) }
            if let s = c.state, let decoded = try? JSONDecoder().decode(P.self, from: s) { p = decoded }
        }
        if offset == size {
            try store.save(.init(path: path, agent: agent, offset: offset,
                                 fingerprint: Self.fingerprint(fh, end: offset), mtime: mtime,
                                 state: try? Self.stateEncoder.encode(p)))
            return (0, 0, 0)
        }

        var data: Data
        var compressedConsumed: Int?
        if path.hasSuffix(".zst") {
            // Codex 会话结束后整份压缩成 .zst，之后不再改动：让 zstd 直接读文件解压，不把压缩数据读进内存
            // （最大的有两百多 MB）。还没写完的解压会失败，下次再读。
            guard offset == 0, let plain = Zstd.decompress(file: path) else { return (0, 0, 0) }
            compressedConsumed = Int(size)
            data = plain
        } else {
            try fh.seek(toOffset: UInt64(offset))
            data = try fh.readToEnd() ?? Data()
        }
        // DeepSeek Harness 的日志是逐帧追加的 zstd：只取完整帧解压；游标按压缩字节前进
        if path.hasSuffix(".zstd") {
            guard let n = Zstd.completeFramesLength(data), n > 0,
                  let plain = Zstd.decompress(data.prefix(n)) else { return (0, 0, 0) }
            compressedConsumed = n
            data = plain
        }
        // 用 memchr 找行边界（Data.firstIndex 逐字节走泛型路径，几 GB 日志上慢一个量级）。
        var lines: [Range<Int>] = []
        var consumed = 0
        data.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
            guard let base = buf.baseAddress else { return }
            var pos = 0
            while pos < buf.count, let nl = memchr(base + pos, 0x0A, buf.count - pos) {
                let end = base.distance(to: UnsafeRawPointer(nl))
                if end > pos { lines.append(pos..<end) }
                pos = end + 1
            }
            consumed = pos
        }
        guard consumed > 0 else { return (0, 0, 0) }   // 只有半行，等写完

        var out = ParseOutput()
        let base = data.startIndex
        for r in lines {
            p.consume(line: data[(base + r.lowerBound)..<(base + r.upperBound)], path: path, into: &out)
        }
        P.enrich(&out, path: path)
        let newOffset = offset + Int64(compressedConsumed ?? consumed)
        let cursor = Store.Cursor(path: path, agent: agent, offset: newOffset,
                                  fingerprint: Self.fingerprint(fh, end: newOffset), mtime: mtime,
                                  state: try? Self.stateEncoder.encode(p))
        try store.db.transaction {
            try store.upsert(out.events)
            try store.upsert(edits: out.edits)
            try store.upsert(images: out.images)
            try store.save(cursor)
        }
        return (out.events.count, out.edits.count, out.images.count)
    }

    /// 解析器状态按固定的键序编码：状态没变时编出来的字节也一模一样，SQLite 覆盖写同样内容的页不会进 WAL。
    /// （字典默认的键序每次运行都不同，Antigravity 那份一百多 KB 的状态会每次整份重写。）
    static let stateEncoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = .sortedKeys
        return e
    }()

    /// 游标前最多 64 字节的 FNV-1a 指纹。
    static func fingerprint(_ fh: FileHandle, end: Int64) -> UInt64 {
        let n = min(64, end)
        guard n > 0, (try? fh.seek(toOffset: UInt64(end - n))) != nil,
              let d = try? fh.read(upToCount: Int(n)) else { return 0 }
        var h: UInt64 = 0xcbf29ce484222325
        for b in d {
            h ^= UInt64(b)
            h = h &* 0x100000001b3
        }
        return h
    }
}
