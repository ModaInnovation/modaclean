import Darwin
import Foundation
import Synchronization
import os

public struct ScanOptions: Sendable {
    public var home = NSHomeDirectory()
    /// 是否进入桌面、文稿和下载。系统会为此弹出授权。
    public var includeProtected = false
    public var temporaryRoots = ["/private/tmp"]
    /// 系统为每个用户分配的临时目录，形如 /private/var/folders/…/T。
    public var userTemporary: String? = NSTemporaryDirectory()
    /// 实测 6 线程最快，再多只会在内核里互相等待，白占处理器。
    public var threads = min(6, max(2, ProcessInfo.processInfo.activeProcessorCount))
    /// Minimum allocated file size discovered by `LargeFileScanner`.
    public var largeMinBytes: Int64 = 50_000_000
    /// Additional user-selected folders authorized for custom scanning and cleaning.
    public var customRoots: [String] = []
    /// Where apps are installed for everyone. `~/Applications` is always included.
    public var applicationFolders = ["/Applications"]
    /// Optional running app override used by tests for deterministic `.inUse` classification.
    public var runningAppsOverride: [RunningAppInfo]? = nil

    /// 只重新检查这几项，不查找新的。清理前用。
    var targets: [Item]?

    public init() {}
}

public enum ScanEvent: Sendable {
    /// 找到新项目或项目有了结论。同一编号后到的覆盖先到的。
    case item(Item)
    case progress(ScanStats)
}

/// 一次扫描。只读：不修改、不移动、不联网。
public final class Scanner: @unchecked Sendable {
    private struct Job {
        enum Mode {
            case home, temporaryRoot, userTemporary, browserClones, browserClone, normal
            /// 依赖和构建产物：不再细分，但仍留意里面有没有仓库。
            case artifact
            /// 仓库的 .git 和下载缓存：只算大小。
            case opaque
            /// Standalone regular file entry (e.g. direct `.gguf` inside LM Studio models).
            case opaqueFile
        }
        var path: String
        var node: Node?
        var mode = Mode.normal
        /// 所在仓库的根目录。
        var repository: String?
        var children: Int?
    }

    private final class Node {
        let id: Int
        let path: String
        let kind: Kind
        let label: String
        let parent: Node?
        let repository: String?
        var costly = false
        var sharedModelBlobs = false
        var leftover = false
        let lock = NSLock()
        // 以下由 lock 保护。
        var pending = 0
        var exclusive: Int64 = 0
        var size: Int64 = 0
        var files = 0
        var newest = 0
        var unreadable = 0
        /// 不在任何仓库里的文件数。
        var loose = 0
        var types: [String: Int64] = [:]
        var shared: [ShareKey: Share] = [:]
        var repositories: [(path: String, style: Repository.Style)] = []
        var item: Item?

        init(id: Int, path: String, kind: Kind, label: String, parent: Node?, repository: String?) {
            (self.id, self.path, self.kind, self.label, self.parent, self.repository) = (id, path, kind, label, parent, repository)
        }
    }

    private struct ShareKey: Hashable {
        var id: UInt64
        var hardLink: Bool
    }

    private struct Share {
        var bytes: Int64
        var count: UInt32
        var total: UInt32
    }

    /// 「可能共享」的标记在另一份克隆删除后仍会留着，实测 13 万个文件里只有 1 个真的还在共享。
    /// 逐个查独占大小会让整次扫描慢一倍，因此只查大文件，小文件按全部独占算。
    private static let preciseSize: Int64 = 1 << 20

