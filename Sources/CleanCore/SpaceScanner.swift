import Darwin
import Foundation
import Synchronization

/// Where the space goes: folder sizes for the home folder and Applications.
/// Entries carry no verdict, so nothing in this result can be selected or cleaned.
public struct SpaceResult: Codable, Sendable {
    /// Key for the first level, where the home folder’s contents sit next to Applications.
    public static let top = ""

    public var home: String
    public var total: Int64
    public var files: Int
    /// Entries above the size floor plus everything that couldn’t be counted, largest first.
    public var children: [String: [Item]]
    public var stats: ScanStats
    public var fullDiskAccess: Bool
    /// Desktop, Documents, and Downloads were left out because the user hasn’t turned them on.
    public var skippedProtected: Bool

    public init(home: String, total: Int64, files: Int = 0, children: [String: [Item]], stats: ScanStats = ScanStats(), fullDiskAccess: Bool = true, skippedProtected: Bool = false) {
        self.home = home
        self.total = total
        self.files = files
        self.children = children
        self.stats = stats
        self.fullDiskAccess = fullDiskAccess
        self.skippedProtected = skippedProtected
    }

    /// The folder that lists `path`. Home itself is never listed, so its contents belong to the first level.
    public func parent(of path: String) -> String {
        let folder = (path as NSString).deletingLastPathComponent
        return folder == home || !folder.hasPrefix(home + "/") && children[folder] == nil ? Self.top : folder
    }

    /// Drops something that has just been cleaned and takes its size off every folder above it.
    public mutating func remove(_ path: String) {
        var folder = parent(of: path)
        guard let gone = children[folder]?.first(where: { $0.path == path }) else { return }
        children[folder]?.removeAll { $0.path == path }
        for key in children.keys where key == path || key.hasPrefix(path + "/") { children[key] = nil }
        while folder != Self.top {
            let above = parent(of: folder)
            if let index = children[above]?.firstIndex(where: { $0.path == folder }) {
                children[above]?[index].size -= gone.size
                children[above]?[index].files -= gone.files
            }
            children[above]?.sort { ($0.size, $1.path) > ($1.size, $0.path) }
            folder = above
        }
        total -= gone.size
        files -= gone.files
    }
}

/// Measures every folder in the home folder and Applications. Strictly read-only.
public final class SpaceScanner: @unchecked Sendable {
    /// Without Full Disk Access, macOS interrupts with a permission prompt for each of these.
    static let promptingPaths = [
        "Library/Containers", "Library/Group Containers", "Library/Daemon Containers",
        "Library/Calendars", "Library/Reminders", "Library/Contacts", "Library/Photos",
        "Library/Mobile Documents", "Library/CloudStorage",
        "Library/Application Support/AddressBook", "Library/Application Support/CloudDocs", "Library/Application Support/FileProvider",
        "Music/Music",
    ]
    private static let promptingPackages = [".photoslibrary", ".musiclibrary", ".tvlibrary"]
    private static let batch = 32

    /// Touched only by the worker that reads the folder, then by `run` once every worker has finished.
    private final class Node {
        let name: String
        let parent: Node?
        let depth: Int
        /// Inside an app, a photo library, or `.git`: counted, but never listed.
        let hidden: Bool
        let opaque: Bool
        var denied = false
        var size: Int64 = 0
        var files = 0
        var newest = 0
        var large: [(name: String, size: Int64, modified: Int)] = []

        init(name: String, parent: Node?) {
            self.name = name
            self.parent = parent
            depth = parent.map { $0.depth + 1 } ?? 0
            hidden = parent.map { $0.hidden || $0.opaque } ?? false
            opaque = parent != nil && (name == ".git" || SafetyPolicy.isPackageName(name))
        }

        var path: String { parent.map { $0.path + "/" + name } ?? name }
    }

    private typealias Job = (path: String, node: Node, expected: Int?)

