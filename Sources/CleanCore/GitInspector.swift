import Darwin
import Foundation
import Synchronization

/// Counts `git` subprocesses started by `GitInspector.run` during a scan.
enum GitSpawnMetrics {
    private static let count = Atomic(0)

    static func reset() { count.store(0, ordering: .relaxed) }
    static var snapshot: Int { count.load(ordering: .relaxed) }
    static func noteSpawn() { count.add(1, ordering: .relaxed) }
}

/// Holds an in-flight `git` child after spawn so cancel tests do not race a fast scan.
enum GitTestHooks {
    private static let lock = NSLock()
    private static var holding = false
    private static var spawned = DispatchSemaphore(value: 0)

    static func beginHold() {
        lock.lock()
        holding = true
        spawned = DispatchSemaphore(value: 0)
        lock.unlock()
    }

    static func endHold() {
        lock.lock()
        holding = false
        let waiter = spawned
        lock.unlock()
        waiter.signal()
    }

    static func waitUntilSpawned(timeout: TimeInterval) -> Bool {
        let waiter = lock.withLock { spawned }
        return waiter.wait(timeout: .now() + timeout) == .success
    }

    static func holdIfNeeded(session: GitSession?, process: Process) {
        let shouldHold = lock.withLock { holding }
        guard shouldHold, let session else { return }
        lock.withLock { spawned }.signal()
        while lock.withLock({ holding }), !session.isCancelled {
            Thread.sleep(forTimeInterval: 0.005)
        }
        _ = process
    }
}

/// Per-scan / per-clean tracker for in-flight `git` subprocesses so cancel can terminate them.
final class GitSession: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var processes: [ObjectIdentifier: Process] = [:]

    var isCancelled: Bool { lock.withLock { cancelled } }

    func reset() {
        lock.withLock {
            cancelled = false
            processes.removeAll()
        }
    }

    func cancel() {
        let running: [Process] = lock.withLock {
            cancelled = true
            return Array(processes.values)
        }
        for process in running { Self.stop(process) }
    }

    func attach(_ process: Process) {
        let shouldStop = lock.withLock { () -> Bool in
            processes[ObjectIdentifier(process)] = process
            return cancelled
        }
        if shouldStop { Self.stop(process) }
    }

    func detach(_ process: Process) {
        lock.withLock { processes[ObjectIdentifier(process)] = nil }
    }

    static func stop(_ process: Process) {
        guard process.isRunning else { return }
        process.terminate()
        let pid = process.processIdentifier
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.25) {
            if process.isRunning { kill(pid, SIGKILL) }
        }
    }
}

/// Binds a `GitSession` to the current thread so nested `GitInspector.run` calls can observe cancel.
enum GitSessions {
    private static let key = "modaClean.gitSession"

    static var current: GitSession? {
        Thread.current.threadDictionary[key] as? GitSession
    }

    static func bind<T>(_ session: GitSession, _ body: () throws -> T) rethrows -> T {
        let previous = current
        Thread.current.threadDictionary[key] = session
        defer {
            if let previous {
                Thread.current.threadDictionary[key] = previous
            } else {
                Thread.current.threadDictionary.removeObject(forKey: key)
            }
        }
        return try body()
    }
}

/// 只读检查 Git 仓库。禁用会执行外部程序、写索引或联网的功能。
///
/// 临时目录里可能有来路不明的仓库，而仓库自己的配置能让 Git 执行任意命令。
/// 扫描绝不能成为执行它们的途径。
struct GitInspector {
    let executable: String

    /// 不用 /usr/bin/git：没装命令行工具时，它会弹出安装窗口。
    static let shared: GitInspector? = [
        // 用 xcode-select 选过的那一份，Xcode 不一定叫 Xcode.app。
        (try? FileManager.default.destinationOfSymbolicLink(atPath: "/var/db/xcode_select_link")).map { $0 + "/usr/bin/git" } ?? "",
        "/Library/Developer/CommandLineTools/usr/bin/git",
        "/Applications/Xcode.app/Contents/Developer/usr/bin/git",
        "/opt/homebrew/bin/git",
        "/usr/local/bin/git",
    ].first(where: FileManager.default.isExecutableFile).map(GitInspector.init)

    static let baseConfigArguments = [
        "core.fsmonitor=false",
        "core.hooksPath=/dev/null",
        "core.quotePath=false",
        "log.showSignature=false",
        "gc.auto=0",
    ]

    static func commandArguments(path: String, arguments: [String]) -> [String] {
        ["-C", path] + baseConfigArguments.flatMap { ["-c", $0] } + arguments
    }