    private let options: ScanOptions
    private let support: URL
    private let onEvent: @Sendable (ScanEvent) -> Void
    private let condition = NSCondition()
    private var stack: [Job] = []
    private let idle = Atomic(0)
    private let cancelled = Atomic(false)
    private let agentLock = NSLock()
    private var activeAgentScanner: AgentJunkScanner?
    private let gitSession = GitSession()
    private let gitLookup = GitLookup()
    private var nodes: [Node] = []
    private var stats = ScanStats()
    private let started = DispatchTime.now()
    private let checks = OperationQueue()
    private let context = DispatchGroup()
    private var activity = Activity()
    var eraseChecks: EraseChecks?
    private var sessions: [String: Agent] = [:]
    /// Session folders plus every ancestor, so `agent(of:)` is a dictionary lookup.
    private var sessionIndex: [String: Agent] = [:]
    /// 被借用数据的仓库，和借用它的仓库。
    private var loans: [(lender: String, borrower: String)] = []

    public init(
        options: ScanOptions = ScanOptions(),
        support: URL = Cleaner.defaultSupport,
        onEvent: @escaping @Sendable (ScanEvent) -> Void = { _ in }
    ) {
        self.options = options
        self.support = support
        self.onEvent = onEvent
        checks.maxConcurrentOperationCount = 6
        checks.qualityOfService = .userInitiated
    }

    public func cancel() {
        cancelled.store(true, ordering: .relaxed)
        gitSession.cancel()
        agentLock.withLock { activeAgentScanner?.cancel() }
        condition.withLock { condition.broadcast() }
        checks.cancelAllOperations()
    }

    /// 阻塞到扫描结束，须在后台线程调用。取消时返回空。
    public func run() -> ScanResult? {
        ScanMetrics.noteScannerRun()
        gitSession.reset()
        gitLookup.reset()
        // 双保险：即使漏判，也不触发云端文件下载。
        setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_PROCESS, IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        let home = Self.canonical(options.home)
        let queue = DispatchQueue.global(qos: .userInitiated)
        queue.async(group: context) {
            self.activity = self.options.targets == nil
                ? Activity.current(runningAppsOverride: self.options.runningAppsOverride)
                : Activity.recent(runningAppsOverride: self.options.runningAppsOverride)
        }
        if let targets = options.targets {
            seed(targets)
        } else {
            queue.async(group: context) {
                let folders = AgentSessions.folders(home: home)
                self.sessions = folders
                self.sessionIndex = Self.indexSessions(folders)
            }
            seed(home)
        }
        let walkers = DispatchGroup()
        for _ in 0..<options.threads {
            walkers.enter()
            let thread = Thread { [self] in
                walk()
                walkers.leave()
            }
            thread.qualityOfService = .userInitiated
            thread.stackSize = 1 << 20
            thread.start()
        }
        while walkers.wait(timeout: .now() + .milliseconds(100)) == .timedOut { onEvent(.progress(snapshot())) }
        checks.waitUntilAllOperationsAreFinished()
        guard !cancelled.load(ordering: .relaxed) else { return nil }

        holdParents()
        holdLenders()
        let bundles = shareOut()
        var items = nodes.compactMap(\.item).filter { $0.size > 0 }
        let kept = Set(items.map(\.id))
        var finalStats = snapshot()
        if options.targets == nil {
            context.wait()
            let now = Date()
            var seen = Set(items.map(\.path))
            var nextID = nodes.count
            let allocID = { () -> Int in
                defer { nextID += 1 }
                return nextID
            }
            let agentScanner = AgentJunkScanner(options: options, support: support, now: now)
            agentLock.withLock { activeAgentScanner = agentScanner }
            defer { agentLock.withLock { if activeAgentScanner === agentScanner { activeAgentScanner = nil } } }
            if let agentResult = agentScanner.run(activity: activity), !cancelled.load(ordering: .relaxed) {
                finalStats.files += agentResult.stats.files
                finalStats.directories += agentResult.stats.directories
                finalStats.unreadable += agentResult.stats.unreadable
                for var item in agentResult.items where seen.insert(item.path).inserted {
                    item.id = allocID()
                    items.append(item)
                    onEvent(.item(item))
                }
            }
            guard !cancelled.load(ordering: .relaxed) else { return nil }
            let updaterItems = AgentJunkScanner.scanUpdaterResiduals(
                home: home,
                support: support.path,
                now: now,
                activity: activity,
                reader: DirectoryReader(),
                isCancelled: { self.cancelled.load(ordering: .relaxed) },
                allocID: allocID,
                stats: &finalStats,
                onEvent: onEvent
            )
            for item in updaterItems where seen.insert(item.path).inserted {
                items.append(item)
            }
        }
        return ScanResult(
            items: items,
            bundles: bundles.filter { $0.items.allSatisfy(kept.contains) },
            stats: finalStats,
            skippedFolders: options.includeProtected ? [] : Places.protected.map { home + "/" + $0 }
        )
    }

