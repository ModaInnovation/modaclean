import AppKit
import Darwin
import Foundation
import os

/// Snapshot of a running GUI/background application for matching caches and logs.
public struct RunningAppInfo: Sendable, Hashable {
    public var name: String
    public var bundleIdentifier: String?
    public var executableName: String?

    public init(name: String, bundleIdentifier: String? = nil, executableName: String? = nil) {
        self.name = name
        self.bundleIdentifier = bundleIdentifier
        self.executableName = executableName
    }
}

/// Active process working directories, open file descriptors, and running apps.
struct Activity {
    /// Working directory -> process name (agents, terminals, dev servers).
    var working: [String: String] = [:]
    /// Open file path -> process name.
    var open: [String: String] = [:]
    /// Running app bundle names, e.g. `Google Chrome.app`.
    var runningApps: Set<String> = []
    /// Running apps with bundle IDs and executable names.
    var runningAppInfos: [RunningAppInfo] = []
    /// Non-`.app` running executable basenames (length >= 3) for exact cache/log matching.
    var runningExecutables: Set<String> = []

    static func current(runningAppsOverride: [RunningAppInfo]? = nil) -> Activity {
        var activity = Activity()
        if let override = runningAppsOverride {
            activity.runningAppInfos = override
            for app in override {
                activity.runningApps.insert(app.name.hasSuffix(".app") ? app.name : app.name + ".app")
            }
        } else {
            let selfPID = getpid()
            for app in NSWorkspace.shared.runningApplications where app.processIdentifier != selfPID {
                let execName = app.executableURL?.lastPathComponent
                let displayName = app.localizedName ?? execName ?? app.bundleIdentifier ?? ""
                if !displayName.isEmpty || app.bundleIdentifier != nil || execName != nil {
                    activity.runningAppInfos.append(
                        RunningAppInfo(name: displayName, bundleIdentifier: app.bundleIdentifier, executableName: execName)
                    )
                }
                if let bundleName = app.bundleURL?.lastPathComponent, bundleName.hasSuffix(".app") {
                    activity.runningApps.insert(bundleName)
                }
            }
        }

        var pids = [pid_t](repeating: 0, count: 8192)
        let count = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size)))
        for pid in pids.prefix(max(0, count)) where pid > 0 && pid != getpid() {
            var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
            guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { continue }
            let executable = String(cString: buffer)
            let parts = executable.split(separator: "/")
            if runningAppsOverride == nil {
                if let app = Self.runningAppBundle(executable: executable) {
                    activity.runningApps.insert(app)
                } else if let exec = parts.last, exec.count >= 3 {
                    activity.runningExecutables.insert(String(exec))
                }
            }
            // Background git/fsmonitor/toolchain processes keep repo cwd/fds without a user sitting in the folder.
            guard !Self.ignoresOccupancy(executable: executable) else { continue }
            let name = Self.processName(executable: executable)

            var directories = proc_vnodepathinfo()
            let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
            if proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &directories, size) == size {
                activity.add(&directories.pvi_cdir.vip_path, name, to: \.working)
            }
            activity.addOpenFiles(pid, name)
        }
        return activity
    }

    /// Process currently using `path` (CWD or open file descriptor).
    func user(of path: String) -> String? { Self.find(path, in: working) ?? Self.find(path, in: open) }
    /// Process whose CWD is inside `path`.
    func worker(in path: String) -> String? { Self.find(path, in: working) }

    /// Whether the app at `path`, or anything it ships, is running or has files open inside it.
    func isRunning(app path: String, bundleID: String) -> Bool {
        let id = bundleID.lowercased()
        return runningApps.contains((path as NSString).lastPathComponent)
            || runningAppInfos.contains { $0.bundleIdentifier.map { AppMatcher.belongs($0.lowercased(), to: id) } ?? false }
            || user(of: path) != nil
    }

    func runningBrowser(_ path: String) -> String? {
        for copy in (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? [] {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: path + "/" + copy)) ?? [] {
                let app = name.hasSuffix(".bundle") ? String(name.dropLast(7)) : name
                if runningApps.contains(app) { return String(app.dropLast(4)) }
            }
        }
        return nil
    }

    /// Matches a cache/log entry name or open path against currently running applications.
    func runningApp(
        forCacheName name: String,
        path: String,
        browserBundleIDs: [String] = [],
        browserNames: [String] = []
    ) -> String? {
        let lowerBundleIDs = Set(browserBundleIDs.map { $0.lowercased() })
        let lowerBrowserNames = Set(browserNames.map(Self.normalize))

        // 1. Explicit browser bundle ID / name match.
        if !lowerBundleIDs.isEmpty || !lowerBrowserNames.isEmpty {
            for info in runningAppInfos {
                if let bid = info.bundleIdentifier?.lowercased(), lowerBundleIDs.contains(bid) {
                    return info.name.isEmpty ? bid : info.name
                }
                if !info.name.isEmpty, lowerBrowserNames.contains(Self.normalize(info.name)) {
                    return info.name
                }
                if let exec = info.executableName, lowerBrowserNames.contains(Self.normalize(exec)) {
                    return info.name.isEmpty ? exec : info.name
                }
            }
            for app in runningApps {
                let stripped = app.hasSuffix(".app") ? String(app.dropLast(4)) : app
                if lowerBrowserNames.contains(Self.normalize(stripped)) {
                    return stripped
                }
            }
        }

        // 2. Bundle ID match (exact, helper suffix stripped, or dotted prefix).
        var cleaned = name
        let helperSuffixes = [".shipit", "-updater", ".helper", "-helper", ".cache", "-cache", "_cache"]
        for _ in 0..<2 {
            let lower = cleaned.lowercased()
            if let suffix = helperSuffixes.first(where: { lower.hasSuffix($0) }) {
                cleaned = String(cleaned.dropLast(suffix.count))
            } else {
                break
            }
        }
        let lowerCleaned = cleaned.lowercased()
        for info in runningAppInfos {
            guard let bid = info.bundleIdentifier?.lowercased(), !bid.isEmpty else { continue }
            if lowerCleaned == bid
                || lowerCleaned.hasPrefix(bid + ".")
                || (lowerCleaned.contains(".") && bid.hasPrefix(lowerCleaned + ".")) {
                return info.name.isEmpty ? (info.bundleIdentifier ?? cleaned) : info.name
            }
        }

        // 3. Normalized display name or executable match (min length 3 avoids short false positives).
        let normalizedCache = Self.normalize(cleaned)
        if normalizedCache.count >= 3 {
            for info in runningAppInfos {
                let normName = Self.normalize(info.name)
                if normName.count >= 3, normalizedCache == normName {
                    return info.name
                }
                if let exec = info.executableName {
                    let normExec = Self.normalize(exec)
                    if normExec.count >= 3, normalizedCache == normExec {
                        return info.name.isEmpty ? exec : info.name
                    }
                }
            }
            for app in runningApps {
                let stripped = app.hasSuffix(".app") ? String(app.dropLast(4)) : app
                let normApp = Self.normalize(stripped)
                if normApp.count >= 3, normalizedCache == normApp {
                    return stripped
                }
            }
            for exec in runningExecutables where exec.lowercased() == lowerCleaned {
                return exec
            }
        }

        // 4. Open file descriptor or working directory fallback.
        return user(of: path)
    }

    /// Matches running Lark/Feishu client (separating `LarkShell` vs `LarkInternational`) or `darwin-updater`.
    func runningLark(shell: Bool, path: String) -> String? {
        if let proc = user(of: path) { return proc }
        for info in runningAppInfos {
            let bid = info.bundleIdentifier?.lowercased() ?? ""
            let normName = Self.normalize(info.name)
            let normExec = info.executableName.map(Self.normalize) ?? ""
            if bid.contains("darwin-updater") || normName.contains("darwinupdater") || normExec.contains("darwinupdater") {
                return info.name.isEmpty ? (info.executableName ?? "darwin-updater") : info.name
            }
        }
        for exec in runningExecutables where exec.lowercased().contains("darwin-updater") {
            return exec
        }
        let targetBundle = shell ? "com.electron.lark" : "com.larksuite.larkapp"
        let targetNames: Set<String> = shell ? ["feishu", "larkshell"] : ["lark", "larkinternational"]
        for info in runningAppInfos {
            if let bid = info.bundleIdentifier?.lowercased(), bid == targetBundle || bid.hasPrefix(targetBundle + ".") {
                return info.name.isEmpty ? targetBundle : info.name
            }
            if targetNames.contains(Self.normalize(info.name)) {
                return info.name
            }
            if let exec = info.executableName, targetNames.contains(Self.normalize(exec)) {
                return info.name.isEmpty ? exec : info.name
            }
        }
        for app in runningApps {
            let stripped = app.hasSuffix(".app") ? String(app.dropLast(4)) : app
            if targetNames.contains(Self.normalize(stripped)) { return stripped }
        }
        return nil
    }

    /// Matches a running Docker Desktop installer process without blocking on an idle Docker daemon.
    func runningDockerInstaller(path: String) -> String? {
        if let proc = user(of: path) { return proc }
        let names: Set<String> = ["dockerinstaller", "dockerdesktopinstaller", "comdockerinstall"]
        for info in runningAppInfos {
            if let bid = info.bundleIdentifier?.lowercased(),
               bid == "com.docker.install" || bid.hasPrefix("com.docker.install.") {
                return info.name.isEmpty ? "com.docker.install" : info.name
            }
            if names.contains(Self.normalize(info.name)) {
                return info.name
            }
            if let exec = info.executableName, names.contains(Self.normalize(exec)) {
                return info.name.isEmpty ? exec : info.name
            }
        }
        for app in runningApps {
            let stripped = app.hasSuffix(".app") ? String(app.dropLast(4)) : app
            if names.contains(Self.normalize(stripped)) { return stripped }
        }
        let execNames: Set<String> = ["com.docker.install", "docker-install", "dockerinstaller"]
        for exec in runningExecutables where execNames.contains(exec.lowercased()) {
            return exec
        }
        return nil
    }

    private static func normalize(_ raw: String) -> String {
        raw.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    /// Folders inside an `.app` that ship CLI/libexec tools rather than the GUI app itself.
    private static let nestedToolFolders: Set<String> = ["Developer", "Toolchains", "git-core", "libexec"]

    /// Background monitors, compilers, and wrappers that must not block cleanup as "in use".
    private static let backgroundOccupancyExecutables: Set<String> = [
        "fsmonitor--daemon",
        "sourcekitservice",
        "sourcekitd",
        "sourcekit-lsp",
        "swift-build",
        "swift-frontend",
        "swift-driver",
        "time",
        "xcrun",
    ]

    /// GUI bundle a process belongs to. Nested toolchain binaries inside `.app` are not the host app.
    static func runningAppBundle(executable: String) -> String? {
        let parts = executable.split(separator: "/").map(String.init)
        guard let index = parts.firstIndex(where: { $0.hasSuffix(".app") }) else { return nil }
        if parts.suffix(from: index + 1).contains(where: nestedToolFolders.contains) { return nil }
        return parts[index]
    }

    /// Occupancy label: host app for GUI binaries, otherwise the executable basename.
    static func processName(executable: String) -> String {
        let parts = executable.split(separator: "/").map(String.init)
        let basename = parts.last.flatMap { $0.isEmpty ? nil : $0 } ?? "?"
        guard let index = parts.firstIndex(where: { $0.hasSuffix(".app") }) else { return basename }
        if parts.suffix(from: index + 1).contains(where: nestedToolFolders.contains) { return basename }
        return String(parts[index].dropLast(4))
    }

    /// True for non-interactive VCS/toolchain processes that commonly hold a repository cwd or fds.
    static func ignoresOccupancy(executable: String) -> Bool {
        let base = (executable as NSString).lastPathComponent.lowercased()
        if base == "git" || base.hasPrefix("git-") || base == "scalar" { return true }
        if executable.contains("/git-core/") { return true }
        return backgroundOccupancyExecutables.contains(base)
    }

    /// Cached snapshot for rapid per-item pre-clean checks. Bypasses cache when override is supplied.
    static func recent(runningAppsOverride: [RunningAppInfo]? = nil) -> Activity {
        if runningAppsOverride != nil { return current(runningAppsOverride: runningAppsOverride) }
        return cache.withLock { cached in
            if let cached, -cached.0.timeIntervalSinceNow < 1 { return cached.1 }
            let activity = current()
            cached = (Date(), activity)
            return activity
        }
    }

    private static let cache = OSAllocatedUnfairLock<(Date, Activity)?>(initialState: nil)

    static func invalidateRecent() {
        cache.withLock { $0 = nil }
    }

    private static func find(_ path: String, in paths: [String: String]) -> String? {
        paths[path]
    }

    private mutating func add<T>(_ path: inout T, _ name: String, to list: WritableKeyPath<Activity, [String: String]>) {
        let path = withUnsafeBytes(of: &path) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
        guard path.count > 1 else { return }
        // Index every ancestor so `user(of:)` / `worker(in:)` stay O(1) instead of scanning every process path.
        var current = path
        while current.count > 1 {
            // The first visit already indexed this path and all its ancestors in this snapshot.
            guard self[keyPath: list][current] == nil else { break }
            self[keyPath: list][current] = name
            let parent = (current as NSString).deletingLastPathComponent
            if parent == current { break }
            current = parent
        }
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
    /// Reads only the working directory from the head of session logs.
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
        return try? JSONDecoder().decode(String.self, from: Data("\"".utf8) + head[start..<end] + Data("\"".utf8))
    }
}