    func run(_ path: String, _ arguments: [String], input: Data? = nil, timeout: TimeInterval = 30) -> Data? {
        let session = GitSessions.current
        if session?.isCancelled == true { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = Self.commandArguments(path: path, arguments: arguments)
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        environment["GIT_NO_LAZY_FETCH"] = "1"
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["LC_ALL"] = "C"
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let stdin = input.map { _ in Pipe() }
        process.standardInput = stdin ?? FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        GitSpawnMetrics.noteSpawn()
        session?.attach(process)
        GitTestHooks.holdIfNeeded(session: session, process: process)
        let watchdog = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)
        defer {
            session?.detach(process)
            watchdog.cancel()
            try? stdin?.fileHandleForWriting.close()
            if process.isRunning { GitSession.stop(process) }
            process.waitUntilExit()
            try? output.fileHandleForReading.close()
        }
        if session?.isCancelled == true {
            GitSession.stop(process)
            return nil
        }
        if let input, let stdin {
            DispatchQueue.global().async {
                try? stdin.fileHandleForWriting.write(contentsOf: input)
                try? stdin.fileHandleForWriting.close()
            }
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        watchdog.cancel()
        if session?.isCancelled == true { return nil }
        return process.terminationReason == .exit && process.terminationStatus == 0 ? data : nil
    }

    func lines(_ path: String, _ arguments: [String]) -> [String]? {
        run(path, arguments).map { String(decoding: $0, as: UTF8.self).split(separator: "\n").map(String.init) }
    }

    /// 除了远端，任何引用都算本地的，例如 jj 等工具自己存的。暂存记录另外计数；后台预取的本来就来自远端。
    private static let localRefs = ["--exclude=refs/stash", "--exclude=refs/prefetch/*", "--all", "--not", "--remotes"]

    func hasTrackedFiles(_ directory: String, in repository: String) -> Bool {
        if GitSessions.current?.isCancelled == true { return true }
        guard directory.hasPrefix(repository + "/") else { return true }
        // 磁盘不分大小写，而 Git 分：文件夹改过大小写后，按原样查会查不到。
        guard let output = run(repository, ["ls-files", "-z", "--", ":(top,icase,literal)" + directory.dropFirst(repository.count + 1)]) else { return true }
        return !output.isEmpty
    }

    struct SubtreeStatus {
        var modified = 0
        var untracked = 0
        var tracked = false
        var failed = false
    }

    struct EnclosingSnapshot: Sendable {
        var failed = false
        var trackedFiles: Set<String> = []
        var trackedDirs: Set<String> = []
        var modifiedPaths: [String] = []
        var untrackedFiles: [String] = []
        var untrackedDirs: Set<String> = []

        func subtreeStatus(for path: String, in repository: String) -> SubtreeStatus {
            guard !failed, path.hasPrefix(repository + "/") else {
                return SubtreeStatus(failed: true)
            }
            let rel = String(path.dropFirst(repository.count + 1)).lowercased()
            let isDir = Identity(path)?.isDirectory == true
            let prefix = rel + "/"
            let modified = modifiedPaths.filter { $0 == rel || (isDir && $0.hasPrefix(prefix)) }.count
            var untracked = untrackedFiles.filter { $0 == rel || (isDir && $0.hasPrefix(prefix)) }.count
                + untrackedDirs.filter { $0 == rel || (isDir && $0.hasPrefix(prefix)) }.count
            if untracked == 0 {
                var parent = (rel as NSString).deletingLastPathComponent
                while !parent.isEmpty && parent != "." && parent != "/" {
                    if untrackedDirs.contains(parent) {
                        untracked = 1
                        break
                    }
                    let next = (parent as NSString).deletingLastPathComponent
                    if next == parent { break }
                    parent = next
                }
            }
            let tracked = trackedFiles.contains(rel) || (isDir && trackedDirs.contains(rel))
            return SubtreeStatus(modified: modified, untracked: untracked, tracked: tracked, failed: false)
        }
    }

    /// Captures tracked files and status once per enclosing repository so scans never spawn git per file.
    func enclosingSnapshot(of repository: String) -> EnclosingSnapshot {
        inspectBundle(repository, Scanner.isLinkedWorktree(repository) ? .linked : .standalone).snapshot
    }

    /// Read-only status check scoped to a subdirectory inside an enclosing Git repository.
    func inspectSubtree(_ directory: String, in repository: String) -> SubtreeStatus {
        if GitSessions.current?.isCancelled == true { return SubtreeStatus(failed: true) }
        guard directory.hasPrefix(repository + "/"),
              let top = lines(repository, ["rev-parse", "--show-toplevel"])?.first,
              Scanner.canonical(top) == Scanner.canonical(repository),
              !definesPrograms(repository) else {
            return SubtreeStatus(failed: true)
        }
        let isRegularFile = Identity(directory)?.isRegularFile == true
        let rel = String(directory.dropFirst(repository.count + 1))
        let tracked = hasTrackedFiles(directory, in: repository)
        guard let data = run(repository, [
            "status", "--porcelain=v2",
            isRegularFile ? "--untracked-files=all" : "--untracked-files=normal",
            "--ignore-submodules=dirty", "-z",
            "--", ":(top,icase,literal)" + rel,
        ]) else {
            return SubtreeStatus(tracked: tracked, failed: true)
        }
        var result = SubtreeStatus(tracked: tracked)
        var fields = data.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }[...]
        while let field = fields.popFirst() {
            switch field.first {
            case "1", "u":
                result.modified += 1
            case "2":
                result.modified += 1
                _ = fields.popFirst()
            case "?":
                result.untracked += 1
            default:
                break
            }
        }
        return result
    }