    /// Scan-scoped `realpath` cache. Cleaner authorization uses `canonicalFresh` so a swapped path cannot hide behind a stale entry.
    private static let canonicalCache = OSAllocatedUnfairLock(initialState: [String: String]())

    static func canonical(_ path: String) -> String {
        guard !path.isEmpty else { return "" }
        if let hit = canonicalCache.withLock({ $0[path] }) { return hit }
        let resolved = canonicalFresh(path)
        canonicalCache.withLock { $0[path] = resolved }
        return resolved
    }

    /// Uncached `realpath` walk used by destructive authorization checks.
    static func canonicalFresh(_ path: String) -> String {
        guard !path.isEmpty else { return "" }
        if let resolved = realpath(path, nil) {
            defer { free(resolved) }
            return String(cString: resolved)
        }
        let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
        var current = standardized
        var suffix: [String] = []
        while current.count > 1 {
            if let resolved = realpath(current, nil) {
                defer { free(resolved) }
                let base = String(cString: resolved)
                guard !suffix.isEmpty else { return base }
                let tail = suffix.reversed().joined(separator: "/")
                return base == "/" ? "/" + tail : base + "/" + tail
            }
            suffix.append((current as NSString).lastPathComponent)
            let parent = (current as NSString).deletingLastPathComponent
            if parent == current { break }
            current = parent
        }
        return standardized
    }

    private func snapshot() -> ScanStats {
        condition.withLock {
            var stats = self.stats
            stats.seconds = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1e9
            return stats
        }
    }

    private func seed(_ home: String) {
        var jobs = [Job(path: home, mode: .home)]
        jobs += options.temporaryRoots.map { Job(path: Self.canonical($0), mode: .temporaryRoot) }
        if let temporary = options.userTemporary.map(Self.canonical) {
            jobs.append(Job(path: temporary, mode: .userTemporary))
            jobs.append(Job(path: (temporary as NSString).deletingLastPathComponent + "/X", mode: .browserClones))
        }
        for entry in Places.devEntries(home: home) {
            guard let id = Identity(entry.path), !id.isSymlink, id.isDirectory || (entry.kind == .aiModel && id.isRegularFile) else { continue }
            let node = makeNode(entry.path, entry.kind, entry.label)
            // Go 把模糊测试攒下的输入也放在编译缓存里，那部分不能重新生成。
            node.costly = entry.costly || (entry.kind == .cache && (access(entry.path + "/fuzz", F_OK) == 0 || Identity(entry.path + "/fuzz") != nil))
            node.sharedModelBlobs = entry.sharedModelBlobs
            node.pending = 1
            jobs.append(Job(path: entry.path, node: node, mode: id.isRegularFile ? .opaqueFile : .opaque))
        }
        // 后进先出：先看临时文件夹和项目，最占时间的包缓存放到最后。
        stack = jobs.reversed()
    }

