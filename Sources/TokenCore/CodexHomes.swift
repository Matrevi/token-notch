import Darwin
import Foundation

/// 找出本机用到的各个 CODEX_HOME。
///
/// 外部编排器会给每个 codex 进程设一个独立的 CODEX_HOME，日志就不在 `~/.codex/sessions` 里了。
/// 这个变量是每个进程各自的，我们自己的环境里没有，只能从正在运行的 codex 进程的环境里读。
enum CodexHomes {
    /// 正在运行的 codex 进程用的 CODEX_HOME（只看当前用户的进程）。500 个进程、30 个 codex 时约 0.7 毫秒。
    static func running() -> Set<String> {
        var homes: Set<String> = []
        for (pid, name) in processes() where name.hasPrefix("codex") {
            if let h = environment(pid, "CODEX_HOME"), h.hasPrefix("/") { homes.insert(h) }
        }
        return homes
    }

    /// 与 `home` 同一种布局的其他 home：`<父>/*/<同名>`（例如 `agents/<编号>/codex_home`）。
    /// 已经退出的 agent 没有进程可查，靠这个补上它们的日志。
    /// 隐藏目录（`~/.codex` 这类）不展开，免得去翻别人的主目录。
    static func siblings(of home: String) -> [String] {
        let name = (home as NSString).lastPathComponent
        let owner = (home as NSString).deletingLastPathComponent
        let parent = (owner as NSString).deletingLastPathComponent
        guard !name.hasPrefix("."), !parent.isEmpty, parent != "/", parent != "/Users" else { return [] }
        return ((try? FileManager.default.contentsOfDirectory(atPath: parent)) ?? [])
            .map { "\(parent)/\($0)/\(name)" }
    }

    /// 由日志路径反推 home：`<home>/sessions/…/rollout-….jsonl`。
    static func home(ofLog path: String) -> String? {
        for dir in ["/sessions/", "/archived_sessions/"] {
            if let r = path.range(of: dir, options: .backwards) { return String(path[..<r.lowerBound]) }
        }
        return nil
    }

    private static func processes() -> [(pid: pid_t, name: String)] {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_UID, Int32(bitPattern: getuid())]
        var size = 0
        guard sysctl(&mib, 4, nil, &size, nil, 0) == 0, size > 0 else { return [] }
        // 两次调用之间可能有新进程，多留一些
        let stride = MemoryLayout<kinfo_proc>.stride
        var buf = [kinfo_proc](repeating: kinfo_proc(), count: size / stride + 64)
        size = buf.count * stride
        guard sysctl(&mib, 4, &buf, &size, nil, 0) == 0 else { return [] }
        return buf.prefix(size / stride).map { p in
            var comm = p.kp_proc.p_comm
            let name = withUnsafeBytes(of: &comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            return (p.kp_proc.p_pid, name)
        }
    }

    /// KERN_PROCARGS2：argc、可执行路径、参数、环境变量，以 \0 分隔。
    static func environment(_ pid: pid_t, _ key: String) -> String? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0 else { return nil }
        let data = Data(buf.prefix(size))
        guard let hit = data.range(of: Data("\0\(key)=".utf8)) else { return nil }
        let value = data[hit.upperBound...].prefix { $0 != 0 }
        return value.isEmpty ? nil : String(decoding: value, as: UTF8.self)
    }
}