    static func enclosingProtectionReasons(
        for path: String,
        in enclosingRepository: String
    ) -> [Reason] {
        guard let git = GitInspector.shared else { return [.unchecked] }
        let subtree = git.inspectSubtree(path, in: enclosingRepository)
        return protectionReasons(for: subtree, in: enclosingRepository) { git.inspect($0, $1) }
    }

    static func enclosingProtectionReasons(
        for path: String,
        in enclosingRepository: String,
        snapshot: EnclosingSnapshot,
        inspectRepo: (String, Repository.Style) -> Repository
    ) -> [Reason] {
        let subtree = snapshot.subtreeStatus(for: path, in: enclosingRepository)
        return protectionReasons(for: subtree, in: enclosingRepository, inspectRepo: inspectRepo)
    }

    private static func protectionReasons(
        for subtree: SubtreeStatus,
        in enclosingRepository: String,
        inspectRepo: (String, Repository.Style) -> Repository
    ) -> [Reason] {
        if subtree.failed { return [.unchecked] }
        var reasons: [Reason] = []
        if subtree.modified > 0 { reasons.append(.uncommitted(subtree.modified)) }
        if subtree.untracked > 0 { reasons.append(.untracked(subtree.untracked)) }
        if subtree.tracked {
            let style: Repository.Style = Scanner.isLinkedWorktree(enclosingRepository) ? .linked : .standalone
            let parentRepo = inspectRepo(enclosingRepository, style)
            if parentRepo.failed { reasons.append(.unchecked) }
            if let missing = parentRepo.missingOrigin {
                reasons.append(.originMissing(missing))
            } else if parentRepo.remote == nil && !parentRepo.linked {
                reasons.append(.noRemote)
            }
            if parentRepo.stashes > 0 { reasons.append(.stashes(parentRepo.stashes)) }
            if parentRepo.hidden > 0 { reasons.append(.hiddenChanges(parentRepo.hidden)) }
            if parentRepo.localCommits > 0 && !parentRepo.merged {
                reasons.append(.localCommits(parentRepo.localCommits))
            }
        }
        return reasons
    }

    /// 仓库自带的过滤程序会在比对文件内容时被执行，命令行参数无法可靠地逐个关掉。
    /// 用户自己在全局配置里装的（例如 Git LFS）不算。
    func definesPrograms(_ path: String) -> Bool {
        // 名称里可以有制表符等特殊字符，只能按 NUL 切分：范围、来源、名称交替出现。
        guard let output = run(path, ["config", "--show-scope", "--show-origin", "--name-only", "--list", "-z"]) else { return true }
        return Self.definesPrograms(inConfigOutput: output, trustedUnknownOrigins: Self.trustedUnknownOrigins(for: executable))
    }

    static func definesPrograms(inConfigOutput output: Data, trustedUnknownOrigins: Set<String>) -> Bool {
        guard !output.isEmpty else { return false }
        guard output.last == 0 else { return true }
        let fields = output.split(separator: 0, omittingEmptySubsequences: false).dropLast().map { String(decoding: $0, as: UTF8.self) }
        guard fields.count.isMultiple(of: 3) else { return true }
        return stride(from: 0, to: fields.count, by: 3).contains { index in
            let scope = fields[index]
            let origin = fields[index + 1]
            let name = fields[index + 2]
            guard ["filter.", "hook.", "lfs.extension.", "lfs.customtransfer."].contains(where: name.hasPrefix) else {
                return false
            }
            if ["global", "system", "command"].contains(scope) { return false }
            if scope == "unknown" {
                return !isTrustedUnknownOrigin(origin, trustedUnknownOrigins: trustedUnknownOrigins)
            }
            // 其余范围一律当作仓库自带。
            return true
        }
    }

    private static func isRootOwnedUnwritableFile(_ path: String) -> Bool {
        guard let id = Identity(path), !id.isSymlink, id.isRegularFile, id.owner == 0 else { return false }
        return (id.mode & mode_t(S_IWGRP | S_IWOTH)) == 0
    }