    private func seed(_ targets: [Item]) {
        let home = Self.canonical(options.home)
        let ollamaModels = home + "/.ollama/models"
        stack = targets.map { target in
            let node = makeNode(target.path, target.kind, target.label, repository: target.kind == .artifact ? Self.enclosingRepository(target.path) : nil)
            node.leftover = target.reasons.contains(.leftover)
            let canonicalPath = Self.canonical(target.path)
            if target.kind == .cache {
                node.costly = Places.isCostlyCache(path: canonicalPath, home: home)
            } else if target.kind == .xcodeData {
                node.costly = true
            } else if target.kind == .aiModel {
                node.costly = true
                node.sharedModelBlobs = canonicalPath == ollamaModels
            } else {
                node.costly = target.reasons.contains(.costly)
            }
            node.pending = 1
            let mode: Job.Mode = switch target.kind {
            case .artifact: .artifact
            case .cache, .xcodeData: .opaque
            case .aiModel: Identity(target.path)?.isRegularFile == true ? .opaqueFile : .opaque
            case .browserClone: .browserClone
            default: .normal
            }
            return Job(path: target.path, node: node, mode: mode)
        }
    }

    static func enclosingRepository(_ path: String) -> String? {
        var folder = (path as NSString).deletingLastPathComponent
        while folder.count > 1 {
            if Identity(folder + "/.git") != nil { return folder }
            folder = (folder as NSString).deletingLastPathComponent
        }
        return nil
    }

    private func makeNode(_ path: String, _ kind: Kind, _ label: String, parent: Node? = nil, repository: String? = nil) -> Node {
        condition.withLock {
            let node = Node(id: nodes.count, path: path, kind: kind, label: label, parent: parent, repository: repository)
            nodes.append(node)
            return node
        }
    }

    // MARK: - 遍历

    /// 每个线程先处理自己的任务，只有别的线程闲下来时才分出一半，避免每个目录都抢一次锁。
    private func walk() {
        let reader = DirectoryReader()
        var local: [Job] = []
        var progress = ScanStats()
        while !cancelled.load(ordering: .relaxed) {
            if local.isEmpty {
                guard let job = take(&progress) else { return }
                local.append(job)
            }
            let (files, complete, next) = visit(local.removeLast(), reader)
            progress.files += files
            progress.directories += 1
            if !complete { progress.unreadable += 1 }
            local += next
            if local.count > 1, idle.load(ordering: .relaxed) > 0 || progress.directories >= 512 { share(&local, &progress) }
        }
    }

    private func take(_ progress: inout ScanStats) -> Job? {
        condition.lock()
        defer { condition.unlock() }
        add(&progress)
        idle.add(1, ordering: .relaxed)
        while stack.isEmpty {
            if idle.load(ordering: .relaxed) == options.threads || cancelled.load(ordering: .relaxed) {
                condition.broadcast()
                return nil
            }
            condition.wait()
        }
        idle.subtract(1, ordering: .relaxed)
        return stack.removeLast()
    }

    private func share(_ local: inout [Job], _ progress: inout ScanStats) {
        condition.lock()
        add(&progress)
        if idle.load(ordering: .relaxed) > 0 {
            // 栈底的目录离根最近，通常还有一大片没展开。
            let half = local.count / 2
            stack += local.prefix(half)
            local.removeFirst(half)
            condition.broadcast()
        }
        condition.unlock()
    }

    private func add(_ progress: inout ScanStats) {
        stats.files += progress.files
        stats.directories += progress.directories
        stats.unreadable += progress.unreadable
        progress = ScanStats()
    }

