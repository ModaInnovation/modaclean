import Darwin
import Foundation
import Synchronization

/// Scans one or more user-chosen folders (including external drives) to surface both:
/// (a) Git repositories, linked worktrees, and rebuildable dev artifacts (with full safety checks), and
/// (b) top space-consuming folders and large files for proportional treemap and drill-down browsing.
public final class CustomFolderScanner: @unchecked Sendable {
    private static let childMinBytes: Int64 = 1_000_000
    private static let maxChildrenPerDir = 200

    private struct ShareKey: Hashable {
        var id: UInt64
        var hardLink: Bool
    }

    private final class DirNode {
        let id: Int
        let parentID: Int?
        let path: String
        let parentPath: String?
        let isRoot: Bool
        var isPackage: Bool
        let isArtifact: Bool
        let artifactLabel: String?
        var repositoryRoot: String?
        var repoStyle: Repository.Style?
        var isLinkedWorktree: Bool
        let lock = NSLock()
        var pending = 0
        var size: Int64 = 0
        var freed: Int64 = 0
        var files: Int = 0
        var newest: Int = 0
        var unreadable: Int = 0
        var childDirs: [DirNode] = []
        var directFiles: [Item] = []
        var builtItem: Item?
        var shareCounts: [ShareKey: (bytes: Int64, count: UInt32, total: UInt32)] = [:]
        var opaqueMeasure = false

        init(
            id: Int,
            parentID: Int?,
            path: String,
            parentPath: String?,
            isRoot: Bool = false,
            isPackage: Bool = false,
            isArtifact: Bool = false,
            artifactLabel: String? = nil,
            repositoryRoot: String? = nil,
            repoStyle: Repository.Style? = nil,
            isLinkedWorktree: Bool = false
        ) {
            self.id = id
            self.parentID = parentID
            self.path = path
            self.parentPath = parentPath
            self.isRoot = isRoot
            self.isPackage = isPackage
            self.isArtifact = isArtifact
            self.artifactLabel = artifactLabel
            self.repositoryRoot = repositoryRoot
            self.repoStyle = repoStyle
            self.isLinkedWorktree = isLinkedWorktree
        }
    }

    private struct Job {
        enum Mode { case normal, opaque }
        var path: String
        var node: DirNode?
        var owner: DirNode
        var parent: DirNode?
        var isRoot: Bool
        var home: String
        var rootDevice: dev_t
        var enclosingRepo: String?
        var expected: Int?
        var mode: Mode
    }

    private let roots: [String]
    private let options: ScanOptions
    private let support: String
    private let onEvent: @Sendable (ScanEvent) -> Void
    private let cancelled = Atomic(false)
    private let gitSession = GitSession()
    private let gitLookup = GitLookup()
    private let nextID = Atomic(0)
    private let statsLock = NSLock()
    private var stats = ScanStats()
    private let loansLock = NSLock()
    private var loans: [(lender: String, borrower: String)] = []
    private let started = DispatchTime.now()
    private let condition = NSCondition()
    private var stack: [Job] = []
    private let idle = Atomic(0)
    private let checks = OperationQueue()

    public init(
        roots: [String],
        options: ScanOptions = ScanOptions(),
        support: URL = Cleaner.defaultSupport,
        onEvent: @escaping @Sendable (ScanEvent) -> Void = { _ in }
    ) {
        self.roots = roots
        self.options = options
        self.support = Scanner.canonical(support.path)
        self.onEvent = onEvent
        checks.maxConcurrentOperationCount = 6
        checks.qualityOfService = .userInitiated
    }

    public func cancel() {
        cancelled.store(true, ordering: .relaxed)
        gitSession.cancel()
        condition.withLock { condition.broadcast() }
        checks.cancelAllOperations()
    }