    private static func trustedUnknownOrigins(for executable: String) -> Set<String> {
        var candidates = [
            "/Library/Developer/CommandLineTools/usr/share/git-core/gitconfig",
            "/Applications/Xcode.app/Contents/Developer/usr/share/git-core/gitconfig",
        ]
        if let selected = try? FileManager.default.destinationOfSymbolicLink(atPath: "/var/db/xcode_select_link") {
            candidates.append(selected + "/usr/share/git-core/gitconfig")
        }
        let execPrefix = ((executable as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent
        candidates.append(execPrefix + "/share/git-core/gitconfig")
        return Set(candidates.compactMap { raw in
            let canonical = Scanner.canonical(raw)
            return isRootOwnedUnwritableFile(canonical) ? canonical : nil
        })
    }

    private static func isTrustedUnknownOrigin(_ origin: String, trustedUnknownOrigins: Set<String>) -> Bool {
        guard origin.hasPrefix("file:") else { return false }
        let rawPath = String(origin.dropFirst(5))
        guard rawPath.hasPrefix("/") else { return false }
        let filePath = Scanner.canonical(rawPath)
        if trustedUnknownOrigins.contains(filePath) { return true }
        let prefix = "/Applications/"
        let suffix = "/Contents/Developer/usr/share/git-core/gitconfig"
        guard filePath.hasPrefix(prefix), filePath.hasSuffix(suffix) else { return false }
        let bundle = filePath.dropFirst(prefix.count).dropLast(suffix.count)
        guard !bundle.isEmpty, !bundle.contains("/"), bundle.hasSuffix(".app") else { return false }
        return isRootOwnedUnwritableFile(filePath)
    }

    struct Inspection {
        var repository: Repository
        var snapshot: EnclosingSnapshot
    }

    struct ConfigDump {
        var definesPrograms = true
        var remoteURLs: [String] = []
        var originURL: String?
        var worktree: String?
        var bare = false
        var branchRemotes: Set<String> = []
        var branchMerges: Set<String> = []
    }

    func loadConfig(_ path: String) -> ConfigDump? {
        if GitSessions.current?.isCancelled == true { return nil }
        guard let output = run(path, ["config", "--show-scope", "--show-origin", "--list", "-z"]) else { return nil }
        return Self.parseConfigDump(output, trustedUnknownOrigins: Self.trustedUnknownOrigins(for: executable))
    }

    static func parseConfigDump(_ output: Data, trustedUnknownOrigins: Set<String>) -> ConfigDump? {
        guard !output.isEmpty, output.last == 0 else { return nil }
        let fields = output.split(separator: 0, omittingEmptySubsequences: false).dropLast().map { String(decoding: $0, as: UTF8.self) }
        guard fields.count.isMultiple(of: 3) else { return nil }
        var dump = ConfigDump(definesPrograms: false)
        var nameOnly = Data()
        var index = 0
        while index < fields.count {
            let scope = fields[index]
            let origin = fields[index + 1]
            let payload = fields[index + 2]
            let name: String
            let value: String
            if let newline = payload.firstIndex(of: "\n") {
                name = String(payload[..<newline])
                value = String(payload[payload.index(after: newline)...])
            } else {
                name = payload
                value = ""
            }
            nameOnly.append(contentsOf: [scope, origin, name].joined(separator: "\0").utf8)
            nameOnly.append(0)
            if name.hasPrefix("remote."), name.hasSuffix(".url") {
                dump.remoteURLs.append(value)
                if name == "remote.origin.url" { dump.originURL = value }
            }
            if name.hasPrefix("branch."), !value.isEmpty {
                let rest = name.dropFirst("branch.".count)
                if rest.hasSuffix(".remote"), rest.count > ".remote".count {
                    dump.branchRemotes.insert(String(rest.dropLast(".remote".count)))
                } else if rest.hasSuffix(".merge"), rest.count > ".merge".count {
                    dump.branchMerges.insert(String(rest.dropLast(".merge".count)))
                }
            }
            if name == "core.worktree" { dump.worktree = value }
            if name == "core.bare" { dump.bare = Self.isTruthy(value) }
            index += 3
        }
        dump.definesPrograms = definesPrograms(inConfigOutput: nameOnly, trustedUnknownOrigins: trustedUnknownOrigins)
        return dump
    }

    private static func isTruthy(_ value: String) -> Bool {
        ["true", "yes", "on", "1"].contains(value.lowercased())
    }

    static func resolvedGitDir(of path: String) -> String? {
        let dotGit = path + "/.git"
        if let id = Identity(dotGit), !id.isSymlink {
            if id.isDirectory { return Scanner.canonical(dotGit) }
            if id.isRegularFile { return Scanner.gitFolder(of: path) }
        }
        if looksBare(path) { return Scanner.canonical(path) }
        return Scanner.gitFolder(of: path)
    }

    static func commonDirectory(ofGitDir gitDir: String) -> String {
        guard let text = try? String(contentsOfFile: gitDir + "/commondir", encoding: .utf8) else { return gitDir }
        let target = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return gitDir }
        return Scanner.canonical(target.hasPrefix("/") ? target : gitDir + "/" + target)
    }

    static func extraWorktreeCount(commonDir: String) -> Int {
        let folder = commonDir + "/worktrees"
        guard let id = Identity(folder), !id.isSymlink, id.isDirectory else { return 0 }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
        return names.reduce(0) { count, name in
            guard let child = Identity(folder + "/" + name), !child.isSymlink, child.isDirectory else { return count }
            return count + 1
        }
    }

    static func headExists(gitDir: String) -> Bool {
        access(gitDir + "/HEAD", F_OK) == 0
    }

    static func looksBare(_ path: String) -> Bool {
        Identity(path + "/HEAD")?.isRegularFile == true
            && Identity(path + "/objects")?.isDirectory == true
            && Identity(path + "/refs")?.isDirectory == true
            && Identity(path + "/.git") == nil
    }

    static func snapshot(fromStatus status: Data, lsFiles: Data) -> EnclosingSnapshot {
        var snapshot = EnclosingSnapshot()
        for raw in lsFiles.split(separator: 0) {
            guard raw.count >= 2 else { continue }
            let rel = String(decoding: raw.dropFirst(2), as: UTF8.self).lowercased()
            if rel.isEmpty { continue }
            snapshot.trackedFiles.insert(rel)
            var parent = (rel as NSString).deletingLastPathComponent
            while !parent.isEmpty && parent != "." && parent != "/" {
                if !snapshot.trackedDirs.insert(parent).inserted { break }
                let next = (parent as NSString).deletingLastPathComponent
                if next == parent { break }
                parent = next
            }
        }
        var fields = status.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }[...]
        while let field = fields.popFirst() {
            switch field.first {
            case "1":
                let parts = field.split(separator: " ", maxSplits: 8, omittingEmptySubsequences: false)
                if parts.count == 9 { snapshot.modifiedPaths.append(String(parts[8]).lowercased()) }
            case "2":
                let parts = field.split(separator: " ", maxSplits: 9, omittingEmptySubsequences: false)
                if parts.count == 10 { snapshot.modifiedPaths.append(String(parts[9]).lowercased()) }
                _ = fields.popFirst()
            case "u":
                let parts = field.split(separator: " ", maxSplits: 10, omittingEmptySubsequences: false)
                if parts.count == 11 { snapshot.modifiedPaths.append(String(parts[10]).lowercased()) }
            case "?":
                let entry = String(field.dropFirst(2)).lowercased()
                if entry.hasSuffix("/") {
                    snapshot.untrackedDirs.insert(String(entry.dropLast()))
                } else if !entry.isEmpty {
                    snapshot.untrackedFiles.append(entry)
                }
            default:
                break
            }
        }
        return snapshot
    }