    private func visit(_ job: Job, _ reader: DirectoryReader) -> (Int, Bool, [Job]) {
        if job.mode == .opaqueFile, let node = job.node {
            let complete: Bool
            let files: Int
            if let id = Identity(job.path), !id.isSymlink, id.isRegularFile {
                let alloc = DirectoryReader.allocatedSize(job.path) ?? 0
                let modified = Int(id.modified.timeIntervalSince1970)
                node.lock.withLock {
                    node.files += 1
                    node.size += alloc
                    node.exclusive += alloc
                    node.newest = max(node.newest, modified)
                }
                files = 1
                complete = true
            } else {
                node.lock.withLock { node.unreadable += 1 }
                files = 0
                complete = false
            }
            finish(node)
            return (files, complete, [])
        }
        var directories: [(name: String, children: Int?)] = []
        var markers: Markers = []
        var gitFolder = false, gitFile = false
        var hasHead = false, bareFolders = 0
        var files = 0, size: Int64 = 0, exclusive: Int64 = 0, newest = 0
        var shared: [ShareKey: Share] = [:]
        var types: [String: Int64] = [:]
        let measuring = job.node != nil
        let typed = job.node?.kind == .temporary
        let looking = job.mode != .opaque && job.mode != .browserClone && job.mode != .artifact
        let seeking = looking || job.mode == .artifact

        // 工作树在读到 .git 时才认出来，因此先把大小记在局部，最后再决定归给谁。
        var targets: [EraseTarget] = []
        let complete = reader.read(job.path, expecting: job.children, verifying: eraseChecks != nil) { name, entry in
            if eraseChecks != nil { targets.append(EraseTarget(name: String(cString: name), entry: entry)) }
            newest = max(newest, entry.modified)
            switch entry.kind {
            case .directory:
                let name = String(cString: name)
                if seeking {
                    if name == ".git" { gitFolder = true }
                    if name == "objects" || name == "refs" { bareFolders += 1 }
                }
                directories.append((name, entry.children))
            case .file:
                files += 1
                if seeking {
                    if looking { markers.formUnion(Markers(file: name)) }
                    if strcmp(name, ".git") == 0 { gitFile = true } else if strcmp(name, "HEAD") == 0 { hasHead = true }
                }
                guard measuring || gitFile || looking else { return }
                size += entry.allocated
                if typed, entry.allocated >= Self.preciseSize, let dot = strrchr(name, Int32(UInt8(ascii: "."))), dot != name {
                    types[String(cString: dot + 1).lowercased(), default: 0] += entry.allocated
                }
                if entry.links > 1 {
                    // 同时又是克隆的硬链接极少见，按不能释放算，宁可少报。
                    let bytes = entry.cloneRefs > 1 ? 0 : entry.allocated
                    shared[ShareKey(id: entry.fileID, hardLink: true), default: Share(bytes: bytes, count: 0, total: entry.links)].count += 1
                } else if entry.cloneRefs > 1 {
                    shared[ShareKey(id: entry.cloneID, hardLink: false), default: Share(bytes: entry.allocated, count: 0, total: entry.cloneRefs)].count += 1
                } else if entry.mayShare, measuring, entry.allocated >= Self.preciseSize {
                    exclusive += DirectoryReader.privateSize(job.path + "/" + String(cString: name)) ?? 0
                } else {
                    exclusive += entry.allocated
                }
            case .other:
                // .git 也可能是指向别处的符号链接。
                if seeking, strcmp(name, ".git") == 0 { gitFile = true }
            }
        }

        if complete { eraseChecks?.record(targets, at: job.path) }
        // Swift 包管理器自己的下载镜像，不是谁的仓库。
        let mirror = job.mode == .artifact && job.node?.label == ".build" && job.path.hasPrefix(job.node!.path + "/repositories/")
        let bare = hasHead && bareFolders == 2 && !gitFolder && !gitFile && !mirror
        if job.mode == .artifact, gitFolder || gitFile || bare, let node = job.node {
            let style: Repository.Style = bare ? .bare : gitFile && Self.isLinkedWorktree(job.path) ? .linked : .standalone
            node.lock.withLock { node.repositories.append((job.path, style)) }
        }
        if gitFolder || bare { noteLoans(bare ? job.path : job.path + "/.git", owner: job.path) }

        var node = job.node, repository = job.repository, created = false
        if looking, bare {
            repository = job.path
            if let node { node.lock.withLock { node.repositories.append((job.path, .bare)) } }
        } else if looking, gitFolder || gitFile {
            let linked = gitFile && !gitFolder && Self.isLinkedWorktree(job.path)
            // 既不是文件夹也不是工作树的，是子模块。
            if gitFolder || linked || node != nil {
                repository = job.path
                if node == nil, linked {
                    node = makeNode(job.path, .worktree, (job.path as NSString).lastPathComponent)
                    created = true
                }
                if let node { node.lock.withLock { node.repositories.append((job.path, linked ? .linked : .standalone)) } }
                condition.withLock { stats.projects += 1 }
            }
        }

        var next: [Job] = []
        for (name, children) in directories {
            if looking, bare {
                if let node { next.append(Job(path: job.path + "/" + name, node: node, mode: .opaque, repository: repository, children: children)) }
                continue
            }
            guard var child = follow(name, job: job, node: node, repository: repository, markers: markers) else { continue }
            child.children = children
            next.append(child)
        }
        // 先登记子任务再结束当前目录，否则计数可能提前归零。
        for child in next {
            if let owner = child.node { owner.lock.withLock { owner.pending += 1 } }
        }
        if let node {
            node.lock.withLock {
                node.files += files
                if repository == nil { node.loose += files }
                node.types.merge(types, uniquingKeysWith: +)
                node.size += size
                node.exclusive += exclusive
                node.newest = max(node.newest, newest)
                if !complete { node.unreadable += 1 }
                for (key, share) in shared {
                    if node.shared[key] == nil { node.shared[key] = share } else { node.shared[key]!.count += share.count }
                }
                if created { node.pending += 1 }
            }
            finish(node)
        }
        return (files, complete, next)
    }

