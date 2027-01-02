import Darwin
import Foundation
import Synchronization

/// Discovers large regular files across the user's home directory above `options.largeMinBytes`.
/// Skips protected folders when disabled (no TCC prompts), `~/Library`, `.git`, `Rescued`,
/// package bundles, symlinks, cloud-only/dataless placeholders, and nested mount points.
public final class LargeFileScanner: @unchecked Sendable {
    private static let alwaysSkippedInHome: Set<String> = ["Library", ".Trash", "Applications"]

    private let options: ScanOptions
    private let support: String
    private let onEvent: @Sendable (ScanEvent) -> Void
    private let condition = NSCondition()
    private var stack: [(path: String, isHomeRoot: Bool, expected: Int?)] = []
    private let idle = Atomic(0)
    private let cancelled = Atomic(false)
    private let gitSession = GitSession()
    private let gitLookup = GitLookup()
    private var stats = ScanStats()
    private var found: [Item] = []
    private var installerNames: [String] = []
    private var collectInstallers = false
    private var downloadsRoot = ""
    private var nextID = 0
    private let started = DispatchTime.now()

    public init(
        options: ScanOptions = ScanOptions(),
        support: URL = Cleaner.defaultSupport,
        onEvent: @escaping @Sendable (ScanEvent) -> Void = { _ in }
    ) {
        self.options = options
        self.support = Scanner.canonical(support.path)
        self.onEvent = onEvent
    }

    public func cancel() {
        cancelled.store(true, ordering: .relaxed)
        gitSession.cancel()
        condition.withLock { condition.broadcast() }
    }

    public func run() -> ScanResult? {
        runWalk(collectInstallers: false)?.large
    }

    /// One Home walk that can also record top-level `~/Downloads` installer names for Mac mode.
    func runWalk(collectInstallers: Bool) -> (large: ScanResult, installerNames: [String])? {
        ScanMetrics.noteHomeWalk()
        gitSession.reset()
        gitLookup.reset()
        self.collectInstallers = collectInstallers
        installerNames = []
        found = []
        nextID = 0
        stats = ScanStats()
        setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_PROCESS, IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        let home = Scanner.canonical(options.home)
        downloadsRoot = home + "/Downloads"
        guard let homeID = Identity(home), homeID.isDirectory else {
            return (ScanResult(items: [], bundles: [], stats: snapshot(), skippedFolders: []), [])
        }
        let homeDevice = homeID.device
        let rescuedPath = support + "/Rescued"
        let floor = max(1, options.largeMinBytes)

        stack = [(home, true, nil)]

        let workers = DispatchGroup()
        for _ in 0..<options.threads {
            workers.enter()
            let thread = Thread { [self] in
                GitSessions.bind(gitSession) {
                    walk(home: home, homeDevice: homeDevice, rescuedPath: rescuedPath, floor: floor)
                }
                workers.leave()
            }
            thread.qualityOfService = .userInitiated
            thread.stackSize = 1 << 20
            thread.start()
        }

        while workers.wait(timeout: .now() + .milliseconds(100)) == .timedOut {
            onEvent(.progress(snapshot()))
        }
        guard !cancelled.load(ordering: .relaxed) else { return nil }

        let collected = condition.withLock { (found.sorted { ($0.size, $1.path) > ($1.size, $0.path) }, installerNames.sorted()) }
        let finalStats = snapshot()
        onEvent(.progress(finalStats))
        let skipped = options.includeProtected ? [] : Places.protected.map { home + "/" + $0 }
        return (
            large: ScanResult(items: collected.0, bundles: [], stats: finalStats, skippedFolders: skipped),
            installerNames: collected.1
        )
    }

    private func snapshot() -> ScanStats {
        condition.withLock {
            var copy = stats
            copy.seconds = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1e9
            return copy
        }
    }