    /// 标了 skip-worktree 或 assume-unchanged、又确实在磁盘上的文件。稀疏检出也用这个标记，但那些文件不在磁盘上。
    static func hiddenChanges(in output: Data, repository: String) -> Int {
        output.split(separator: 0).reduce(0) { count, entry in
            guard let tag = entry.first, tag == UInt8(ascii: "S") || (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(tag) else { return count }
            return count + (Identity(repository + "/" + String(decoding: entry.dropFirst(2), as: UTF8.self)) == nil ? 0 : 1)
        }
    }

    static func configFileValue(_ file: String, key: String) -> String? {
        guard let text = try? String(contentsOfFile: file, encoding: .utf8) else { return nil }
        let wanted = key.lowercased()
        var section = ""
        var found: String?
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix(";") { continue }
            if line.hasPrefix("["), let end = line.firstIndex(of: "]") {
                section = String(line[line.index(after: line.startIndex)..<end]).trimmingCharacters(in: .whitespaces).lowercased()
                continue
            }
            let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2 else { continue }
            let name = (section.isEmpty ? parts[0] : section + "." + parts[0]).lowercased()
            guard name == wanted else { continue }
            var value = parts[1]
            if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 {
                value = String(value.dropFirst().dropLast())
            }
            found = value
        }
        return found
    }

    func inspect(_ path: String, _ style: Repository.Style) -> Repository {
        inspectBundle(path, style).repository
    }