    /// Validates a user-provided folder path before scanning.
    public static func validateRoot(_ rawPath: String, home: String, support: String) throws -> String {
        guard Identity(rawPath) != nil else { throw CustomFolderError.notFound(rawPath) }
        let canonical = Scanner.canonical(rawPath)
        guard !canonical.isEmpty else { throw CustomFolderError.notFound(canonical) }
        if SafetyPolicy.isForbiddenCustomFolder(canonical, home: home, support: support) {
            throw CustomFolderError.systemProtected(canonical)
        }
        guard let id = Identity(canonical) else { throw CustomFolderError.notFound(canonical) }
        guard id.isDirectory else { throw CustomFolderError.notDirectory(canonical) }
        let fd = open(canonical, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw CustomFolderError.unreadable(canonical) }
        close(fd)
        return canonical
    }

    public func run() throws -> CustomFolderScanResult? {
        gitSession.reset()
        gitLookup.reset()
        return try GitSessions.bind(gitSession) { try runBound() }
    }

    private func runBound() throws -> CustomFolderScanResult? {
        setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_PROCESS, IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        let home = Scanner.canonical(options.home)
        var validatedRoots: [String] = []
        var seen: Set<String> = []
        for raw in roots {
            let clean = try Self.validateRoot(raw, home: home, support: support)
            if seen.insert(clean).inserted { validatedRoots.append(clean) }
        }
        guard !validatedRoots.isEmpty else { return nil }

        let activity = Activity.current(runningAppsOverride: options.runningAppsOverride)
        var rootNodes: [DirNode] = []
        var seedJobs: [Job] = []
        loansLock.withLock { loans = [] }
        statsLock.withLock { stats = ScanStats() }
        nextID.store(0, ordering: .relaxed)

        for rootPath in validatedRoots {
            if isCancelled { return nil }
            guard let rootDevice = Identity(rootPath)?.device else { continue }
            let enclosingRepo = Scanner.enclosingRepository(rootPath)
            let rootNode = DirNode(
                id: allocID(),
                parentID: nil,
                path: rootPath,
                parentPath: nil,
                isRoot: true,
                repositoryRoot: enclosingRepo
            )
            rootNode.pending = 1
            rootNodes.append(rootNode)
            seedJobs.append(Job(
                path: rootPath,
                node: rootNode,
                owner: rootNode,
                parent: nil,
                isRoot: true,
                home: home,
                rootDevice: rootDevice,
                enclosingRepo: enclosingRepo,
                expected: nil,
                mode: .normal
            ))
        }
        guard !rootNodes.isEmpty else { return nil }

        condition.withLock { stack = seedJobs.reversed() }
        let walkers = DispatchGroup()
        let threads = max(1, options.threads)
        for _ in 0..<threads {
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
        guard !isCancelled else { return nil }

        prefetchGit(rootNodes: rootNodes)
        checks.waitUntilAllOperationsAreFinished()
        guard !isCancelled else { return nil }

        var allItems: [Item] = []
        var childrenByDirectory: [String: [Item]] = [:]
        var specialItemsByPath: [String: Item] = [:]

        for rootNode in rootNodes {
            if isCancelled { return nil }
            rollup(rootNode)
            buildItems(
                from: rootNode,
                activity: activity,
                childrenByDirectory: &childrenByDirectory,
                specialItemsByPath: &specialItemsByPath
            )
            if isCancelled { return nil }
        }
        guard !isCancelled else { return nil }

        let loanSnapshot = loansLock.withLock { loans }
        holdLenders(
            loans: loanSnapshot,
            childrenByDirectory: &childrenByDirectory,
            specialItemsByPath: &specialItemsByPath
        )
        for rootPath in validatedRoots {
            if let rootChildren = childrenByDirectory[rootPath] {
                allItems.append(contentsOf: rootChildren)
            }
        }

        var itemIndex = Dictionary(allItems.enumerated().map { ($0.element.path, $0.offset) }, uniquingKeysWith: { first, _ in first })
        for (path, special) in specialItemsByPath.sorted(by: { $0.value.size > $1.value.size }) {
            if let idx = itemIndex[path] {
                allItems[idx] = special
            } else {
                itemIndex[path] = allItems.count
                allItems.append(special)
            }
        }
        allItems.sort { ($0.size, $1.path) > ($1.size, $0.path) }

        let finalStats = snapshot()
        onEvent(.progress(finalStats))
        return CustomFolderScanResult(
            roots: validatedRoots,
            items: allItems,
            childrenByDirectory: childrenByDirectory,
            bundles: [],
            stats: finalStats
        )
    }

    private var isCancelled: Bool { cancelled.load(ordering: .relaxed) || gitSession.isCancelled }

    private func snapshot() -> ScanStats {
        statsLock.withLock {
            var copy = stats
            copy.seconds = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1e9
            return copy
        }
    }

    private func allocID() -> Int {
        nextID.add(1, ordering: .relaxed).oldValue
    }

    // MARK: - Concurrent Walk

    private func walk() {
        let reader = DirectoryReader()
        var local: [Job] = []
        var progress = ScanStats()
        while !isCancelled {
            if local.isEmpty {
                guard let job = take() else { return }
                local.append(job)
            }
            visit(local.removeLast(), reader, progress: &progress)
            if local.count > 1, idle.load(ordering: .relaxed) > 0 || progress.directories >= 512 {
                share(&local)
            }
        }
    }

    private func take() -> Job? {
        condition.lock()
        defer { condition.unlock() }
        idle.add(1, ordering: .relaxed)
        while stack.isEmpty {
            if idle.load(ordering: .relaxed) == max(1, options.threads) || isCancelled {
                condition.broadcast()
                return nil
            }
            condition.wait()
        }
        idle.subtract(1, ordering: .relaxed)
        return stack.removeLast()
    }

    private func share(_ local: inout [Job]) {
        condition.lock()
        if idle.load(ordering: .relaxed) > 0 {
            let half = local.count / 2
            stack += local.prefix(half)
            local.removeFirst(half)
            condition.broadcast()
        }
        condition.unlock()
    }

    private func enqueue(_ jobs: [Job]) {
        guard !jobs.isEmpty else { return }
        condition.lock()
        stack.append(contentsOf: jobs)
        condition.broadcast()
        condition.unlock()
    }

    private func visit(_ job: Job, _ reader: DirectoryReader, progress: inout ScanStats) {
        if isCancelled { return }
        if job.mode == .opaque {
            visitOpaque(job, reader, progress: &progress)
            finish(job.owner)
            return
        }
        visitNormal(job, reader, progress: &progress)
        if let node = job.node { finish(node) }
    }

    private func visitOpaque(_ job: Job, _ reader: DirectoryReader, progress: inout ScanStats) {
        let owner = job.owner
        var subdirs: [(name: String, expected: Int?)] = []
        var files = 0
        var size: Int64 = 0
        var freed: Int64 = 0
        var newest = 0
        var unreadable = 0
        var shares: [ShareKey: (bytes: Int64, count: UInt32, total: UInt32)] = [:]

        let complete = reader.read(job.path, expecting: job.expected) { ptr, entry in
            newest = max(newest, entry.modified)
            switch entry.kind {
            case .directory:
                let name = String(cString: ptr)
                if name == "." || name == ".." { return }
                subdirs.append((name, entry.children))
            case .file:
                files += 1
                size += entry.allocated
                if entry.links > 1 {
                    let bytes = entry.cloneRefs > 1 ? 0 : entry.allocated
                    shares[ShareKey(id: entry.fileID, hardLink: true), default: (bytes, 0, entry.links)].count += 1
                } else if entry.cloneRefs > 1 {
                    shares[ShareKey(id: entry.cloneID, hardLink: false), default: (entry.allocated, 0, entry.cloneRefs)].count += 1
                } else if entry.mayShare && entry.allocated >= 1 << 20 {
                    freed += DirectoryReader.privateSize(job.path + "/" + String(cString: ptr)) ?? 0
                } else {
                    freed += entry.allocated
                }
            case .other:
                break
            }
        }
        if !complete { unreadable += 1 }

        owner.lock.withLock {
            owner.opaqueMeasure = true
            owner.files += files
            owner.size += size
            owner.freed += freed
            owner.newest = max(owner.newest, newest)
            owner.unreadable += unreadable
            for (key, share) in shares {
                if owner.shareCounts[key] == nil {
                    owner.shareCounts[key] = share
                } else {
                    owner.shareCounts[key]!.count += share.count
                }
            }
        }

        statsLock.withLock {
            stats.files += files
            stats.directories += 1
            stats.unreadable += unreadable
            if stats.directories % 256 == 0 { onEvent(.progress(snapshotUnlocked())) }
        }

        var next: [Job] = []
        for (name, expected) in subdirs {
            if isCancelled { return }
            let childPath = job.path + "/" + name
            owner.lock.withLock { owner.pending += 1 }
            next.append(Job(
                path: childPath,
                node: nil,
                owner: owner,
                parent: job.parent,
                isRoot: false,
                home: job.home,
                rootDevice: job.rootDevice,
                enclosingRepo: job.enclosingRepo,
                expected: expected,
                mode: .opaque
            ))
        }
        enqueue(next)
        progress.directories += 1
        progress.files += files
    }

    private func visitNormal(_ job: Job, _ reader: DirectoryReader, progress: inout ScanStats) {
        guard let node = job.node else { return }
        let path = job.path
        let dirName = (path as NSString).lastPathComponent
        let isPackage = !job.isRoot && SafetyPolicy.isPackageName(dirName)
        if isPackage {
            node.isPackage = true
            node.repositoryRoot = job.enclosingRepo
            visitOpaque(
                Job(path: path, node: node, owner: node, parent: job.parent, isRoot: false, home: job.home, rootDevice: job.rootDevice, enclosingRepo: job.enclosingRepo, expected: job.expected, mode: .opaque),
                reader,
                progress: &progress
            )
            return
        }

        statsLock.withLock {
            stats.directories += 1
            if stats.directories % 256 == 0 { onEvent(.progress(snapshotUnlocked())) }
        }
        progress.directories += 1

        var subdirs: [(name: String, expected: Int?)] = []
        var markers: Markers = []
        var gitFolder = false
        var gitFile = false
        var hasHead = false
        var bareFolders = 0
        var directSize: Int64 = 0
        var directFreed: Int64 = 0
        var directFilesCount = 0
        var newest = 0
        var directFileItems: [Item] = []

        let complete = reader.read(path, expecting: job.expected) { ptr, entry in
            newest = max(newest, entry.modified)
            switch entry.kind {
            case .directory:
                let name = String(cString: ptr)
                if name == "." || name == ".." { return }
                if name == ".git" { gitFolder = true }
                if name == "objects" || name == "refs" { bareFolders += 1 }
                subdirs.append((name, entry.children))
            case .file:
                let name = String(cString: ptr)
                directFilesCount += 1
                directSize += entry.allocated
                let fileFreed: Int64
                if entry.links > 1 || entry.cloneRefs > 1 {
                    fileFreed = 0
                } else if entry.mayShare && entry.allocated >= 1 << 20 {
                    fileFreed = DirectoryReader.privateSize(path + "/" + name) ?? 0
                } else {
                    fileFreed = entry.allocated
                }
                directFreed += fileFreed
                markers.formUnion(Markers(file: ptr))
                if strcmp(ptr, ".git") == 0 { gitFile = true } else if strcmp(ptr, "HEAD") == 0 { hasHead = true }
                if entry.allocated >= Self.childMinBytes || entry.allocated >= options.largeMinBytes {
                    let filePath = path + "/" + name
                    if let fID = Identity(filePath), !fID.isSymlink, fID.isRegularFile, fID.device == job.rootDevice {
                        let ext = (name as NSString).pathExtension.lowercased()
                        let isLarge = entry.allocated >= options.largeMinBytes
                        directFileItems.append(
                            Item(
                                id: allocID(),
                                path: filePath,
                                kind: isLarge ? .largeFile : .folderItem,
                                label: name,
                                parent: job.isRoot ? nil : node.id,
                                freed: fileFreed,
                                size: entry.allocated,
                                files: 1,
                                inode: fID.inode,
                                device: Int32(fID.device),
                                modified: Date(timeIntervalSince1970: TimeInterval(entry.modified)),
                                accessed: fID.accessed,
                                mainType: ext.isEmpty ? nil : ext,
                                fileKind: FileCategory.categorize(extension: ext),
                                verdict: .review,
                                reasons: isLarge ? [.largeFile] : [.customFolderEntry]
                            )
                        )
                    }
                }
            case .other:
                if strcmp(ptr, ".git") == 0 { gitFile = true }
            }
        }

        let isBare = hasHead && bareFolders == 2 && !gitFolder && !gitFile
        let isLinked = gitFile && !gitFolder && Scanner.isLinkedWorktree(path)
        let gitFileDir = (gitFile && !gitFolder && !isLinked) ? Scanner.gitFolder(of: path) : nil
        let isSubmoduleOrLink = gitFile && !gitFolder && !isLinked && (gitFileDir != nil || Identity(path + "/.git")?.isSymlink == true)
        var repoStyle: Repository.Style?
        var activeRepo = job.enclosingRepo
        if isBare {
            repoStyle = .bare
            activeRepo = path
            statsLock.withLock { stats.projects += 1 }
        } else if gitFolder {
            repoStyle = .standalone
            activeRepo = path
            statsLock.withLock { stats.projects += 1 }
        } else if isLinked {
            repoStyle = .linked
            activeRepo = path
            statsLock.withLock { stats.projects += 1 }
        } else if isSubmoduleOrLink {
            repoStyle = .standalone
            activeRepo = path
            statsLock.withLock { stats.projects += 1 }
        }
        if gitFolder || isBare {
            for lender in Scanner.alternates(in: isBare ? path : path + "/.git") {
                loansLock.withLock { loans.append((lender, path)) }
            }
        } else if let gitFileDir {
            for lender in Scanner.alternates(in: gitFileDir) {
                loansLock.withLock { loans.append((lender, path)) }
            }
        }

        node.repositoryRoot = activeRepo
        node.repoStyle = repoStyle
        node.isLinkedWorktree = isLinked
        node.size = directSize
        node.freed = directFreed
        node.files = directFilesCount
        node.newest = newest
        if !complete { node.unreadable += 1 }
        node.directFiles = directFileItems

        statsLock.withLock {
            stats.files += directFilesCount
            if !complete { stats.unreadable += 1 }
        }

        let childParentID: Int? = job.isRoot ? nil : node.id
        var next: [Job] = []
        for (name, expected) in subdirs {
            if isCancelled { return }
            let childPath = path + "/" + name
            if SafetyPolicy.isDeniedPath(childPath, home: job.home, support: support) {
                continue
            }
            if name == ".git" || isBare {
                node.lock.withLock { node.pending += 1 }
                next.append(Job(
                    path: childPath,
                    node: nil,
                    owner: node,
                    parent: node,
                    isRoot: false,
                    home: job.home,
                    rootDevice: job.rootDevice,
                    enclosingRepo: activeRepo,
                    expected: expected,
                    mode: .opaque
                ))
                continue
            }

            let childIsPackage = SafetyPolicy.isPackageName(name)
            let childIsArtifact = !childIsPackage && Places.isArtifact(name, markers: markers)
            let child = DirNode(
                id: allocID(),
                parentID: childParentID,
                path: childPath,
                parentPath: path,
                isPackage: childIsPackage,
                isArtifact: childIsArtifact,
                artifactLabel: childIsArtifact ? name : nil,
                repositoryRoot: activeRepo
            )
            child.pending = 1
            node.lock.withLock {
                node.pending += 1
                node.childDirs.append(child)
            }
            if childIsPackage || childIsArtifact {
                next.append(Job(
                    path: childPath,
                    node: child,
                    owner: child,
                    parent: node,
                    isRoot: false,
                    home: job.home,
                    rootDevice: job.rootDevice,
                    enclosingRepo: activeRepo,
                    expected: expected,
                    mode: .opaque
                ))
            } else {
                next.append(Job(
                    path: childPath,
                    node: child,
                    owner: child,
                    parent: node,
                    isRoot: false,
                    home: job.home,
                    rootDevice: job.rootDevice,
                    enclosingRepo: activeRepo,
                    expected: expected,
                    mode: .normal
                ))
            }
        }
        enqueue(next)
        progress.files += directFilesCount
    }

    private func finish(_ node: DirNode) {
        let done = node.lock.withLock { () -> Bool in
            node.pending -= 1
            return node.pending == 0
        }
        guard done else { return }
        node.lock.withLock {
            if node.opaqueMeasure {
                for share in node.shareCounts.values where share.count >= share.total {
                    node.freed += share.bytes
                }
                node.shareCounts.removeAll()
            }
        }
    }

    private func snapshotUnlocked() -> ScanStats {
        var copy = stats
        copy.seconds = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1e9
        return copy
    }

    private func rollup(_ node: DirNode) {
        for child in node.childDirs {
            rollup(child)
            node.size += child.size
            node.freed += child.freed
            node.files += child.files
            node.newest = max(node.newest, child.newest)
            node.unreadable += child.unreadable
        }
    }

    private func prefetchGit(rootNodes: [DirNode]) {
        var repos: [(String, Repository.Style)] = []
        var snapshots: Set<String> = []
        func collect(_ node: DirNode) {
            if let style = node.repoStyle {
                repos.append((node.path, style))
                if style != .bare { snapshots.insert(node.path) }
            }
            if let enclosing = node.repositoryRoot { snapshots.insert(enclosing) }
            for child in node.childDirs { collect(child) }
        }
        for root in rootNodes {
            collect(root)
            if let enclosing = root.repositoryRoot { snapshots.insert(enclosing) }
        }
        var seenRepos: Set<String> = []
        for (path, style) in repos where seenRepos.insert(path).inserted {
            checks.addOperation { [self] in
                GitSessions.bind(gitSession) {
                    _ = gitLookup.inspect(path, style: style)
                }
            }
        }
        for path in snapshots {
            checks.addOperation { [self] in
                GitSessions.bind(gitSession) {
                    _ = gitLookup.snapshot(path)
                }
            }
        }
    }

    // MARK: - Bottom-Up Item Construction

    private func buildItems(
        from node: DirNode,
        activity: Activity,
        childrenByDirectory: inout [String: [Item]],
        specialItemsByPath: inout [String: Item]
    ) {
        if isCancelled { return }
        var directChildren: [Item] = []
        for var fileItem in node.directFiles {
            if isCancelled { return }
            if let enclosing = node.repositoryRoot {
                let snap = gitLookup.snapshot(enclosing)
                if isCancelled { return }
                let protection = GitInspector.enclosingProtectionReasons(
                    for: fileItem.path,
                    in: enclosing,
                    snapshot: snap,
                    inspectRepo: { self.gitLookup.inspect($0, style: $1) }
                )
                if !protection.isEmpty {
                    fileItem.verdict = .keep
                    fileItem.reasons = Judge.merge(protection)
                }
            }
            directChildren.append(fileItem)
        }

        for child in node.childDirs {
            if isCancelled { return }
            if !child.isPackage && !child.isArtifact {
                buildItems(
                    from: child,
                    activity: activity,
                    childrenByDirectory: &childrenByDirectory,
                    specialItemsByPath: &specialItemsByPath
                )
            }
            if isCancelled { return }
            let item = makeItem(for: child, activity: activity)
            child.builtItem = item
            if child.isArtifact || child.repoStyle != nil || !item.repositories.isEmpty {
                specialItemsByPath[child.path] = item
                if child.isArtifact || child.repoStyle != nil {
                    onEvent(.item(item))
                }
            }
            if child.size > 0 || child.isArtifact || child.repoStyle != nil || child.unreadable > 0 || !item.repositories.isEmpty {
                directChildren.append(item)
            }
        }

        let sorted = directChildren.sorted { ($0.size, $1.path) > ($1.size, $0.path) }
        var kept: [Item] = []
        for (idx, child) in sorted.enumerated() {
            let isSpecial = child.kind == .artifact || child.kind == .worktree || !child.repositories.isEmpty
            if isSpecial || child.size >= Self.childMinBytes || idx < Self.maxChildrenPerDir {
                kept.append(child)
            }
        }
        // Only populate childrenByDirectory for roots and non-empty subdirectories so empty folders never show a drill-down chevron.
        if node.isRoot || !kept.isEmpty {
            childrenByDirectory[node.path] = kept
        }
    }

    private func makeItem(for node: DirNode, activity: Activity) -> Item {
        let idInfo = Identity(node.path)
        let name = (node.path as NSString).lastPathComponent
        let modified = node.newest > 0 ? Date(timeIntervalSince1970: TimeInterval(node.newest)) : idInfo?.modified

        if node.isArtifact {
            var facts = Judge.Facts(kind: .artifact)
            facts.unreadable = node.unreadable
            if let modified { facts.age = -modified.timeIntervalSinceNow }
            facts.usedBy = activity.user(of: node.path)
            if facts.usedBy == nil, let repo = node.repositoryRoot {
                facts.usedBy = activity.worker(in: repo)
            }
            if let repo = node.repositoryRoot {
                if isCancelled {
                    facts.tracked = true
                } else {
                    facts.tracked = gitLookup.hasTrackedFiles(node.path, in: repo)
                }
            }
            let reasons = Judge.reasons(facts)
            let verdict = Judge.verdict(reasons)
            return Item(
                id: node.id,
                path: node.path,
                kind: .artifact,
                label: node.artifactLabel ?? name,
                parent: node.parentID,
                freed: node.freed,
                size: node.size,
                files: node.files,
                inode: idInfo?.inode ?? 0,
                device: idInfo.map { Int32($0.device) },
                modified: modified,
                verdict: verdict,
                reasons: reasons
            )
        }

        // Gather descendant repositories and severe child reasons (propagated up bottom-up).
        var descendantRepos: [Repository] = []
        var seenRepoPaths: Set<String> = []
        var propagatedReasons: [Reason] = []
        for child in node.childDirs {
            guard let built = child.builtItem else { continue }
            for repo in built.repositories where seenRepoPaths.insert(repo.path).inserted {
                descendantRepos.append(repo)
            }
            if built.kind == .artifact {
                propagatedReasons.append(contentsOf: built.reasons.filter(\.mattersOutside))
            } else {
                for reason in built.reasons {
                    switch reason.verdict {
                    case .inUse, .keep:
                        propagatedReasons.append(reason)
                    case .review:
                        switch reason {
                        case .unreadable, .locked, .ignoredFiles:
                            propagatedReasons.append(reason)
                        default:
                            break
                        }
                    case .safe:
                        break
                    }
                }
            }
        }

        if let repoStyle = node.repoStyle {
            let repo = gitLookup.inspect(node.path, style: repoStyle)
            var allRepos = [repo]
            var localSeen = Set([repo.path])
            for desc in descendantRepos where localSeen.insert(desc.path).inserted {
                allRepos.append(desc)
            }

            if repoStyle == .linked {
                var facts = Judge.Facts(kind: .worktree)
                facts.repositories = [repo]
                facts.unreadable = node.unreadable
                facts.usedBy = activity.user(of: node.path)
                if let modified { facts.age = -modified.timeIntervalSinceNow }
                let reasons = Judge.merge(Judge.reasons(facts) + propagatedReasons)
                let verdict = Judge.verdict(reasons)
                return Item(
                    id: node.id,
                    path: node.path,
                    kind: .worktree,
                    label: name,
                    parent: node.parentID,
                    freed: node.freed,
                    size: node.size,
                    files: node.files,
                    inode: idInfo?.inode ?? 0,
                    device: idInfo.map { Int32($0.device) },
                    modified: modified,
                    repositories: allRepos,
                    verdict: verdict,
                    reasons: reasons,
                    zombieWorktree: propagatedReasons.isEmpty ? Judge.zombieWorktree(facts, modified: modified) : nil
                )
            } else {
                var facts = Judge.Facts(kind: .temporary)
                facts.repositories = [repo]
                facts.unreadable = node.unreadable
                facts.usedBy = activity.user(of: node.path)
                if let modified { facts.age = -modified.timeIntervalSinceNow }
                let combined = Judge.merge(Judge.reasons(facts) + propagatedReasons)
                let combinedVerdict = Judge.verdict(combined)
                let finalVerdict: Verdict
                let finalReasons: [Reason]
                if combinedVerdict == .inUse || combinedVerdict == .keep {
                    finalVerdict = combinedVerdict
                    finalReasons = combined
                } else {
                    finalVerdict = .review
                    finalReasons = Judge.merge(combined + [.customFolderEntry])
                }
                return Item(
                    id: node.id,
                    path: node.path,
                    kind: .folderItem,
                    label: name,
                    parent: node.parentID,
                    freed: node.freed,
                    size: node.size,
                    files: node.files,
                    inode: idInfo?.inode ?? 0,
                    device: idInfo.map { Int32($0.device) },
                    modified: modified,
                    repositories: allRepos,
                    verdict: finalVerdict,
                    reasons: finalReasons
                )
            }
        }

        // Plain subdirectory or package bundle: propagate descendant Git state and check enclosing parent repo.
        var reasons: [Reason] = propagatedReasons
        if let proc = activity.user(of: node.path) {
            reasons.append(.usedBy(proc))
        }
        if node.unreadable > 0 {
            reasons.append(.unreadable(node.unreadable))
        }
        if let enclosing = node.repositoryRoot, enclosing != node.path, !isCancelled {
            let snap = gitLookup.snapshot(enclosing)
            if !isCancelled {
                reasons.append(contentsOf: GitInspector.enclosingProtectionReasons(
                    for: node.path,
                    in: enclosing,
                    snapshot: snap,
                    inspectRepo: { self.gitLookup.inspect($0, style: $1) }
                ))
            }
        }

        let merged = Judge.merge(reasons)
        let verdict: Verdict
        let finalReasons: [Reason]
        if merged.contains(where: { $0.verdict == .inUse }) {
            verdict = .inUse
            finalReasons = merged
        } else if merged.contains(where: { $0.verdict == .keep }) {
            verdict = .keep
            finalReasons = merged
        } else {
            verdict = .review
            finalReasons = Judge.merge(merged + [.customFolderEntry])
        }

        return Item(
            id: node.id,
            path: node.path,
            kind: .folderItem,
            label: name,
            parent: node.parentID,
            freed: node.freed,
            size: node.size,
            files: node.files,
            inode: idInfo?.inode ?? 0,
            device: idInfo.map { Int32($0.device) },
            modified: modified,
            repositories: descendantRepos,
            verdict: verdict,
            reasons: finalReasons
        )
    }

    private static func lenderPaths(from loans: [(lender: String, borrower: String)], items: [Item]) -> Set<String> {
        let candidates = items.filter { $0.verdict != nil }
        guard !loans.isEmpty, !candidates.isEmpty else { return [] }
        let byPath = Dictionary(candidates.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        var held: Set<String> = []
        for loan in loans {
            var folder = loan.lender
            while folder.count > 1 {
                let parent = (folder as NSString).deletingLastPathComponent
                if parent == folder { break }
                folder = parent
                guard let item = byPath[folder],
                      loan.borrower != item.path,
                      !loan.borrower.hasPrefix(item.path + "/") else { continue }
                held.insert(item.path)
            }
        }
        return held
    }

    private static func applyLenderHold(_ item: inout Item) {
        item.reasons = Judge.merge([.lendsObjects] + item.reasons.filter { $0.verdict != .safe && $0 != .customFolderEntry })
        if item.verdict != .inUse { item.verdict = .keep }
        item.zombieWorktree = nil
    }

    private func holdLenders(
        loans: [(lender: String, borrower: String)],
        childrenByDirectory: inout [String: [Item]],
        specialItemsByPath: inout [String: Item]
    ) {
        guard !loans.isEmpty else { return }
        let listed = childrenByDirectory.values.flatMap { $0 } + Array(specialItemsByPath.values)
        let held = Self.lenderPaths(from: loans, items: listed)
        guard !held.isEmpty else { return }
        for dir in Array(childrenByDirectory.keys) {
            guard var list = childrenByDirectory[dir] else { continue }
            var changed = false
            for idx in list.indices where held.contains(list[idx].path) {
                Self.applyLenderHold(&list[idx])
                changed = true
            }
            if changed { childrenByDirectory[dir] = list }
        }
        for path in Array(specialItemsByPath.keys) {
            guard held.contains(path), var item = specialItemsByPath[path] else { continue }
            Self.applyLenderHold(&item)
            specialItemsByPath[path] = item
            onEvent(.item(item))
        }
    }
}
