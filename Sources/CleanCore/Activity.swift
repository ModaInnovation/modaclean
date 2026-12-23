import Darwin
import Foundation
import os

/// 当前进程占用的路径，以及 Agent 会话用过的目录。
struct Activity {
    /// 工作目录到进程名：Agent、终端和开发服务器正在这里干活。
    var working: [String: String] = [:]
    /// 已打开的文件到进程名。编辑器会一直开着项目文件夹来监听变化，不代表在干活。
    var open: [String: String] = [:]
    /// 正在运行的应用，例如 Google Chrome.app。
    var runningApps: Set<String> = []

    static func current() -> Activity {
        var activity = Activity()
        var pids = [pid_t](repeating: 0, count: 8192)
        let count = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size)))
        for pid in pids.prefix(max(0, count)) where pid > 0 && pid != getpid() {
            var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
            guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { continue }
            let executable = String(cString: buffer)
            let parts = executable.split(separator: "/")
            let app = parts.first { $0.hasSuffix(".app") }
            if let app { activity.runningApps.insert(String(app)) }
            let name = app.map { String($0.dropLast(4)) } ?? parts.last.map(String.init) ?? "?"

            var directories = proc_vnodepathinfo()
            let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
            if proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &directories, size) == size {
                activity.add(&directories.pvi_cdir.vip_path, name, to: \.working)
            }
            activity.addOpenFiles(pid, name)
        }
        return activity
    }

    /// 正在使用这个文件夹的程序。
    func user(of path: String) -> String? { Self.find(path, in: working) ?? Self.find(path, in: open) }
    /// 正在这个项目里干活的程序。
    func worker(in path: String) -> String? { Self.find(path, in: working) }

    func runningBrowser(_ path: String) -> String? {
        for copy in (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? [] {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: path + "/" + copy)) ?? [] {
                let app = name.hasSuffix(".bundle") ? String(name.dropLast(7)) : name
                if runningApps.contains(app) { return String(app.dropLast(4)) }
            }
        }
        return nil
    }

    /// 清理时逐项检查，短时间内不重复列举全部进程。
    static func recent() -> Activity {
        cache.withLock { cached in
            if let cached, -cached.0.timeIntervalSinceNow < 1 { return cached.1 }
            let activity = current()
            cached = (Date(), activity)
            return activity
        }
    }

    private static let cache = OSAllocatedUnfairLock<(Date, Activity)?>(initialState: nil)

    private static func find(_ path: String, in paths: [String: String]) -> String? {
        let prefix = path + "/"
        return paths.first { $0.key == path || $0.key.hasPrefix(prefix) }?.value
    }

    private mutating func add<T>(_ path: inout T, _ name: String, to list: WritableKeyPath<Activity, [String: String]>) {
        let path = withUnsafeBytes(of: &path) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
        if path.count > 1, self[keyPath: list][path] == nil { self[keyPath: list][path] = name }
    }

    private mutating func addOpenFiles(_ pid: pid_t, _ name: String) {
        let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard bytes > 0 else { return }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(bytes) / stride + 16)
        let filled = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &descriptors, Int32(descriptors.count * stride))
        for descriptor in descriptors.prefix(max(0, Int(filled) / stride)) where descriptor.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
            var info = vnode_fdinfowithpath()
            let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
            if proc_pidfdinfo(pid, descriptor.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, size) == size {
                add(&info.pvip.vip_path, name, to: \.open)
            }
        }
    }
}

enum AgentSessions {
    /// 只取会话记录开头的工作目录，不读取对话内容。
    static func folders(home: String) -> [String: Agent] {
        var files: [(String, Agent)] = []
        let manager = FileManager.default
        let claude = home + "/.claude/projects"
        for project in (try? manager.contentsOfDirectory(atPath: claude)) ?? [] {
            let folder = claude + "/" + project
            if let session = (try? manager.contentsOfDirectory(atPath: folder))?.first(where: { $0.hasSuffix(".jsonl") }) {
                files.append((folder + "/" + session, .claude))
            }
        }
        for root in ["/.codex/sessions", "/.codex/archived_sessions"] {
            guard let sessions = manager.enumerator(atPath: home + root) else { continue }
            for case let path as String in sessions where path.hasSuffix(".jsonl") { files.append((home + root + "/" + path, .codex)) }
        }
        var folders: [String: Agent] = [:]
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: files.count) { index in
            let (path, agent) = files[index]
            guard let handle = FileHandle(forReadingAtPath: path) else { return }
            defer { try? handle.close() }
            guard let head = try? handle.read(upToCount: 1 << 15), let folder = workingDirectory(head) else { return }
            lock.withLock { folders[folder] = agent }
        }
        return folders
    }

    static func workingDirectory(_ head: Data) -> String? {
        guard let start = head.range(of: Data(#""cwd":""#.utf8))?.upperBound, let end = head[start...].firstIndex(of: UInt8(ascii: "\"")) else { return nil }
        // 借 JSON 解析还原转义字符。
        return try? JSONDecoder().decode(String.self, from: Data("\"".utf8) + head[start..<end] + Data("\"".utf8))
    }
}
