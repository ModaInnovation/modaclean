import Darwin
import Foundation
import Synchronization

/// Scans one or more user-chosen folders (including external drives) to surface both:
/// (a) Git repositories, linked worktrees, and rebuildable dev artifacts (with full safety checks), and
/// (b) top space-consuming folders and large files for proportional treemap and drill-down browsing.
public final class CustomFolderScanner: @unchecked Sendable {
    private static let childMinBytes: Int64 = 1_000_000
    private static let maxChildrenPerDir = 200

    private final class DirNode {
        let path: String
        let parentPath: String?
        let isRoot: Bool
        let isPackage: Bool
        let isArtifact: Bool
        let artifactLabel: String?
        let repositoryRoot: String?
        let repoStyle: Repository.Style?
        let isLinkedWorktree: Bool
        var size: Int64 = 0
        var freed: Int64 = 0
        var files: Int = 0
        var newest: Int = 0
        var unreadable: Int = 0
        var childDirs: [DirNode] = []
        var directFiles: [Item] = []

        init(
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

    private let roots: [String]
    private let options: ScanOptions
    private let support: String
    private let onEvent: @Sendable (ScanEvent) -> Void
    private let cancelled = Atomic(false)
    private var nextID = 0
    private var stats = ScanStats()
    private let started = DispatchTime.now()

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
    }

    public func cancel() {
        cancelled.store(true, ordering: .relaxed)
    }