    /// One merged read of a repository: file metadata plus the git commands that cannot be replaced safely.
    func inspectBundle(_ path: String, _ style: Repository.Style) -> Inspection {
        if GitSessions.current?.isCancelled == true {
            var repository = Repository(path: path)
            repository.failed = true
            return Inspection(repository: repository, snapshot: EnclosingSnapshot(failed: true))
        }
        if style == .bare { return Inspection(repository: inspectBare(path), snapshot: EnclosingSnapshot(failed: true)) }
        let linked = style == .linked
        var repository = Repository(path: path)
        repository.linked = linked
        var snapshot = EnclosingSnapshot(failed: true)

        guard let gitDir = Self.resolvedGitDir(of: path) else {
            repository.failed = true
            return Inspection(repository: repository, snapshot: snapshot)
        }
        let common = Self.commonDirectory(ofGitDir: gitDir)
        guard let config = loadConfig(path), !config.definesPrograms else {
            repository.failed = true
            return Inspection(repository: repository, snapshot: snapshot)
        }
        // 配置可以让 Git 去看另一个文件夹，那样得出的「很干净」说的是别处。
        if let worktree = config.worktree {
            let resolved = Scanner.canonical(worktree.hasPrefix("/") ? worktree : gitDir + "/" + worktree)
            if resolved != Scanner.canonical(path) {
                repository.failed = true
                return Inspection(repository: repository, snapshot: snapshot)
            }
        }
        guard Self.headExists(gitDir: gitDir) else {
            repository.failed = true
            return Inspection(repository: repository, snapshot: snapshot)
        }
        // 检查子模块时 Git 会改用子模块自己的配置，因此这里只看它指向的提交，内容由扫描器当作单独的仓库检查。
        guard let status = run(path, [
            "status", "--porcelain=v2", "--branch", "--show-stash", "--ignored=traditional", "--untracked-files=normal", "--ignore-submodules=dirty", "-z",
        ]), let lsData = run(path, ["ls-files", "-v", "-z"]) else {
            repository.failed = true
            return Inspection(repository: repository, snapshot: snapshot)
        }
        var hasCommits = true
        let headerMeta = Self.parseWithMeta(status, into: &repository, hasCommits: &hasCommits)
        snapshot = Self.snapshot(fromStatus: status, lsFiles: lsData)
        repository.hidden = snapshot.failed ? 1 : Self.hiddenChanges(in: lsData, repository: path)
        let observedStashes = repository.stashes
        // 工作树的暂存记录存在原仓库里，不会随目录丢失。
        if linked {
            repository.stashes = 0
            repository.hasObservedStashes = observedStashes > 0
            repository.detachedHead = headerMeta.detachedHead
            repository.headModified = Identity(gitDir + "/HEAD")?.modified
            if !headerMeta.detachedHead,
               let branch = repository.branch,
               !headerMeta.hasUpstreamAB,
               headerMeta.hasUpstreamHeader || (config.branchRemotes.contains(branch) && config.branchMerges.contains(branch)) {
                let track = lines(path, ["for-each-ref", "--format=%(upstream:track)", "refs/heads/" + branch])
                repository.upstreamGone = (track?.first?.trimmingCharacters(in: .whitespacesAndNewlines) == "[gone]")
            } else {
                repository.upstreamGone = false
            }
        }

        let origin = config.remoteURLs
        if let local = origin.compactMap(Self.localPath).first(where: { !FileManager.default.fileExists(atPath: $0) }), origin.count == 1 {
            repository.missingOrigin = local
        }
        repository.remote = origin.first.map(Self.displayRemote)
        if !linked {
            repository.worktrees = Self.extraWorktreeCount(commonDir: common)
        }

        if linked { repository.locked = access(gitDir + "/locked", F_OK) == 0 }
        repository.borrows = !linked && ((try? FileManager.default.attributesOfItem(atPath: common + "/objects/info/alternates")[.size] as? Int) ?? 0) > 0

        // 工作树的分支留在原仓库；只有游离状态下的提交会失去引用。
        // 用不到的子模块，本地提交还留在 .git/modules 里，工作目录里完全看不到。
        for module in modules(in: gitDir + "/modules") where !isCheckedOut(module, inside: path) { repository.localCommits += looseCommits(module) ?? 1 }
        // 刚切到空分支时没有 HEAD，但别的分支照样可能有本地提交。
        if linked, !hasCommits { return Inspection(repository: repository, snapshot: snapshot) }
        let scope = linked ? ["HEAD", "--not", "--branches", "--tags", "--remotes"] : (hasCommits ? ["HEAD"] : []) + Self.localRefs
        guard let local = lines(path, ["rev-list"] + scope) else {
            repository.failed = true
            snapshot.failed = true
            return Inspection(repository: repository, snapshot: snapshot)
        }
        repository.localCommits += local.count
        if repository.localCommits == local.count, !local.isEmpty, local.count <= 200 { repository.merged = isMerged(path, local) }
        if linked, hasCommits, !repository.failed, (repository.upstreamGone == true || repository.detachedHead == true) {
            if repository.localCommits > 0 && !repository.merged {
                repository.hasUnpushedCommits = true
            } else if repository.remote == nil || repository.missingOrigin != nil {
                repository.hasUnpushedCommits = true
            } else if let unpushed = lines(path, ["rev-list", "HEAD", "--not", "--remotes"]) {
                if unpushed.isEmpty {
                    repository.hasUnpushedCommits = false
                } else if unpushed.count <= 200 && isMerged(path, unpushed) {
                    repository.hasUnpushedCommits = false
                } else {
                    repository.hasUnpushedCommits = true
                }
            } else {
                repository.hasUnpushedCommits = true
            }
        }
        return Inspection(repository: repository, snapshot: snapshot)
    }

    /// 裸仓库没有工作目录，只看提交。镜像克隆分不清哪些是本地的，宁可多留。
    private func inspectBare(_ path: String) -> Repository {
        var repository = Repository(path: path)
        if GitSessions.current?.isCancelled == true {
            repository.failed = true
            return repository
        }
        guard let config = loadConfig(path), !config.definesPrograms, config.bare || Self.looksBare(path),
              let local = lines(path, ["rev-list"] + Self.localRefs) else {
            repository.failed = true
            return repository
        }
        repository.localCommits = local.count
        repository.remote = config.originURL.map(Self.displayRemote)
        repository.worktrees = Self.extraWorktreeCount(commonDir: Scanner.canonical(path))
        return repository
    }