    private func walk(home: String, homeDevice: dev_t, rescuedPath: String, floor: Int64) {
        let reader = DirectoryReader()
        var local: [(path: String, isHomeRoot: Bool, expected: Int?)] = []
        var progress = ScanStats()

        while !cancelled.load(ordering: .relaxed) {
            if local.isEmpty {
                guard let job = take(&progress) else { return }
                local.append(job)
            }
            let current = local.removeLast()
            var nextDirs: [(path: String, isHomeRoot: Bool, expected: Int?)] = []
            var candidates: [(path: String, label: String, freed: Int64, size: Int64, id: Identity, modified: Int, ext: String)] = []
            var filesSeen = 0

            let complete = reader.read(current.path, expecting: current.expected) { ptr, entry in
                switch entry.kind {
                case .directory:
                    let name = String(cString: ptr)
                    if name == "." || name == ".." || name == ".git" { return }
                    if current.isHomeRoot {
                        if Self.alwaysSkippedInHome.contains(name) { return }
                        if !options.includeProtected && Places.protected.contains(name) { return }
                    }
                    if collectInstallers, current.path == downloadsRoot {
                        let ext = (name as NSString).pathExtension.lowercased()
                        if ext == "pkg" {
                            condition.withLock { installerNames.append(name) }
                        }
                    }
                    if SafetyPolicy.isPackageName(name) { return }
                    let childPath = current.path + "/" + name
                    if childPath == support || childPath == rescuedPath { return }
                    if childPath == home + "/.codex/archived_sessions"
                        || childPath == home + "/.codex/packages/app-server-daemon/releases" {
                        return
                    }
                    if SafetyPolicy.isDeniedPath(childPath, home: home, support: support) { return }
                    nextDirs.append((childPath, false, entry.children))
                case .file:
                    filesSeen += 1
                    let name = String(cString: ptr)
                    if collectInstallers, current.path == downloadsRoot {
                        let ext = (name as NSString).pathExtension.lowercased()
                        if ext == "dmg" || ext == "pkg" {
                            condition.withLock { installerNames.append(name) }
                        }
                    }
                    guard entry.allocated >= floor else { return }
                    let codexRoot = home + "/.codex"
                    if (current.path == codexRoot || SafetyPolicy.isInsideRoot(current.path, root: codexRoot)),
                       SafetyPolicy.hasDeniedAgentExtension(name, allowArchivedJSONL: false) {
                        return
                    }
                    let filePath = current.path + "/" + name
                    guard let id = Identity(filePath), !id.isSymlink, id.isRegularFile, id.device == homeDevice else { return }
                    // Home is canonical and the walk never follows symlinks, so the joined path is already canonical.
                    let canonical = filePath
                    guard SafetyPolicy.isInsideRoot(canonical, root: home),
                          !SafetyPolicy.isDeniedPath(canonical, home: home, support: support) else { return }
                    let ext = (name as NSString).pathExtension.lowercased()
                    let freed: Int64
                    if entry.links > 1 || entry.cloneRefs > 1 {
                        freed = 0
                    } else if entry.mayShare {
                        freed = DirectoryReader.privateSize(canonical) ?? 0
                    } else {
                        freed = entry.allocated
                    }
                    candidates.append((canonical, name, freed, entry.allocated, id, entry.modified, ext))
                case .other:
                    break
                }
            }

            // Inspect candidate files after DirectoryReader FD is closed.
            for candidate in candidates {
                if cancelled.load(ordering: .relaxed) { return }
                var verdict: Verdict = .review
                var reasons: [Reason] = [.largeFile]
                if let enclosing = Scanner.enclosingRepository(candidate.path) {
                    if cancelled.load(ordering: .relaxed) { return }
                    let snap = gitLookup.snapshot(enclosing)
                    if cancelled.load(ordering: .relaxed) || gitSession.isCancelled { return }
                    let protection = GitInspector.enclosingProtectionReasons(
                        for: candidate.path,
                        in: enclosing,
                        snapshot: snap,
                        inspectRepo: { self.gitLookup.inspect($0, style: $1) }
                    )
                    if !protection.isEmpty {
                        verdict = .keep
                        reasons = Judge.merge(protection)
                    }
                }
                let item = condition.withLock { () -> Item in
                    let idNum = nextID
                    nextID += 1
                    let item = Item(
                        id: idNum,
                        path: candidate.path,
                        kind: .largeFile,
                        label: candidate.label,
                        freed: candidate.freed,
                        size: candidate.size,
                        files: 1,
                        inode: candidate.id.inode,
                        device: Int32(candidate.id.device),
                        modified: Date(timeIntervalSince1970: TimeInterval(candidate.modified)),
                        accessed: candidate.id.accessed,
                        mainType: candidate.ext.isEmpty ? nil : candidate.ext,
                        fileKind: FileCategory.categorize(extension: candidate.ext),
                        verdict: verdict,
                        reasons: reasons
                    )
                    found.append(item)
                    return item
                }
                onEvent(.item(item))
            }

            progress.files += filesSeen
            progress.directories += 1
            if !complete { progress.unreadable += 1 }
            local.append(contentsOf: nextDirs)
            if local.count > 1 && (idle.load(ordering: .relaxed) > 0 || progress.directories >= 512) {
                share(&local, &progress)
            }
        }
    }

    private func take(_ progress: inout ScanStats) -> (path: String, isHomeRoot: Bool, expected: Int?)? {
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

    private func share(_ local: inout [(path: String, isHomeRoot: Bool, expected: Int?)], _ progress: inout ScanStats) {
        condition.lock()
        add(&progress)
        if idle.load(ordering: .relaxed) > 0 {
            let half = local.count / 2
            stack.append(contentsOf: local.prefix(half))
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
}