    private let options: ScanOptions
    private let applications: String
    private let floor: Int64
    private let fullDiskAccess: Bool
    private let onEvent: @Sendable (ScanEvent) -> Void
    private let cancelled = Atomic(false)
    private let condition = NSCondition()
    // Guarded by `condition`.
    private var stack: [Job] = []
    private var busy = 0
    private var nodes: [Node] = []
    private var linked: Set<UInt64> = []
    private var clones: Set<UInt64> = []
    private var stats = ScanStats()
    private let started = DispatchTime.now()

    public init(
        options: ScanOptions = ScanOptions(),
        applications: String = "/Applications",
        floor: Int64 = 10_000_000,
        fullDiskAccess: Bool? = nil,
        onEvent: @escaping @Sendable (ScanEvent) -> Void = { _ in }
    ) {
        self.options = options
        self.applications = applications
        self.floor = max(1, floor)
        self.fullDiskAccess = fullDiskAccess ?? Self.hasFullDiskAccess(home: options.home)
        self.onEvent = onEvent
    }

    /// Opening this file succeeds only with Full Disk Access, and never triggers a prompt.
    public static func hasFullDiskAccess(home: String = NSHomeDirectory()) -> Bool {
        let fd = open(home + "/Library/Application Support/com.apple.TCC/TCC.db", O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return false }
        close(fd)
        return true
    }

    public func cancel() {
        condition.withLock {
            cancelled.store(true, ordering: .relaxed)
            condition.broadcast()
        }
    }

    /// Returns nil when cancelled.
    public func run() -> SpaceResult? {
        setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_PROCESS, IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        let home = Scanner.canonical(options.home), applications = Scanner.canonical(applications)
        var blocked: Set<String> = []
        if !options.includeProtected { blocked.formUnion(Places.protected.map { home + "/" + $0 }) }
        if !fullDiskAccess { blocked.formUnion(Self.promptingPaths.map { home + "/" + $0 }) }

        for root in [home, applications] where Identity(root)?.isDirectory == true {
            stack.append((root, Node(name: root, parent: nil), nil))
        }
        nodes = stack.map(\.node)

        let workers = DispatchGroup()
        for _ in 0..<options.threads {
            workers.enter()
            let thread = Thread { [self] in
                walk(blocked: blocked)
                workers.leave()
            }
            thread.qualityOfService = .userInitiated
            thread.start()
        }
        while workers.wait(timeout: .now() + .milliseconds(100)) == .timedOut { onEvent(.progress(snapshot())) }
        guard !cancelled.load(ordering: .relaxed) else { return nil }
        return collect(home: home)
    }

    private func snapshot() -> ScanStats {
        condition.withLock {
            stats.seconds = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1e9
            return stats
        }
    }

    // MARK: - Walking

    private func walk(blocked: Set<String>) {
        let reader = DirectoryReader()
        while let jobs = take() {
            var found: [Job] = [], skipped: [Node] = []
            var links: [(node: Node, id: UInt64, bytes: Int64, hardLink: Bool)] = []
            var files = 0, unreadable = 0
            for job in jobs {
                if cancelled.load(ordering: .relaxed) { break }
                let node = job.node
                var seen = 0
                let complete = reader.read(job.path, expecting: job.expected) { ptr, entry in
                    seen += 1
                    switch entry.kind {
                    case .directory:
                        let name = String(cString: ptr)
                        if name == "." || name == ".." { return }
                        let child = Node(name: name, parent: node), path = job.path + "/" + name
                        if blocked.contains(path) || !fullDiskAccess && child.opaque && Self.promptingPackages.contains(where: name.lowercased().hasSuffix) {
                            child.denied = true
                            skipped.append(child)
                        } else {
                            found.append((path, child, entry.children))
                        }
                    case .file:
                        node.files += 1
                        node.newest = max(node.newest, entry.modified)
                        if entry.links > 1 {
                            // Hard links (and cloned hard links) take space once; count the first name only.
                            let bytes = entry.cloneRefs > 1 ? 0 : entry.allocated
                            links.append((node, entry.fileID, bytes, true))
                        } else if entry.cloneRefs > 1 {
                            links.append((node, entry.cloneID, entry.allocated, false))
                        } else {
                            node.size += entry.allocated
                        }
                        if entry.allocated >= floor, !node.hidden, !node.opaque {
                            node.large.append((String(cString: ptr), entry.allocated, entry.modified))
                        }
                    case .other:
                        break
                    }
                }
                files += node.files
                if !complete, seen == 0, !Self.opens(job.path) {
                    node.denied = true
                    unreadable += 1
                }
            }
            finish(jobs.count, found, skipped, links, files: files, unreadable: unreadable)
        }
    }