    private func modules(in folder: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).flatMap { name -> [String] in
            let path = folder + "/" + name
            guard Identity(path)?.isDirectory == true else { return [] }
            // 子模块的名字可以带斜杠，会多一层文件夹；它自己也可能有子模块。
            return access(path + "/HEAD", F_OK) == 0 ? [path] + modules(in: path + "/modules") : modules(in: path)
        }
    }

    /// 检出着的子模块，扫描器会当作单独的仓库检查。
    private func isCheckedOut(_ module: String, inside root: String) -> Bool {
        guard let target = Self.configFileValue(module + "/config", key: "core.worktree") else { return false }
        let folder = Scanner.canonical(target.hasPrefix("/") ? target : module + "/" + target)
        // 同一位置可能已经换成了另一个子模块。
        return folder.hasPrefix(Scanner.canonical(root) + "/") && Scanner.gitFolder(of: folder).map(Scanner.canonical) == Scanner.canonical(module)
    }

    /// 返回空表示查不出来。暂存记录也算。
    private func looseCommits(_ folder: String) -> Int? {
        guard !definesPrograms(folder) else { return nil }
        return lines(folder, ["--git-dir=" + folder, "rev-list", "HEAD", "--exclude=refs/prefetch/*", "--all", "--not", "--remotes"])?.count
    }

    struct StatusHeaderMeta: Equatable, Sendable {
        var detachedHead = false
        var hasUpstreamHeader = false
        var hasUpstreamAB = false
    }

    static func parse(_ status: Data, into repository: inout Repository, hasCommits: inout Bool) {
        _ = parseWithMeta(status, into: &repository, hasCommits: &hasCommits)
    }

    static func parseWithMeta(_ status: Data, into repository: inout Repository, hasCommits: inout Bool) -> StatusHeaderMeta {
        var meta = StatusHeaderMeta()
        var fields = status.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }[...]
        while let field = fields.popFirst() {
            switch field.first {
            case "1", "u": repository.modified += 1
            case "2":
                repository.modified += 1
                _ = fields.popFirst() // 重命名前的路径单独占一段。
            case "?": repository.untracked += 1
            case "!":
                let name = String(field.dropFirst(2))
                if !isRegenerable(name) { repository.ignored.append(name) }
            case "#":
                if field == "# branch.oid (initial)" { hasCommits = false }
                if field.hasPrefix("# branch.head ") {
                    if field.hasSuffix("(detached)") {
                        meta.detachedHead = true
                    } else {
                        repository.branch = String(field.dropFirst(14))
                    }
                }
                if field.hasPrefix("# branch.upstream ") { meta.hasUpstreamHeader = true }
                if field.hasPrefix("# branch.ab ") { meta.hasUpstreamAB = true }
                if field.hasPrefix("# stash ") { repository.stashes = Int(field.dropFirst(8)) ?? 0 }
            default: break
            }
        }
        return meta
    }

    /// 被忽略的文件里，除了这些都可能是密钥、数据库或本地配置，交给用户判断。
    static func isRegenerable(_ path: String) -> Bool {
        let parts = path.split(separator: "/")
        let folders: Set<Substring> = [
            "node_modules", "target", "dist", "build", "coverage", "__pycache__", ".venv", "venv", ".build", ".swiftpm", ".next", ".nuxt", ".turbo",
            ".cache", ".parcel-cache", ".svelte-kit", ".vite", ".gradle", ".pytest_cache", ".mypy_cache", ".ruff_cache", "DerivedData", ".playwright-mcp",
            "playwright-report", "test-results",
        ]
        if parts.contains(where: folders.contains) { return true }
        guard let name = parts.last else { return false }
        return name == ".DS_Store" || [".log", ".tsbuildinfo", ".pyc"].contains { name.hasSuffix($0) }
    }

    static func localPath(_ url: String) -> String? {
        if url.hasPrefix("file://") { return URL(string: url)?.path }
        return url.hasPrefix("/") ? url : nil
    }

    static func displayRemote(_ url: String) -> String {
        if let local = localPath(url) { return URL(fileURLWithPath: local).standardizedFileURL.lastPathComponent }
        var text = url
        if let scheme = text.range(of: "://") { text = String(text[scheme.upperBound...]) }
        // 地址里的用户名和令牌不能出现在界面或报告里。
        if let at = text.lastIndex(of: "@") { text = String(text[text.index(after: at)...]) }
        text = text.replacingOccurrences(of: ":", with: "/")
        if let query = text.firstIndex(of: "?") { text = String(text[..<query]) }
        return text.hasSuffix(".git") ? String(text.dropLast(4)) : text
    }

    /// 变基或压缩合并后，提交编号会变，但改动内容相同。用补丁编号比对，不写入任何对象。
    private func isMerged(_ path: String, _ local: [String]) -> Bool {
        // 合并提交里可能夹带手工改动，cherry 会直接略过它们。
        guard run(path, ["rev-list", "--merges", "HEAD", "--not", "--remotes"])?.isEmpty == true else { return false }
        guard let head = lines(path, ["rev-list", "HEAD", "--not", "--remotes"]), Set(head) == Set(local),
              let upstream = ["refs/remotes/origin/HEAD", "refs/remotes/origin/main", "refs/remotes/origin/master"]
                  .first(where: { run(path, ["rev-parse", "--verify", "--quiet", $0]) != nil }) else { return false }
        if let cherry = lines(path, ["cherry", upstream, "HEAD"]), !cherry.isEmpty, cherry.allSatisfy({ $0.hasPrefix("-") }) { return true }

        guard let base = lines(path, ["merge-base", upstream, "HEAD"])?.first,
              let count = lines(path, ["rev-list", "--count", "\(base)..\(upstream)"])?.first.flatMap(Int.init), count > 0, count <= 2000,
              let files = run(path, ["diff", "--name-only", "-z", "--no-renames", base, "HEAD"])?.split(separator: 0).map({ String(decoding: $0, as: UTF8.self) }),
              !files.isEmpty, files.count <= 500,
              let patch = run(path, ["diff", "--no-ext-diff", "--no-textconv", "--no-renames", base, "HEAD"]),
              let mine = patchIDs(path, patch).first,
              let history = run(path, ["log", "-p", "--no-merges", "--no-ext-diff", "--no-textconv", "--no-renames", "--format=commit %H", "\(base)..\(upstream)", "--"] + files.map { ":(top,literal)\($0)" })
        else { return false }
        return patchIDs(path, history).contains(mine)
    }

    private func patchIDs(_ path: String, _ patch: Data) -> [Substring] {
        guard let output = run(path, ["patch-id", "--stable"], input: patch) else { return [] }
        return String(decoding: output, as: UTF8.self).split(separator: "\n").compactMap { $0.split(separator: " ").first }
    }
}