    private func follow(_ name: String, job: Job, node: Node?, repository: String?, markers: Markers) -> Job? {
        let path = job.path + "/" + name
        switch job.mode {
        case .opaque, .opaqueFile, .browserClone:
            return Job(path: path, node: node, mode: job.mode, repository: repository)
        case .artifact:
            return Job(path: path, node: node, mode: name == ".git" ? .opaque : .artifact, repository: repository)
        case .temporaryRoot:
            guard ownedByUser(path) else { return nil }
            return Job(path: path, node: makeNode(path, .temporary, name))
        case .userTemporary:
            guard Places.isKnownTemporary(name) else { return nil }
            let node = makeNode(path, .temporary, name)
            node.leftover = Places.isToolLeftover(name)
            return Job(path: path, node: node)
        case .browserClones:
            // 第一层是「应用标识.code_sign_clone」，第二层才是一份份副本。
            guard name.hasSuffix(".code_sign_clone") else { return nil }
            return Job(path: path, node: makeNode(path, .browserClone, String(name.dropLast(16))), mode: .browserClone)
        case .home:
            if name.hasPrefix(".") ? !Places.agentFolders.contains(name) : Places.skippedInHome.contains(name) { return nil }
            if Places.protected.contains(name), !options.includeProtected { return nil }
        case .normal:
            let home = Self.canonical(options.home)
            if path == home + "/.codex/archived_sessions" || path == home + "/.codex/packages/app-server-daemon/releases" {
                return nil
            }
        }
        if name == ".git" { return node == nil ? nil : Job(path: path, node: node, mode: .opaque, repository: repository) }
        if Places.isArtifact(name, markers: markers) {
            return Job(path: path, node: makeNode(path, .artifact, name, parent: node, repository: repository), mode: .artifact)
        }
        guard node == nil else { return Job(path: path, node: node, repository: repository) }
        if name == "node_modules" || Places.packages.contains(where: name.hasSuffix) { return nil }
        // 仓库自己的 tmp 目录是项目内容，不算临时文件夹。
        if repository == nil, Places.scratchNames.contains(name) { return Job(path: path, mode: .temporaryRoot) }
        return Job(path: path, repository: repository)
    }

    private func ownedByUser(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_uid == getuid()
    }