    private static func opens(_ path: String) -> Bool {
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        close(fd)
        return true
    }

    private func take() -> [Job]? {
        condition.lock()
        defer { condition.unlock() }
        while stack.isEmpty, busy > 0, !cancelled.load(ordering: .relaxed) { condition.wait() }
        guard !stack.isEmpty, !cancelled.load(ordering: .relaxed) else {
            condition.broadcast()
            return nil
        }
        busy += 1
        // Leave enough for the other workers while the tree is still narrow.
        let count = min(Self.batch, max(1, stack.count / options.threads))
        defer { stack.removeLast(count) }
        return Array(stack.suffix(count))
    }

    private func finish(_ read: Int, _ found: [Job], _ skipped: [Node], _ links: [(node: Node, id: UInt64, bytes: Int64, hardLink: Bool)], files: Int, unreadable: Int) {
        condition.withLock {
            busy -= 1
            stack.append(contentsOf: found)
            nodes.append(contentsOf: found.map(\.node))
            nodes.append(contentsOf: skipped)
            // A file with several names or APFS clones takes up space once, so only the first copy counts.
            for link in links {
                if link.hardLink {
                    if linked.insert(link.id).inserted { link.node.size += link.bytes }
                } else if clones.insert(link.id).inserted {
                    link.node.size += link.bytes
                }
            }
            stats.files += files
            stats.directories += read
            stats.unreadable += unreadable
            condition.broadcast()
        }
    }

    // MARK: - Adding up

    private func collect(home: String) -> SpaceResult {
        for node in nodes.sorted(by: { $0.depth > $1.depth }) {
            guard let parent = node.parent else { continue }
            parent.size += node.size
            parent.files += node.files
            parent.newest = max(parent.newest, node.newest)
        }

        var children: [String: [Item]] = [:], id = 0
        func add(_ item: Item, to folder: String) {
            children[folder == home ? SpaceResult.top : folder, default: []].append(item)
            id += 1
        }
        for node in nodes where !node.hidden {
            let path = node.path
            if path != home, node.denied || node.size >= floor {
                var item = Item(id: id, path: path, kind: .folderItem, label: (path as NSString).lastPathComponent, size: node.size, files: node.files)
                item.modified = node.newest > 0 ? Date(timeIntervalSince1970: TimeInterval(node.newest)) : nil
                item.reasons = node.denied ? [.notCounted] : []
                add(item, to: node.parent?.path ?? SpaceResult.top)
            }
            for file in node.large {
                let type = (file.name as NSString).pathExtension.lowercased()
                var item = Item(id: id, path: path + "/" + file.name, kind: .folderItem, label: file.name, size: file.size, files: 1)
                item.modified = Date(timeIntervalSince1970: TimeInterval(file.modified))
                item.mainType = type.isEmpty ? nil : type
                item.fileKind = FileCategory.categorize(extension: type)
                add(item, to: path)
            }
        }
        for key in children.keys { children[key]!.sort { ($0.size, $1.path) > ($1.size, $0.path) } }

        let roots = nodes.filter { $0.parent == nil }
        return SpaceResult(
            home: home,
            total: roots.reduce(0) { $0 + $1.size },
            files: roots.reduce(0) { $0 + $1.files },
            children: children,
            stats: snapshot(),
            fullDiskAccess: fullDiskAccess,
            skippedProtected: !options.includeProtected
        )
    }
}