/// Per-scan cache so Custom Folder, Dev, and Large File scans share one inspect/snapshot per repository.
final class GitLookup: @unchecked Sendable {
    private struct Flight {
        let group = DispatchGroup()
    }

    private let lock = NSLock()
    private var inspections: [String: GitInspector.Inspection] = [:]
    private var inflight: [String: Flight] = [:]
    private let git: GitInspector?

    init(git: GitInspector? = GitInspector.shared) {
        self.git = git
    }

    func reset() {
        lock.withLock {
            inspections.removeAll()
            inflight.removeAll()
        }
    }

    func inspect(_ path: String, style: Repository.Style) -> Repository {
        bundle(path, style: style).repository
    }

    func snapshot(_ path: String) -> GitInspector.EnclosingSnapshot {
        let style: Repository.Style = Scanner.isLinkedWorktree(path) ? .linked : .standalone
        return bundle(path, style: style).snapshot
    }

    func hasTrackedFiles(_ directory: String, in repository: String) -> Bool {
        if GitSessions.current?.isCancelled == true { return true }
        guard directory.hasPrefix(repository + "/") else { return true }
        let snap = snapshot(repository)
        if snap.failed { return git?.hasTrackedFiles(directory, in: repository) ?? true }
        let rel = String(directory.dropFirst(repository.count + 1)).lowercased()
        if Identity(directory)?.isDirectory == true {
            return snap.trackedDirs.contains(rel) || snap.trackedFiles.contains(rel)
        }
        return snap.trackedFiles.contains(rel)
    }

    private func bundle(_ path: String, style: Repository.Style) -> GitInspector.Inspection {
        if GitSessions.current?.isCancelled == true {
            var failed = Repository(path: path)
            failed.failed = true
            return GitInspector.Inspection(repository: failed, snapshot: GitInspector.EnclosingSnapshot(failed: true))
        }
        lock.lock()
        if let existing = inspections[path] {
            lock.unlock()
            return existing
        }
        if let flight = inflight[path] {
            lock.unlock()
            flight.group.wait()
            return lock.withLock { inspections[path] } ?? failedInspection(path)
        }
        let flight = Flight()
        flight.group.enter()
        inflight[path] = flight
        lock.unlock()

        let computed: GitInspector.Inspection
        if let git {
            computed = git.inspectBundle(path, style)
        } else {
            computed = failedInspection(path)
        }

        lock.lock()
        inspections[path] = computed
        inflight[path] = nil
        lock.unlock()
        flight.group.leave()
        return computed
    }

    private func failedInspection(_ path: String) -> GitInspector.Inspection {
        var failed = Repository(path: path)
        failed.failed = true
        return GitInspector.Inspection(repository: failed, snapshot: GitInspector.EnclosingSnapshot(failed: true))
    }
}