    static func isLinkedWorktree(_ path: String) -> Bool {
        guard let folder = gitFolder(of: path) else { return false }
        // 工作树里的子模块路径也带 worktrees，只看这个词会认错。记录已经不在的，按工作树处理并报告读不出。
        return ((folder as NSString).deletingLastPathComponent as NSString).lastPathComponent == "worktrees"
            && (access(folder + "/commondir", F_OK) == 0 || access(folder, F_OK) != 0)
    }

    /// .git 是文件时，它指向的实际位置。
    static func gitFolder(of path: String) -> String? {
        guard let text = try? String(contentsOfFile: path + "/.git", encoding: .utf8), text.hasPrefix("gitdir:") else { return nil }
        let target = text.dropFirst(7).trimmingCharacters(in: .whitespacesAndNewlines)
        return Self.canonical(target.hasPrefix("/") ? target : path + "/" + target)
    }

    static func alternates(in gitDir: String) -> [String] {
        guard let text = try? String(contentsOfFile: gitDir + "/objects/info/alternates", encoding: .utf8) else { return [] }
        return text.split(whereSeparator: \.isNewline).compactMap { raw in
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { return nil }
            return Self.canonical(line.hasPrefix("/") ? line : gitDir + "/objects/" + line)
        }
    }

    private func noteLoans(_ folder: String, owner: String) {
        let lenders = Self.alternates(in: folder)
        guard !lenders.isEmpty else { return }
        condition.withLock { loans += lenders.map { ($0, owner) } }
    }

    /// 里层的依赖目录有要留的内容，外层就不能整个移走。Git 把依赖目录整个忽略，光看外层是看不出来的。
    private func holdParents() {
        for node in nodes {
            guard node.kind == .artifact, let child = node.item, let parent = node.parent, var outer = parent.item, outer.verdict != nil else { continue }
            let extra = child.reasons.filter(\.mattersOutside)
            guard !extra.isEmpty else { continue }
            outer.reasons = Judge.merge(outer.reasons + extra)
            outer.verdict = Judge.verdict(outer.reasons)
            outer.zombieWorktree = nil
            parent.item = outer
            onEvent(.item(outer))
        }
    }

    /// 全部扫完才知道谁借用了谁。
    private func holdLenders() {
        guard !loans.isEmpty else { return }
        var itemsByPath: [String: Node] = [:]
        itemsByPath.reserveCapacity(nodes.count)
        for node in nodes {
            if node.item != nil { itemsByPath[node.path] = node }
        }
        var held: Set<Int> = []
        for loan in loans {
            var folder = loan.lender
            while folder.count > 1 {
                let parent = (folder as NSString).deletingLastPathComponent
                if parent == folder { break }
                folder = parent
                guard let node = itemsByPath[folder], var item = node.item, item.verdict != nil,
                      loan.borrower != item.path, !loan.borrower.hasPrefix(item.path + "/"),
                      held.insert(node.id).inserted else { continue }
                item.reasons = [.lendsObjects] + item.reasons.filter { $0.verdict != .safe }
                if item.verdict != .inUse { item.verdict = .keep }
                item.zombieWorktree = nil
                node.item = item
                onEvent(.item(item))
            }
        }
    }

    // MARK: - 结论

    private func finish(_ node: Node) {
        let measured = node.lock.withLock {
            node.pending -= 1
            return node.pending == 0
        }
        guard measured else { return }
        // 只被这一项引用的共享数据，删掉就能释放；其余等全部扫完再分。
        for (key, share) in node.shared where share.count >= share.total {
            node.exclusive += share.bytes
            node.shared[key] = nil
        }
        var item = Item(id: node.id, path: node.path, kind: node.kind, label: node.label, parent: node.parent?.id)
        item.freed = node.exclusive
        item.size = node.size
        item.files = node.files
        item.inode = Identity(node.path)?.inode ?? 0
        item.modified = node.newest > 0 ? Date(timeIntervalSince1970: TimeInterval(node.newest)) : nil
        if let main = node.types.max(by: { $0.value < $1.value }), main.value * 2 > node.size { item.mainType = main.key }
        node.item = item
        // 读不了的文件夹大小也是 0，不能当成空的放过。
        guard item.size > 0 || node.unreadable > 0 || !node.repositories.isEmpty else { return }
        onEvent(.item(item))
        checks.addOperation { [self] in conclude(node) }
    }