    /// Validates a user-provided folder path before scanning.
    public static func validateRoot(_ rawPath: String, home: String, support: String) throws -> String {
        guard Identity(rawPath) != nil else { throw CustomFolderError.notFound(rawPath) }
        let canonical = Scanner.canonical(rawPath)
        guard !canonical.isEmpty else { throw CustomFolderError.notFound(rawPath) }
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
        let reader = DirectoryReader()

        var allItems: [Item] = []
        var childrenByDirectory: [String: [Item]] = [:]
        var specialItemsByPath: [String: Item] = [:]
        var dirItemsByPath: [String: Item] = [:]

        for rootPath in validatedRoots {
            if isCancelled { return nil }
            guard let rootDevice = Identity(rootPath)?.device else { continue }
            guard let rootNode = scanDirectory(
                path: rootPath,
                parentPath: nil,
                isRoot: true,
                rootDevice: rootDevice,
                enclosingRepo: nil,
                isArtifact: false,
                artifactLabel: nil,
                reader: reader
            ) else {
                return nil
            }
            rollup(rootNode)
            buildItems(
                from: rootNode,
                activity: activity,
                childrenByDirectory: &childrenByDirectory,
                specialItemsByPath: &specialItemsByPath,
                dirItemsByPath: &dirItemsByPath
            )
            if let rootChildren = childrenByDirectory[rootPath] {
                allItems.append(contentsOf: rootChildren)
            }
        }
        guard !isCancelled else { return nil }

        // Ensure all detected Git repos, worktrees, and dev artifacts are included in `items` (deduplicated by path).
        var itemPaths = Set(allItems.map(\.path))
        for (path, special) in specialItemsByPath.sorted(by: { $0.value.size > $1.value.size }) {
            if itemPaths.insert(path).inserted {
                allItems.append(special)
            } else if let idx = allItems.firstIndex(where: { $0.path == path }) {
                allItems[idx] = special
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

    private var isCancelled: Bool { cancelled.load(ordering: .relaxed) }

    private func snapshot() -> ScanStats {
        var copy = stats
        copy.seconds = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1e9
        return copy
    }

    private func allocID() -> Int {
        defer { nextID += 1 }
        return nextID
    }

    // MARK: - Recursive Walk

    private func scanDirectory(
        path: String,
        parentPath: String?,
        isRoot: Bool,
        rootDevice: dev_t,
        enclosingRepo: String?,
        isArtifact: Bool,
        artifactLabel: String?,
        reader: DirectoryReader
    ) -> DirNode? {
        if isCancelled { return nil }
        guard let dirID = Identity(path), !dirID.isSymlink, dirID.isDirectory, dirID.device == rootDevice else {
            return nil
        }
        let dirName = (path as NSString).lastPathComponent
        let isPackage = !isRoot && SafetyPolicy.isPackageName(dirName)
        stats.directories += 1
        if stats.directories % 256 == 0 {
            onEvent(.progress(snapshot()))
        }

        if isPackage {
            // Never expose internal files of .app / .photoslibrary / .xcodeproj / etc.; measure as opaque leaf.
            let measured = MacJunkScanner.measureTree(path, rootDevice: rootDevice, reader: reader) { isCancelled }
            stats.files += measured.files
            stats.directories += max(0, measured.directories - 1)
            stats.unreadable += measured.unreadable
            let node = DirNode(path: path, parentPath: parentPath, isPackage: true)
            node.size = measured.size
            node.freed = measured.freed
            node.files = measured.files
            node.newest = measured.newest
            node.unreadable = measured.unreadable
            return node
        }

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

        let complete = reader.read(path) { ptr, entry in
            newest = max(newest, entry.modified)
            switch entry.kind {
            case .directory:
                let name = String(cString: ptr)
                if name == "." || name == ".." { return }
                if !isArtifact {
                    if name == ".git" { gitFolder = true }
                    if name == "objects" || name == "refs" { bareFolders += 1 }
                }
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
                if !isArtifact {
                    markers.formUnion(Markers(file: ptr))
                    if strcmp(ptr, ".git") == 0 { gitFile = true } else if strcmp(ptr, "HEAD") == 0 { hasHead = true }
                }
                if !isArtifact && (entry.allocated >= Self.childMinBytes || entry.allocated >= options.largeMinBytes) {
                    let filePath = path + "/" + name
                    if let fID = Identity(filePath), !fID.isSymlink, fID.isRegularFile, fID.device == rootDevice {
                        let ext = (name as NSString).pathExtension.lowercased()
                        let isLarge = entry.allocated >= options.largeMinBytes
                        directFileItems.append(
                            Item(
                                id: allocID(),
                                path: filePath,
                                kind: isLarge ? .largeFile : .folderItem,
                                label: name,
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
                if !isArtifact && strcmp(ptr, ".git") == 0 { gitFile = true }
            }
        }

        let isBare = !isArtifact && hasHead && bareFolders == 2 && !gitFolder && !gitFile
        let isLinked = !isArtifact && gitFile && !gitFolder && Scanner.isLinkedWorktree(path)
        var repoStyle: Repository.Style?
        var activeRepo = enclosingRepo
        if !isArtifact {
            if isBare {
                repoStyle = .bare
                activeRepo = path
                stats.projects += 1
            } else if gitFolder {
                repoStyle = .standalone
                activeRepo = path
                stats.projects += 1
            } else if isLinked {
                repoStyle = .linked
                activeRepo = path
                stats.projects += 1
            }
        }

        let node = DirNode(
            path: path,
            parentPath: parentPath,
            isRoot: isRoot,
            isArtifact: isArtifact,
            artifactLabel: artifactLabel,
            repositoryRoot: activeRepo,
            repoStyle: repoStyle,
            isLinkedWorktree: isLinked
        )
        node.size = directSize
        node.freed = directFreed
        node.files = directFilesCount
        node.newest = newest
        if !complete { node.unreadable += 1 }
        node.directFiles = directFileItems

        for (name, _) in subdirs {
            if isCancelled { return nil }
            let childPath = path + "/" + name
            // Never cross nested mount points or follow symlinks.
            guard let childID = Identity(childPath), !childID.isSymlink, childID.isDirectory, childID.device == rootDevice else {
                continue
            }
            if name == ".git" || isArtifact || isBare {
                // Measure .git internals, artifact contents, and bare repo contents as opaque size-only.
                let measured = MacJunkScanner.measureTree(childPath, rootDevice: rootDevice, reader: reader) { isCancelled }
                node.size += measured.size
                node.freed += measured.freed
                node.files += measured.files
                node.newest = max(node.newest, measured.newest)
                node.unreadable += measured.unreadable
                stats.files += measured.files
                stats.directories += measured.directories
                stats.unreadable += measured.unreadable
                continue
            }

            let childIsArtifact = Places.isArtifact(name, markers: markers)
            if let child = scanDirectory(
                path: childPath,
                parentPath: path,
                isRoot: false,
                rootDevice: rootDevice,
                enclosingRepo: activeRepo,
                isArtifact: childIsArtifact,
                artifactLabel: childIsArtifact ? name : nil,
                reader: reader
            ) {
                node.childDirs.append(child)
            }
        }

        stats.files += directFilesCount
        if !complete { stats.unreadable += 1 }
        return node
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

    // MARK: - Item Construction

    private func buildItems(
        from node: DirNode,
        activity: Activity,
        childrenByDirectory: inout [String: [Item]],
        specialItemsByPath: inout [String: Item],
        dirItemsByPath: inout [String: Item]
    ) {
        var directChildren: [Item] = node.directFiles

        for child in node.childDirs {
            let item = makeItem(for: child, activity: activity)
            dirItemsByPath[child.path] = item
            if child.isArtifact || child.repoStyle != nil {
                specialItemsByPath[child.path] = item
                onEvent(.item(item))
            }
            if child.size > 0 || child.isArtifact || child.repoStyle != nil || child.unreadable > 0 {
                directChildren.append(item)
            }
            if !child.isPackage && !child.isArtifact {
                buildItems(
                    from: child,
                    activity: activity,
                    childrenByDirectory: &childrenByDirectory,
                    specialItemsByPath: &specialItemsByPath,
                    dirItemsByPath: &dirItemsByPath
                )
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
        childrenByDirectory[node.path] = kept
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
                if let git = GitInspector.shared {
                    facts.tracked = git.hasTrackedFiles(node.path, in: repo)
                } else {
                    facts.tracked = true
                }
            }
            let reasons = Judge.reasons(facts)
            let verdict = Judge.verdict(reasons)
            return Item(
                id: allocID(),
                path: node.path,
                kind: .artifact,
                label: node.artifactLabel ?? name,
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

        if let repoStyle = node.repoStyle {
            var repo: Repository
            if let git = GitInspector.shared {
                repo = git.inspect(node.path, repoStyle)
            } else {
                repo = Repository(path: node.path)
                repo.failed = true
            }

            if repoStyle == .linked {
                var facts = Judge.Facts(kind: .worktree)
                facts.repositories = [repo]
                facts.unreadable = node.unreadable
                facts.usedBy = activity.user(of: node.path)
                if let modified { facts.age = -modified.timeIntervalSinceNow }
                let reasons = Judge.reasons(facts)
                let verdict = Judge.verdict(reasons)
                return Item(
                    id: allocID(),
                    path: node.path,
                    kind: .worktree,
                    label: name,
                    freed: node.freed,
                    size: node.size,
                    files: node.files,
                    inode: idInfo?.inode ?? 0,
                    device: idInfo.map { Int32($0.device) },
                    modified: modified,
                    repositories: [repo],
                    verdict: verdict,
                    reasons: reasons
                )
            } else {
                var facts = Judge.Facts(kind: .temporary)
                facts.repositories = [repo]
                facts.unreadable = node.unreadable
                facts.usedBy = activity.user(of: node.path)
                if let modified { facts.age = -modified.timeIntervalSinceNow }
                let gitReasons = Judge.reasons(facts)
                let gitVerdict = Judge.verdict(gitReasons)
                // Standalone repos in Custom Folder with unsaved work get `.keep` so Rescue-before-Clean is offered;
                // clean repos are `.review` (never auto-selected).
                let finalVerdict: Verdict
                let finalReasons: [Reason]
                if gitVerdict == .inUse || gitVerdict == .keep {
                    finalVerdict = gitVerdict
                    finalReasons = gitReasons
                } else {
                    finalVerdict = .review
                    finalReasons = Judge.merge(gitReasons + [.customFolderEntry])
                }
                return Item(
                    id: allocID(),
                    path: node.path,
                    kind: .folderItem,
                    label: name,
                    freed: node.freed,
                    size: node.size,
                    files: node.files,
                    inode: idInfo?.inode ?? 0,
                    device: idInfo.map { Int32($0.device) },
                    modified: modified,
                    repositories: [repo],
                    verdict: finalVerdict,
                    reasons: finalReasons
                )
            }
        }

        // Plain subdirectory or package bundle.
        return Item(
            id: allocID(),
            path: node.path,
            kind: .folderItem,
            label: name,
            freed: node.freed,
            size: node.size,
            files: node.files,
            inode: idInfo?.inode ?? 0,
            device: idInfo.map { Int32($0.device) },
            modified: modified,
            verdict: .review,
            reasons: [.customFolderEntry]
        )
    }
}
