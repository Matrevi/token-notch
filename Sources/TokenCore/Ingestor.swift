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
///
/// 文件一律用**配置路径**（`~/.claude/projects/…`）记，不用解析软链接后的真实路径：用户可能随时把
/// 日志目录搬到外置硬盘再留个软链接，游标不该因此作废，日志旁边没跟着搬的数据库也得找得到。
/// 真实路径只用来遍历目录和监听（两者都不跟随软链接），由 refreshRoots 定期重新解析。
public final class Ingestor: @unchecked Sendable {
    let store: Store
    /// `roots` 是配置路径，可能是软链接，也可能暂时不存在（硬盘没插上）
    public private(set) var sources: [LogSource]
    /// 配置路径 → 当前解析到的真实目录；不存在的不在里面
    private var resolved: [String: ResolvedRoot] = [:]
    /// 每个来源当前读得到的目录，由 refreshRoots 算好。外部编排器会留下几百个 CODEX_HOME，不能每次现算
    private var active: [Agent: [(logical: String, real: String)]] = [:]
    /// 已确认和别的配置路径指向同一处的写法，不用每轮重新解析；目录有变化时清空
    private var aliases: Set<String> = []

    /// 设备号和 inode 一起记：硬盘拔下再插上，路径没变，但旧的监听已经失效。
    private struct ResolvedRoot: Equatable {
        var path: String
        var device: dev_t
        var inode: ino_t
    }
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
        self.sources = sources
        refreshRoots()
    }

    /// 重新解析各日志目录。返回是否有变化：软链接换了指向、目录出现或消失、硬盘重新挂载。
    @discardableResult
    func refreshRoots() -> Bool {
        var now: [String: ResolvedRoot] = [:]
        for root in sources.flatMap(\.roots) {
            let real = Self.canonical(root.path)
            var st = stat()
            guard stat(real, &st) == 0 else { continue }
            now[root.path] = ResolvedRoot(path: real, device: st.st_dev, inode: st.st_ino)
        }
        guard now != resolved else { return false }
        resolved = now
        aliases = []
        // 两个配置路径指向同一处时只留排在前面的，免得读两遍
        active = Dictionary(uniqueKeysWithValues: sources.map { source in
            var seen: Set<String> = []
            return (source.agent, source.roots.compactMap { root in
                guard let r = now[root.path], seen.insert(r.path).inserted else { return nil }
                return (root.path, r.path)
            })
        })
        return true
    }

    /// 要监听的目录（真实路径：FSEvents 不跟随软链接）。
    public var watchPaths: [String] {
        sources.flatMap { active[$0.agent] ?? [] }.map(\.real)
    }

    /// 找一遍 CODEX_HOME，把新出现的日志目录加进来源，并重新解析已有的。返回监听的目录是否有变化。
    ///
    /// 三个来头：正在运行的 codex 进程；库里已导入日志的路径（进程退出、应用重启后也还记得）；
    /// 与它们布局相同的相邻目录（已退出、从没赶上扫描的 agent）。
    @discardableResult
    public func discoverRoots() throws -> Bool {
        for i in sources.indices {
            var known = knownRoots(sources[i])
            for dir in sources[i].rootPatterns.flatMap(LogSource.expand) where known.insert(Self.canonical(dir)).inserted {
                sources[i].roots.append(URL(fileURLWithPath: dir))
            }
        }
        try discoverCodexHomes()
        return refreshRoots()
    }

    private func knownRoots(_ source: LogSource) -> Set<String> {
        Set(source.roots.map { resolved[$0.path]?.path ?? $0.path })
    }

    private func discoverCodexHomes() throws {
        guard let i = sources.firstIndex(where: \.discoversHomes) else { return }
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
        let configured = Set(sources[i].roots.map(\.path))
        var known = knownRoots(sources[i])
        var kept: Set<String> = []
        // 按固定顺序：同一个目录有两种写法时，每次启动都选中同一个
        for h in homes.sorted() {
            for dir in ["sessions", "archived_sessions"] {
                let path = h + "/" + dir
                // 日志目录要等第一个会话才建；还没有的下次再看
                if configured.contains(path) { kept.insert(h); continue }
                if aliases.contains(path) { kept.insert(h); continue }
                guard FileManager.default.fileExists(atPath: path) else { continue }
                kept.insert(h)
                guard known.insert(Self.canonical(path)).inserted else { aliases.insert(path); continue }
                sources[i].roots.append(URL(fileURLWithPath: path))
            }
        }
        codexHomes = kept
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
            for path in files(of: source) {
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
        for (path, source) in Dictionary(paths.compactMap(locate), uniquingKeysWith: { a, _ in a }) {
            guard source.match.accepts(path), FileManager.default.fileExists(atPath: path) else { continue }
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
        locate(path)?.source.agent
    }

    /// 任意写法的路径（FSEvents 报的是真实路径）→ 配置路径写法，以及它属于哪个来源。
    private func locate(_ path: String) -> (path: String, source: LogSource)? {
        let real = Self.canonical(path)
        for s in sources {
            for r in active[s.agent] ?? [] where real.hasPrefix(r.real + "/") {
                return (r.logical + real.dropFirst(r.real.count), s)
            }
        }
        return nil
    }

    /// 一类 agent 的全部日志，用配置路径表示。
    private func files(of source: LogSource) -> [String] {
        var out: [String] = []
        for root in active[source.agent] ?? [] {
            if case .perSession(let relative) = source.match {
                for session in (try? FileManager.default.contentsOfDirectory(atPath: root.real)) ?? [] {
                    let path = root.logical + "/" + session + "/" + relative
                    if FileManager.default.fileExists(atPath: path) { out.append(path) }
                }
                continue
            }
            // 遍历不跟随软链接，所以从真实目录开始
            guard let e = FileManager.default.enumerator(at: URL(fileURLWithPath: root.real),
                                                         includingPropertiesForKeys: nil) else { continue }
            for case let url as URL in e where source.match.accepts(url.path) {
                out.append(root.logical + url.path.dropFirst(root.real.count))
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
        // 外置硬盘可能读到一半被拔掉：读失败就跳过这个文件，游标不动，下次再读
        guard let end = try? fh.seekToEnd() else { return (0, 0, 0) }
        let size = Int64(end)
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
            guard (try? fh.seek(toOffset: UInt64(offset))) != nil,
                  let read = try? fh.readToEnd() else { return (0, 0, 0) }
            data = read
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