    private func conclude(_ node: Node) {
        context.wait()
        guard !cancelled.load(ordering: .relaxed) else { return }
        GitSessions.bind(gitSession) { concludeBound(node) }
    }

    private func concludeBound(_ node: Node) {
        guard !cancelled.load(ordering: .relaxed), !gitSession.isCancelled else { return }
        guard var item = node.item else { return }
        var facts = Judge.Facts(kind: node.kind)
        facts.unreadable = node.unreadable
        facts.costly = node.costly
        facts.sharedModelBlobs = node.sharedModelBlobs
        facts.leftover = node.leftover
        facts.loose = node.loose
        if let modified = item.modified { facts.age = -modified.timeIntervalSinceNow }
        if node.kind == .browserClone {
            facts.usedBy = activity.runningBrowser(node.path)
        } else {
            facts.usedBy = activity.user(of: node.path)
            // 有程序在项目里工作时，抽走它的依赖会让任务中途失败。
            if facts.usedBy == nil, node.kind == .artifact, let repository = node.repository { facts.usedBy = activity.worker(in: repository) }
        }
        if cancelled.load(ordering: .relaxed) || gitSession.isCancelled { return }
        if GitInspector.shared != nil {
            facts.repositories = node.repositories.map { gitLookup.inspect($0.path, style: $0.style) }
            if cancelled.load(ordering: .relaxed) || gitSession.isCancelled { return }
            if node.kind == .artifact, let repository = node.repository { facts.tracked = gitLookup.hasTrackedFiles(node.path, in: repository) }
        } else {
            // 没有 Git 就无从证明，仓库里的产物也一样。
            facts.tracked = node.kind == .artifact && node.repository != nil
            facts.repositories = node.repositories.map {
                var repository = Repository(path: $0.path)
                repository.failed = true
                return repository
            }
        }
        item.repositories = facts.repositories
        item.agent = agent(of: node.path)
        item.reasons = Judge.reasons(facts)
        item.verdict = Judge.verdict(item.reasons)
        item.zombieWorktree = Judge.zombieWorktree(facts, modified: item.modified)
        node.item = item
        onEvent(.item(item))
    }

    private func agent(of path: String) -> Agent? {
        if path.contains("/.claude/") || path.hasPrefix("/private/tmp/claude-") { return .claude }
        if path.contains("/.codex/") { return .codex }
        if path.contains("/orca/workspaces/") { return .orca }
        return sessionIndex[path] ?? sessions[path]
    }

    private static func indexSessions(_ sessions: [String: Agent]) -> [String: Agent] {
        var index: [String: Agent] = [:]
        for (folder, agent) in sessions {
            var current = folder
            while current.count > 1 {
                if index[current] == nil { index[current] = agent }
                let parent = (current as NSString).deletingLastPathComponent
                if parent == current { break }
                current = parent
            }
        }
        return index
    }

    /// 几项共享同一份数据时，记下要一起删哪些才会释放。还有别处引用的，永远不计入。
    private func shareOut() -> [SharedBundle] {
        var owners: [ShareKey: (bytes: Int64, count: UInt32, total: UInt32, nodes: [Int])] = [:]
        for node in nodes {
            for (key, share) in node.shared {
                owners[key, default: (share.bytes, 0, share.total, [])].count += share.count
                owners[key]!.nodes.append(node.id)
            }
        }
        var bundles: [[Int]: Int64] = [:]
        for owner in owners.values where owner.count >= owner.total && owner.bytes > 0 { bundles[owner.nodes, default: 0] += owner.bytes }
        return bundles.map { SharedBundle(items: $0.key, bytes: $0.value) }.sorted { $0.bytes > $1.bytes }
    }
}
