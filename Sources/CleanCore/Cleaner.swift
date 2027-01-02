import Darwin
import Foundation
import Synchronization

/// File or directory identity checked before destructive operations to prevent path swaps.
struct Identity: Equatable {
    var device: dev_t
    var inode: UInt64
    var owner: uid_t
    var mode: mode_t
    var flags: UInt32
    var modified: Date
    var accessed: Date

    init?(_ path: String) {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        (device, inode, owner, mode, flags) = (info.st_dev, UInt64(info.st_ino), info.st_uid, info.st_mode, info.st_flags)
        modified = Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec) + TimeInterval(info.st_mtimespec.tv_nsec) / 1e9)
        accessed = Date(timeIntervalSince1970: TimeInterval(info.st_atimespec.tv_sec) + TimeInterval(info.st_atimespec.tv_nsec) / 1e9)
    }

    var isDirectory: Bool { mode & S_IFMT == S_IFDIR }
    var isRegularFile: Bool { mode & S_IFMT == S_IFREG }
    var isSymlink: Bool { mode & S_IFMT == S_IFLNK }
    var isLocked: Bool { flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE) != 0 }
}

public struct CleanRecord: Codable, Identifiable, Sendable, Equatable {
    public enum Method: String, Codable, Sendable {
        case erased
        case trashed
        case deletedFromTrash
    }

    public var id = UUID()
    public var date = Date()
    public var path: String
    public var kind: Kind
    public var label: String
    public var freed: Int64
    public var method: Method
    public var trashPath: String?
    /// Identity recorded at clean time so restoring never picks up a replacement item.
    var inode: UInt64
    var worktrees: [WorktreeLink] = []
    /// Verified archive created by Rescue-before-Clean.
    public var archive: String?
    public var restored = false
    /// Mode/section that created this record (optional for backward compatibility).
    public var source: CleanSource? = nil
    /// Shared by everything one uninstall moved, so it can be put back together.
    public var batch: UUID? = nil
    /// Present while a permanent deletion is pending or when some entries remain.
    public var trashProgress: TrashProgress?
    public var eraseProgress: EraseProgress?

    public init(
        id: UUID = UUID(),
        date: Date = Date(),
        path: String,
        kind: Kind,
        label: String,
        freed: Int64,
        method: Method,
        trashPath: String? = nil,
        inode: UInt64,
        worktrees: [WorktreeLink] = [],
        archive: String? = nil,
        restored: Bool = false,
        source: CleanSource? = nil
    ) {
        self.id = id
        self.date = date
        self.path = path
        self.kind = kind
        self.label = label
        self.freed = freed
        self.method = method
        self.trashPath = trashPath
        self.inode = inode
        self.worktrees = worktrees
        self.archive = archive
        self.restored = restored
        self.source = source
    }
}

public enum SkipReason: Equatable, Sendable {
    case missing
    /// Item changed after scanning and needs confirmation again.
    case changed
    case usedBy(String)
    /// Outside the directories modaClean is allowed to touch.
    case notAllowed
    /// Contains repository state that Rescue-before-Clean cannot safely archive.
    case cannotRescue([Reason])
    case notEnoughSpace
    /// The app has to quit before it can be uninstalled.
    case running
}

public enum CleanOutcome: Equatable, Sendable {
    case done(CleanRecord)
    case partial(CleanRecord)
    case skipped(SkipReason)
    case failed(String)
}

public enum RescueStage: Int, Sendable, CaseIterable { case packing, verifying, moving }

public enum CleanEvent: Sendable {
    case preflight(items: Int, files: Int)
    case started(Item)
    case staged(Item)
    case deleting(Item, RemovalCounter)
    case historyFailed
    case recoveredTrash
    case finished(Item, CleanOutcome)
    /// All targets have been moved aside and background deletion is finishing.
    case erasing
}

struct CleanFailure: Error { var message: String }

/// Executes verified cleaning operations. Every target is re-verified immediately before acting;
/// any mismatch causes that item to be skipped.
///
/// - Regenerable outputs on the same volume as `support`: staged via atomic rename, inode-checked, then deleted.
/// - Items already in `~/.Trash`: permanently deleted only after explicit user selection and re-verification.
/// - Everything else (old installers, large files, custom folder entries, worktrees, cross-volume items): moved to Trash.
public final class Cleaner: @unchecked Sendable {
    let options: ScanOptions
    let home: String
    let support: URL
    private let trash: @Sendable (URL) throws -> URL
    var archiver = "/usr/bin/aa"
    var siblingStageOverride = false
    private let eraser = OperationQueue()
    let operationLock = NSLock()
    let stopped = Atomic(false)
    var isStopped: Bool { stopped.load(ordering: .sequentiallyConsistent) }
    let activeLock = NSLock()
    var activeProcess: Process?
    var activeScanner: Scanner?
    let gitSession = GitSession()
    /// How many `Scanner` passes `clean` ran for Dev re-verification. Tests assert this stays 1 for a multi-item batch.
    var devRescanPasses = 0
    private var batchedFresh: [String: Item]?
    private var eraseChecks: EraseChecks?
    private let leftovers: [(URL, Identity)]
    public var needsRecovery: Bool { !leftovers.isEmpty || !interruptedTrash.isEmpty }
    private let interruptedTrash: [CleanRecord]
    var removeTrashEntry: (Int32, String, Bool) -> Int32 = { parent, name, directory in
        unlinkat(parent, name, directory ? AT_REMOVEDIR : 0)
    }

    public static let defaultSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("modaClean")

    public static let systemTrash: @Sendable (URL) throws -> URL = { url in
        var result: NSURL?
        do {
            try FileManager.default.trashItem(at: url, resultingItemURL: &result)
        } catch let error as CocoaError {
            switch error.code {
            case .featureUnsupported, .fileWriteVolumeReadOnly:
                throw CleanFailure(message: "noTrash")
            case .fileWriteNoPermission:
                throw CleanFailure(message: "denied")
            default:
                throw error
            }
        } catch let error as NSError {
            if error.domain == NSPOSIXErrorDomain && (error.code == Int(ENOTSUP) || error.code == Int(EXDEV) || error.code == Int(EROFS)) {
                throw CleanFailure(message: "noTrash")
            }
            throw error
        }
        guard let result else { throw CleanFailure(message: "trash") }
        return result as URL
    }

    public init(options: ScanOptions = ScanOptions(), support: URL = Cleaner.defaultSupport, trash: @escaping @Sendable (URL) throws -> URL = Cleaner.systemTrash) {
        self.options = options
        let canonicalSupport = URL(fileURLWithPath: Scanner.canonical(support.path), isDirectory: true)
        self.support = canonicalSupport
        self.trash = trash
        home = Scanner.canonical(options.home)
        interruptedTrash = History(canonicalSupport).load().filter { $0.trashProgress != nil && $0.trashPath != nil }
        leftovers = ["Removing", "Working"].flatMap { name in
            (try? FileManager.default.contentsOfDirectory(at: canonicalSupport.appendingPathComponent(name), includingPropertiesForKeys: nil)) ?? []
        }.compactMap { url in Identity(url.path).map { (url, $0) } }
        eraser.maxConcurrentOperationCount = 2
        eraser.qualityOfService = .utility
    }

    // MARK: - Cleaning

    @discardableResult
    public func clean(
        _ items: [Item],
        source: CleanSource? = nil,
        customRoots: [String] = [],
        onEvent: @escaping @Sendable (CleanEvent) -> Void = { _ in }
    ) -> [CleanOutcome] {
        guard operationLock.try() else { return items.map { _ in .failed("busy") } }
        defer { operationLock.unlock() }
        stopped.store(false, ordering: .sequentiallyConsistent)
        gitSession.reset()
        devRescanPasses = 0
        return GitSessions.bind(gitSession) {
            cleanBound(items, source: source, customRoots: customRoots, onEvent: onEvent)
        }
    }

    private func cleanBound(
        _ items: [Item],
        source: CleanSource?,
        customRoots: [String],
        onEvent: @escaping @Sendable (CleanEvent) -> Void
    ) -> [CleanOutcome] {
        let effectiveRoots = Array(Set(options.customRoots + customRoots)).map(Scanner.canonical)
        let folders = Set(items.map(\.path))
        let selected = items.filter { !$0.hasAncestor(in: folders) }
        // Keep at most one waiting item per active worker. A stop should leave the
        // rest in place, without rewriting history for an entire staged backlog.
        let slots = DispatchSemaphore(value: 2 * eraser.maxConcurrentOperationCount)
        let links = EraseLinks()
        let results = Mutex(Array<CleanOutcome?>(repeating: nil, count: selected.count))
        let events = NSLock()
        @Sendable func emit(_ event: CleanEvent) { events.withLock { onEvent(event) } }
        @Sendable func finish(_ index: Int, _ outcome: CleanOutcome) {
            results.withLock { $0[index] = outcome }
            emit(.finished(selected[index], outcome))
        }
        emit(.preflight(items: selected.count, files: 0))
        if !Task.isCancelled && !isStopped {
            prepareDevRescan(selected) { files in emit(.preflight(items: selected.count, files: files)) }
        }
        defer {
            batchedFresh = nil
            eraseChecks = nil
        }
        var interrupted = false
        for (index, item) in selected.enumerated() {
            if interrupted || isStopped || Task.isCancelled {
                finish(index, .failed("cancelled"))
                continue
            }
            if slots.wait(timeout: .now()) == .timedOut {
                slots.wait()
                // Invalidate even if this item is skipped before its occupancy
                // check. The next item may take a free slot immediately.
                Activity.invalidateRecent()
            }
            emit(.started(item))
            let resolvedSource = source ?? Self.inferSource(for: item)
            let outcome = cleanOne(item, source: resolvedSource, customRoots: effectiveRoots, links: links, emit: emit) { staged, plan in
                var target = item
                target.files = staged.eraseProgress?.total ?? 0
                emit(.staged(target))
                self.eraser.addOperation {
                    defer { slots.signal() }
                    finish(index, self.erase(staged, item: item, plan: plan, emit: emit))
                }
            }
            guard let outcome else { continue }
            slots.signal()
            switch outcome {
            case .done(let record), .partial(let record):
                if !History(support).append(record) { emit(.historyFailed) }
                if case .partial = outcome { interrupted = true }
            case .failed(let reason): interrupted = item.isPermanentTrashDelete || reason == "history"
            case .skipped: break
            }
            finish(index, outcome)
        }
        emit(.erasing)
        eraser.waitUntilAllOperationsAreFinished()
        return results.withLock { $0.map { $0 ?? .failed("cancelled") } }
    }

    public func stop() {
        let scanner: Scanner? = activeLock.withLock {
            stopped.store(true, ordering: .sequentiallyConsistent)
            if let process = activeProcess, process.isRunning { process.terminate() }
            return activeScanner
        }
        gitSession.cancel()
        scanner?.cancel()
    }

    private static func inferSource(for item: Item) -> CleanSource {
        switch item.kind {
        case .appCache, .browserCache, .appLog, .oldInstaller, .trashItem, .updaterResidual: .macJunk
        case .largeFile: .largeFiles
        case .folderItem: .customFolder
        case .app, .appData: .apps
        default: .devAI
        }
    }

    /// Staged items finish on the eraser queue, all other outcomes are synchronous.
    private func cleanOne(_ item: Item, source: CleanSource, customRoots: [String], links: EraseLinks,
                          emit: @escaping @Sendable (CleanEvent) -> Void, enqueue: (CleanRecord, EraseTarget) -> Void) -> CleanOutcome? {
        if isStopped { return .failed("cancelled") }
        guard item.verdict == .safe || item.verdict == .review else { return .skipped(.notAllowed) }
        let removal = item.isPermanentTrashDelete ? TrashRemoval(item) : nil
        if let reason = check(item, customRoots: customRoots, trashRemoval: removal) { return .skipped(reason) }
        if isStopped { return .failed("cancelled") }
        do {
            if let removal {
                return try deleteFromTrash(item, removal: removal, emit: emit)
            }
            let supportDevice = Identity(support.deletingLastPathComponent().path)?.device
            let itemDevice = Identity(item.path)?.device
            if item.isDisposable, let supportDevice, itemDevice == supportDevice {
                let checks = needsDevRescan(item) ? eraseChecks : nil
                guard let plan = EraseTarget.read(item.path, inode: item.inode, device: supportDevice, checks: checks, links: links,
                                                  isStopped: { self.isStopped || Task.isCancelled }) else {
                    return isStopped || Task.isCancelled ? .failed("cancelled") : .skipped(.changed)
                }
                if let reason = recheckDisposable(item) { return .skipped(reason) }
                if isStopped || Task.isCancelled { return .failed("cancelled") }
                let record = try stage(item, source: source, device: supportDevice)
                if record.eraseProgress?.issue != nil { return .partial(record) }
                enqueue(record, plan)
                return nil
            }
            return .done(try discard(item, source: source))
        } catch let error as CleanFailure {
            return .failed(error.message)
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// Final pre-clean verification. Nil means the item still matches what the user approved.
    func check(_ item: Item, customRoots: [String] = [], trashRemoval: TrashRemoval? = nil) -> SkipReason? {
        guard let identity = Identity(item.path) else { return .missing }
        guard item.inode != 0, identity.inode == item.inode else { return .changed }
        if let expectedDevice = item.device, Int32(identity.device) != expectedDevice { return .changed }
        guard isAllowed(item, identity, customRoots: customRoots) else { return .notAllowed }
        if identity.isDirectory {
            guard !Self.hasMount(inside: item.path) else { return .notAllowed }
        }

        let reader = DirectoryReader()
        switch item.kind {
        case .browserClone:
            return Activity.recent(runningAppsOverride: options.runningAppsOverride).runningBrowser(item.path).map(SkipReason.usedBy)
                ?? checkDevRescan(item)
        case .cache, .xcodeData, .aiModel:
            return Activity.recent(runningAppsOverride: options.runningAppsOverride).user(of: item.path).map(SkipReason.usedBy)
                ?? checkDevRescan(item)
        case .artifact:
            if !hasProjectFile(item.path) { return .changed }
            return checkDevRescan(item)
        case .temporary, .worktree:
            return checkDevRescan(item)
        case .appCache, .browserCache:
            let spec = SafetyPolicy.browserCaches.first { $0.relativePath == (item.path as NSString).lastPathComponent || item.path.hasSuffix("/" + $0.relativePath) }
            let isFirefox = item.path.contains("/Firefox/Profiles/") && item.path.hasSuffix("/cache2")
            let codexCachesPrefix = Scanner.canonical(home + "/Library/Caches/com.openai.codex") + "/"
            let name = item.path.hasPrefix(codexCachesPrefix) ? "com.openai.codex" : (item.path as NSString).lastPathComponent
            let active = Activity.recent(runningAppsOverride: options.runningAppsOverride).runningApp(
                forCacheName: name,
                path: item.path,
                browserBundleIDs: isFirefox ? SafetyPolicy.firefoxBundleIDs : (spec?.bundleIDs ?? []),
                browserNames: isFirefox ? SafetyPolicy.firefoxNames : (spec?.names ?? [])
            )
            if let active { return .usedBy(active) }
            let fresh = MacJunkScanner.measureTree(item.path, rootDevice: identity.device, reader: reader)
            guard !fresh.hasSymlinkEscape else { return .notAllowed }
            if let prevMod = item.modified {
                let freshMod = fresh.newest > 0 ? Date(timeIntervalSince1970: TimeInterval(fresh.newest)) : identity.modified
                if freshMod.timeIntervalSince(prevMod) > 1 { return .changed }
            }
            if fresh.files != item.files || fresh.size != item.size { return .changed }
            let isCostly = MacJunkScanner.isCostlyCache(path: item.path, home: home)
            let hadUnreadable = item.reasons.contains { if case .unreadable = $0 { return true }; return false }
            let hadCostly = item.reasons.contains(.costly)
            if (fresh.unreadable > 0) != hadUnreadable || isCostly != hadCostly { return .changed }
            if item.verdict == .review, !hadUnreadable, !hadCostly { return .changed }
            return nil
        case .appLog:
            let codexLogsPrefix = Scanner.canonical(home + "/Library/Logs/com.openai.codex") + "/"
            let logLookupName = item.path.hasPrefix(codexLogsPrefix) ? "com.openai.codex" : (item.path as NSString).lastPathComponent
            let activeLog: String? = (identity.isDirectory || item.path.hasPrefix(codexLogsPrefix))
                ? Activity.recent(runningAppsOverride: options.runningAppsOverride).runningApp(
                    forCacheName: logLookupName,
                    path: item.path
                )
                : Activity.recent(runningAppsOverride: options.runningAppsOverride).user(of: item.path)
            if let proc = activeLog { return .usedBy(proc) }
            if identity.isLocked { return .changed }
            let now = Date()
            if identity.isDirectory {
                let fresh = MacJunkScanner.measureTree(item.path, rootDevice: identity.device, reader: reader)
                guard !fresh.hasSymlinkEscape, !fresh.hasLocked, fresh.unreadable == 0 else { return .changed }
                let freshMod = fresh.newest > 0 ? Date(timeIntervalSince1970: TimeInterval(fresh.newest)) : identity.modified
                guard now.timeIntervalSince(freshMod) >= MacJunkScanner.logFreshnessWindow else { return .changed }
                if let prevMod = item.modified, freshMod.timeIntervalSince(prevMod) > 1 { return .changed }
                if fresh.files != item.files || fresh.size != item.size { return .changed }
            } else {
                guard identity.isRegularFile, now.timeIntervalSince(identity.modified) >= MacJunkScanner.logFreshnessWindow else { return .changed }
                if let prevMod = item.modified, abs(identity.modified.timeIntervalSince(prevMod)) > 1 { return .changed }
                let size = DirectoryReader.allocatedSize(item.path) ?? -1
                if size != item.size { return .changed }
            }
            return nil
        case .oldInstaller, .largeFile:
            if let proc = Activity.recent(runningAppsOverride: options.runningAppsOverride).user(of: item.path) { return .usedBy(proc) }
            if identity.isDirectory {
                let fresh = MacJunkScanner.measureTree(item.path, rootDevice: identity.device, reader: reader)
                guard !fresh.hasSymlinkEscape else { return .notAllowed }
                let freshMod = fresh.newest > 0 ? max(identity.modified, Date(timeIntervalSince1970: TimeInterval(fresh.newest))) : identity.modified
                if let prevMod = item.modified, abs(freshMod.timeIntervalSince(prevMod)) > 1 { return .changed }
                if fresh.files != item.files || fresh.size != item.size { return .changed }
            } else {
                if let prevMod = item.modified, abs(identity.modified.timeIntervalSince(prevMod)) > 1 { return .changed }
                let size = DirectoryReader.allocatedSize(item.path) ?? -1
                if size != item.size { return .changed }
                if item.kind == .largeFile, let enclosing = Scanner.enclosingRepository(item.path),
                   !GitInspector.enclosingProtectionReasons(for: item.path, in: enclosing).isEmpty {
                    return .changed
                }
            }
            return nil
        case .trashItem:
            guard item.isPermanentTrashDelete else { return .notAllowed }
            let removal = trashRemoval ?? TrashRemoval(item)
            guard removal.include(item.path, inode: item.inode) else { return .changed }
            if let proc = Activity.recent(runningAppsOverride: options.runningAppsOverride).user(of: item.path) { return .usedBy(proc) }
            if identity.isDirectory {
                let fresh = MacJunkScanner.measureTree(item.path, rootDevice: identity.device, reader: reader, trashRemoval: removal)
                guard !fresh.hasSymlinkEscape else { return .notAllowed }
                guard fresh.unreadable == 0, !fresh.hasLocked else { return .changed }
                let freshMod = fresh.newest > 0 ? Date(timeIntervalSince1970: TimeInterval(fresh.newest)) : identity.modified
                if let prevMod = item.modified, abs(freshMod.timeIntervalSince(prevMod)) > 1 { return .changed }
                if fresh.files != item.files || fresh.size != item.size { return .changed }
            } else {
                if let prevMod = item.modified, abs(identity.modified.timeIntervalSince(prevMod)) > 1 { return .changed }
                let size = DirectoryReader.allocatedSize(item.path) ?? -1
                if size != item.size { return .changed }
            }
            return nil
        case .folderItem:
            if let proc = Activity.recent(runningAppsOverride: options.runningAppsOverride).user(of: item.path) { return .usedBy(proc) }
            if identity.isDirectory {
                let fresh = MacJunkScanner.measureTree(item.path, rootDevice: identity.device, reader: reader)
                guard !fresh.hasSymlinkEscape else { return .notAllowed }
                if fresh.unreadable > 0, !item.reasons.contains(.unreadable(fresh.unreadable)) { return .changed }
                let freshMod = fresh.newest > 0 ? Date(timeIntervalSince1970: TimeInterval(fresh.newest)) : identity.modified
                if let prevMod = item.modified, abs(freshMod.timeIntervalSince(prevMod)) > 1 { return .changed }
                if fresh.files != item.files || fresh.size != item.size { return .changed }

                let discovered = Self.discoverRepositories(in: item.path, rootDevice: identity.device, reader: reader)
                if !discovered.isEmpty || !item.repositories.isEmpty {
                    guard let git = GitInspector.shared else { return .changed }
                    let knownPaths = Set(item.repositories.map(\.path))
                    for repo in discovered {
                        if !knownPaths.contains(repo.path) { return .changed }
                        let inspected = git.inspect(repo.path, repo.style)
                        if inspected.failed { return .changed }
                        let reasons = Judge.reasons(Judge.Facts(kind: .temporary, repositories: [inspected]))
                        let verdict = Judge.verdict(reasons)
                        if verdict == .keep || verdict == .inUse { return .changed }
                    }
                    // Also re-verify any repository recorded at scan time that wasn't rediscovered (e.g. deleted .git).
                    let discoveredPaths = Set(discovered.map(\.path))
                    for recorded in item.repositories where !discoveredPaths.contains(recorded.path) {
                        return .changed
                    }
                }
                if let enclosing = Scanner.enclosingRepository(item.path),
                   !GitInspector.enclosingProtectionReasons(for: item.path, in: enclosing).isEmpty {
                    return .changed
                }
            } else {
                if let prevMod = item.modified, abs(identity.modified.timeIntervalSince(prevMod)) > 1 { return .changed }
                let size = DirectoryReader.allocatedSize(item.path) ?? -1
                if size != item.size { return .changed }
                if let enclosing = Scanner.enclosingRepository(item.path),
                   !GitInspector.enclosingProtectionReasons(for: item.path, in: enclosing).isEmpty {
                    return .changed
                }
            }
            return nil
        case .agentJunk:
            guard !item.isReadOnlyAdvisory else { return .notAllowed }
            guard case .success(let rule) = SafetyPolicy.validateControlledSubpath(item.path, home: home, support: support.path),
                  rule.target.isAgentTarget else {
                return .notAllowed
            }
            if SafetyPolicy.hasDeniedAgentExtension(item.path, allowArchivedJSONL: rule.allowsArchivedJSONL) {
                return .notAllowed
            }
            if rule.target == .codexArchivedSessions, item.verdict != .review {
                return .notAllowed
            }
            if let proc = Activity.recent(runningAppsOverride: options.runningAppsOverride).user(of: item.path) {
                return .usedBy(proc)
            }
            if rule.target == .codexDaemonRelease {
                let releasesRoot = (item.path as NSString).deletingLastPathComponent
                guard let newest = AgentJunkScanner.newestDaemonReleasePath(in: releasesRoot, homeDevice: identity.device, reader: reader),
                      newest != item.path else {
                    return .changed
                }
            }
            if identity.isLocked { return .changed }
            let now = Date()
            if identity.isDirectory {
                let fresh = AgentJunkScanner.inspectDirectory(item.path, rootDevice: identity.device, reader: reader, allowArchivedJSONL: rule.allowsArchivedJSONL)
                if fresh.hasSymlinkEscape || fresh.containsDeniedExtension { return .notAllowed }
                guard !fresh.hasLocked, fresh.unreadable == 0 else { return .changed }
                guard now.timeIntervalSince(fresh.maxModified) >= rule.minimumAgeSeconds else { return .changed }
                if let prevMod = item.modified, fresh.maxModified.timeIntervalSince(prevMod) > 1 { return .changed }
                if fresh.files != item.files || fresh.size != item.size { return .changed }
            } else {
                guard identity.isRegularFile else { return .notAllowed }
                guard now.timeIntervalSince(identity.modified) >= rule.minimumAgeSeconds else { return .changed }
                if let prevMod = item.modified, abs(identity.modified.timeIntervalSince(prevMod)) > 1 { return .changed }
                let size = DirectoryReader.allocatedSize(item.path) ?? -1
                if size != item.size { return .changed }
            }
            return nil
        case .updaterResidual:
            guard case .success(let rule) = SafetyPolicy.validateControlledSubpath(item.path, home: home, support: support.path),
                  rule.target.isUpdaterTarget else {
                return .notAllowed
            }
            guard identity.isDirectory, !identity.isLocked else { return .changed }
            let activity = Activity.recent(runningAppsOverride: options.runningAppsOverride)
            if rule.target.isLarkShell, let proc = activity.runningLark(shell: true, path: item.path) {
                return .usedBy(proc)
            }
            if rule.target.isLarkInternational, let proc = activity.runningLark(shell: false, path: item.path) {
                return .usedBy(proc)
            }
            if rule.target.isDockerInstaller, let proc = activity.runningDockerInstaller(path: item.path) {
                return .usedBy(proc)
            }
            let fresh = AgentJunkScanner.inspectDirectory(
                item.path,
                rootDevice: identity.device,
                reader: reader,
                allowArchivedJSONL: false,
                checkProtectedLarkNames: rule.target.isLarkShell || rule.target.isLarkInternational
            )
            if fresh.hasSymlinkEscape || fresh.containsDeniedExtension || fresh.containsProtectedLarkFile {
                return .notAllowed
            }
            guard !fresh.hasLocked, fresh.unreadable == 0 else { return .changed }
            guard Date().timeIntervalSince(fresh.maxModified) >= rule.minimumAgeSeconds else { return .changed }
            if let prevMod = item.modified, fresh.maxModified.timeIntervalSince(prevMod) > 1 { return .changed }
            if fresh.files != item.files || fresh.size != item.size { return .changed }
            return nil
        case .app, .appData:
            // Only `uninstall` may move these. It knows which app is leaving and who else is installed.
            return .notAllowed
        }
    }

    private func needsDevRescan(_ item: Item) -> Bool {
        switch item.kind {
        case .browserClone, .cache, .xcodeData, .aiModel, .artifact, .temporary, .worktree: true
        default: false
        }
    }

    /// One targeted `Scanner` pass over every selected Dev item, instead of N independent rescans.
    private func prepareDevRescan(_ items: [Item], progress: @escaping @Sendable (Int) -> Void) {
        let targets = items.filter(needsDevRescan)
        guard !targets.isEmpty else {
            batchedFresh = [:]
            return
        }
        devRescanPasses += 1
        if targets.contains(where: \.isDisposable) { eraseChecks = EraseChecks() }
        guard let result = rescan(targets, cancellable: true, eraseChecks: eraseChecks, progress: progress) else {
            batchedFresh = [:]
            return
        }
        progress(result.stats.files)
        batchedFresh = Dictionary(result.items.map { ($0.path, $0) }, uniquingKeysWith: { _, last in last })
    }

    private func checkDevRescan(_ item: Item) -> SkipReason? {
        let fresh: Item?
        if let batchedFresh {
            fresh = batchedFresh[item.path]
        } else {
            fresh = rescan(item, cancellable: true)?.items.first(where: { $0.path == item.path })
        }
        guard let fresh else { return .changed }
        if case .usedBy(let name)? = fresh.reasons.first { return .usedBy(name) }
        guard fresh.verdict == item.verdict else { return .changed }
        if fresh.verdict == .review || item.isDisposable {
            guard fresh.reasons == item.reasons, fresh.files == item.files, fresh.size == item.size, fresh.modified == item.modified else { return .changed }
        }
        return nil
    }

    private func recheckDisposable(_ item: Item) -> SkipReason? {
        let activity = Activity.recent(runningAppsOverride: options.runningAppsOverride)
        if let user = activity.user(of: item.path) { return .usedBy(user) }
        if item.kind == .browserClone, let user = activity.runningBrowser(item.path) { return .usedBy(user) }
        if item.kind == .artifact, let repo = Scanner.enclosingRepository(item.path) {
            if let user = activity.worker(in: repo) { return .usedBy(user) }
            guard GitInspector.shared?.hasTrackedFiles(item.path, in: repo) == false else { return .changed }
        }
        for repo in batchedFresh?[item.path]?.repositories ?? [] {
            let style: Repository.Style = repo.linked ? .linked : (Identity(repo.path + "/.git") == nil ? .bare : .standalone)
            guard GitInspector.shared?.inspect(repo.path, style) == repo else { return .changed }
        }
        return nil
    }

    private func hasProjectFile(_ path: String) -> Bool {
        var markers: Markers = []
        return DirectoryReader().read((path as NSString).deletingLastPathComponent) { file, entry in if entry.kind == .file { markers.formUnion(Markers(file: file)) } }
            && Places.isArtifact((path as NSString).lastPathComponent, markers: markers)
    }

    /// Detects any mounted volume nested inside `path`.
    static func hasMount(inside path: String) -> Bool {
        let count = getfsstat(nil, 0, MNT_NOWAIT)
        guard count > 0 else { return true }
        var mounts = Array(repeating: Darwin.statfs(), count: Int(count) + 8)
        let filled = getfsstat(&mounts, Int32(mounts.count * MemoryLayout<Darwin.statfs>.stride), MNT_NOWAIT)
        guard filled > 0 else { return true }
        return mounts.prefix(Int(filled)).contains { mount in
            withUnsafeBytes(of: mount.f_mntonname) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }.hasPrefix(path + "/")
        }
    }

    func rescan(_ item: Item, cancellable: Bool = false) -> ScanResult? {
        rescan([item], cancellable: cancellable)
    }

    func rescan(_ items: [Item], cancellable: Bool = false, eraseChecks: EraseChecks? = nil,
                progress: @escaping @Sendable (Int) -> Void = { _ in }) -> ScanResult? {
        var options = options
        options.targets = items.map { item in
            guard item.kind == .folderItem else { return item }
            var proxy = item
            proxy.kind = .temporary
            return proxy
        }
        guard cancellable else { return Scanner(options: options).run() }
        let scanner = Scanner(options: options) { if case .progress(let stats) = $0 { progress(stats.files) } }
        scanner.eraseChecks = eraseChecks
        let registered = activeLock.withLock { () -> Bool in
            if isStopped { return false }
            activeScanner = scanner
            return true
        }
        guard registered else { return nil }
        defer {
            activeLock.withLock {
                if activeScanner === scanner { activeScanner = nil }
            }
        }
        return scanner.run()
    }

    /// Independent authorization gate guarding against forged or stale scan results.
    func isAllowed(_ item: Item, _ identity: Identity, customRoots: [String] = []) -> Bool {
        let path = item.path, name = (path as NSString).lastPathComponent, folder = (path as NSString).deletingLastPathComponent
        let controlledRule: SafetyPolicy.ControlledSubpathRule? = {
            guard item.kind == .agentJunk || item.kind == .updaterResidual else { return nil }
            return try? SafetyPolicy.validateControlledSubpath(path, home: home, support: support.path).get()
        }()
        guard !identity.isSymlink,
              identity.owner == getuid(),
              Scanner.canonicalFresh(path) == path,
              path != home,
              !home.hasPrefix(path + "/"),
              item.kind == .cache || controlledRule != nil || !SafetyPolicy.isDeniedPath(path, home: home, support: support.path),
              let outer = Identity(folder), outer.device == identity.device else {
            return false
        }
        for own in [support.path, Bundle.main.bundlePath, FileManager.default.currentDirectoryPath].map(Scanner.canonical)
        where own == path || own.hasPrefix(path + "/") {
            return false
        }

        let sameDeviceAsHome = Identity(home)?.device == identity.device
        let validCustomRoots = customRoots.filter { !SafetyPolicy.isForbiddenCustomFolder($0, home: home, support: support.path) }
        let inCustomRoots = validCustomRoots.contains { SafetyPolicy.isInsideRoot(path, root: $0) }
        let temporary = options.userTemporary.map(Scanner.canonical)
        let inHome = sameDeviceAsHome && path.hasPrefix(home + "/") && !path.hasPrefix(home + "/Library/") && !path.hasPrefix(home + "/.Trash/")
        let roots = options.temporaryRoots.map(Scanner.canonical)
        let inRoots = sameDeviceAsHome && (roots.contains { path.hasPrefix($0 + "/") } || temporary.map { path.hasPrefix($0 + "/") } == true)

        switch item.kind {
        case .cache, .xcodeData, .aiModel:
            return sameDeviceAsHome && Places.isAllowedDevEntry(
                path: path,
                kind: item.kind,
                isDirectory: identity.isDirectory,
                isRegularFile: identity.isRegularFile,
                home: home
            )
        case .browserClone:
            return sameDeviceAsHome && identity.isDirectory && name.hasSuffix(".code_sign_clone") && temporary.map { ($0 as NSString).deletingLastPathComponent + "/X" } == folder
        case .artifact:
            return identity.isDirectory && (inHome || inRoots || inCustomRoots)
        case .worktree:
            return identity.isDirectory && (inHome || inCustomRoots) && Scanner.isLinkedWorktree(path)
        case .temporary:
            guard sameDeviceAsHome, identity.isDirectory else { return false }
            if folder == temporary { return Places.isKnownTemporary(name) }
            return roots.contains(folder) || inHome && Places.scratchNames.contains((folder as NSString).lastPathComponent)
        case .appCache:
            let cachesRoot = Scanner.canonical(home + "/Library/Caches")
            guard sameDeviceAsHome, identity.isDirectory, SafetyPolicy.isInsideRoot(path, root: cachesRoot) else { return false }
            let relative = String(path.dropFirst(cachesRoot.count + 1))
            let components = relative.split(separator: "/")
            guard let first = components.first else { return false }
            let top = String(first)
            if top.lowercased() == "firefox" { return false }
            if components.count == 1, SafetyPolicy.browserContainerNames.contains(top) { return false }
            if SafetyPolicy.isAllowedBrowserCachePath(path, cachesRoot: cachesRoot) { return false }
            let codexCacheRoot = cachesRoot + "/com.openai.codex"
            if path == codexCacheRoot || path.lowercased() == (codexCacheRoot + "/org.sparkle-project.sparkle").lowercased() {
                return false
            }
            guard !SafetyPolicy.isDeniedCacheName(top), !SafetyPolicy.isDeniedCacheName(relative) else { return false }
            return !SafetyPolicy.isDeniedCacheName(name)
        case .browserCache:
            let cachesRoot = Scanner.canonical(home + "/Library/Caches")
            guard sameDeviceAsHome, identity.isDirectory, SafetyPolicy.isInsideRoot(path, root: cachesRoot) else { return false }
            return SafetyPolicy.isAllowedBrowserCachePath(path, cachesRoot: cachesRoot)
        case .appLog:
            let logsRoot = Scanner.canonical(home + "/Library/Logs")
            guard sameDeviceAsHome, (identity.isDirectory || identity.isRegularFile), SafetyPolicy.isInsideRoot(path, root: logsRoot) else { return false }
            let codexLogsRoot = logsRoot + "/com.openai.codex"
            if path == codexLogsRoot { return false }
            if SafetyPolicy.isInsideRoot(path, root: codexLogsRoot),
               SafetyPolicy.isPastYearDirectory(String(path.dropFirst(codexLogsRoot.count + 1))) {
                return false
            }
            return true
        case .agentJunk:
            guard !item.isReadOnlyAdvisory,
                  let rule = controlledRule,
                  rule.target.isAgentTarget,
                  !SafetyPolicy.hasDeniedAgentExtension(path, allowArchivedJSONL: rule.allowsArchivedJSONL) else {
                return false
            }
            if rule.target == .codexArchivedSessions, item.verdict != .review {
                return false
            }
            return sameDeviceAsHome
        case .updaterResidual:
            guard let rule = controlledRule,
                  rule.target.isUpdaterTarget,
                  identity.isDirectory,
                  !SafetyPolicy.hasDeniedAgentExtension(path, allowArchivedJSONL: false) else {
                return false
            }
            return sameDeviceAsHome
        case .oldInstaller:
            let downloadsRoot = Scanner.canonical(home + "/Downloads")
            let ext = (name as NSString).pathExtension.lowercased()
            guard sameDeviceAsHome, folder == downloadsRoot, ext == "dmg" || ext == "pkg" else { return false }
            return identity.isRegularFile || (identity.isDirectory && ext == "pkg")
        case .trashItem:
            let trashRoot = Scanner.canonical(home + "/.Trash")
            return sameDeviceAsHome && folder == trashRoot && (identity.isRegularFile || identity.isDirectory)
        case .largeFile:
            guard identity.isRegularFile, !Self.hasPackageOrGitAncestor(path, stopRoots: [home] + validCustomRoots) else { return false }
            return inHome || inCustomRoots
        case .folderItem:
            guard (identity.isDirectory || identity.isRegularFile), inCustomRoots else { return false }
            return !Self.hasPackageOrGitAncestor(path, stopRoots: validCustomRoots)
        case .app, .appData:
            return false
        }
    }

    private static func hasPackageOrGitAncestor(_ path: String, stopRoots: [String]) -> Bool {
        var current = (path as NSString).deletingLastPathComponent
        while current.count > 1 {
            if stopRoots.contains(current) { return false }
            let name = (current as NSString).lastPathComponent
            if name == ".git" || SafetyPolicy.isPackageName(name) { return true }
            current = (current as NSString).deletingLastPathComponent
        }
        return false
    }

    // MARK: - Direct Erasure

    var staging: URL { support.appendingPathComponent("Removing") }

    private func stage(_ item: Item, source: CleanSource, device: dev_t) throws -> CleanRecord {
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let id = UUID()
        let pending = staging.appendingPathComponent("pending-" + id.uuidString).path
        let ready = staging.appendingPathComponent("erase-" + id.uuidString).path
        let folder = (item.path as NSString).deletingLastPathComponent
        var before = stat()
        let known = stat(folder, &before) == 0
        guard Self.verifyNoSymlinkAncestors(of: pending) == 0,
              Self.verifyNoSymlinkTarget(item.path, expectedInode: item.inode, expectedDevice: device) == 0 else {
            throw CleanFailure(message: "changed")
        }
        var record = CleanRecord(id: id, path: item.path, kind: item.kind, label: item.label, freed: 0,
                                 method: .erased, inode: item.inode, source: source)
        let fresh = batchedFresh?[item.path]
        let total = fresh?.files ?? item.files
        record.eraseProgress = EraseProgress(device: device, estimate: fresh?.freed ?? item.freed, total: total > 0 ? total : nil)
        try Self.move(item.path, pending)
        var staged = pending
        do {
            guard Self.verifyNoSymlinkTarget(pending, expectedInode: item.inode, expectedDevice: device) == 0 else {
                throw CleanFailure(message: "changed")
            }
            try Self.move(pending, ready)
            staged = ready
            guard History(support).append(record) else { throw CleanFailure(message: "history") }
        } catch {
            guard Self.verifyNoSymlinkTarget(staged, expectedInode: item.inode, expectedDevice: device) == 0,
                  (try? Self.move(staged, item.path, allowPermissionChanges: false)) != nil else {
                record.eraseProgress?.issue = .unknown
                return record
            }
            throw error
        }
        if known {
            var times = [before.st_atimespec, before.st_mtimespec]
            utimensat(AT_FDCWD, folder, &times, 0)
        }
        return record
    }

    private func erase(_ staged: CleanRecord, item: Item, plan: EraseTarget, emit: @Sendable (CleanEvent) -> Void) -> CleanOutcome {
        let path = staging.appendingPathComponent("erase-" + staged.id.uuidString).path
        let counter = RemovalCounter()
        emit(.deleting(item, counter))
        var record = staged
        guard var progress = staged.eraseProgress else { return .failed("history") }
        progress.issue = Self.eraseTree(path, inode: staged.inode, device: progress.device, plan: plan, counter: counter,
                                        isStopped: { self.isStopped || Task.isCancelled })
        progress.removed += counter.removed
        progress.remainingDigest = nil
        if progress.issue == nil {
            record.eraseProgress = nil
            record.freed = progress.estimate
        } else {
            if progress.issue != .changed { progress.remainingDigest = plan.remainingDigest() }
            record.eraseProgress = progress
        }
        guard History(support).append(record) else {
            emit(.historyFailed)
            progress.issue = .history
            record.eraseProgress = progress
            record.freed = 0
            return .partial(record)
        }
        return progress.issue == nil ? .done(record) : .partial(record)
    }

    @discardableResult
    public func resume(onEvent: @escaping @Sendable (CleanEvent) -> Void = { _ in }) -> Bool {
        guard operationLock.try() else { return false }
        defer { operationLock.unlock() }
        guard !isStopped, !Task.isCancelled else { return false }
        let recovered = recoverTrash(interruptedTrash)
        var recoveredTrash = !recovered.isEmpty
        let history = isStopped || Task.isCancelled ? [] : History(support).load()
        let links = EraseLinks()
        for (folder, snapshot) in leftovers {
            if isStopped || Task.isCancelled { break }
            if recovered.contains(folder.path) || Self.verifyNoSymlinkAncestors(of: folder.path) != 0 { continue }
            if folder.deletingLastPathComponent().path != staging.path {
                Self.eraseTree(folder.path, inode: snapshot.inode, device: snapshot.device, isStopped: { self.isStopped })
                continue
            }
            let id = Identity(folder.path)
            let same = id?.inode == snapshot.inode && id?.device == snapshot.device && id?.isSymlink == false
            if let record = history.last(where: { folder.lastPathComponent == "erase-" + $0.id.uuidString }),
               record.method == .erased, record.archive == nil, record.trashPath == nil, record.trashProgress == nil,
               [.artifact, .cache, .browserClone, .browserCache, .temporary].contains(record.kind) {
                resumeErasure(record, folder: folder, identity: same ? id : nil, links: links, emit: onEvent)
                continue
            }
            guard same, let id else { continue }
            if var record = history.last(where: { $0.inode == id.inode }),
                      record.kind == .trashItem, record.method == .deletedFromTrash,
                      folder.lastPathComponent.hasPrefix("erase-") {
                record.freed = 0
                record.trashPath = folder.path
                record.trashProgress = TrashProgress(total: nil, removed: nil)
                recoverTrash([record])
                recoveredTrash = true
            } else if !isStopped {
                _ = try? trash(folder)
            }
        }
        if recoveredTrash { onEvent(.recoveredTrash) }
        return recoveredTrash
    }

    private func resumeErasure(_ original: CleanRecord, folder: URL, identity: Identity?, links: EraseLinks,
                               emit: @Sendable (CleanEvent) -> Void) {
        let item = Item(id: 0, path: original.path, kind: original.kind, label: original.label,
                        files: original.eraseProgress?.remaining ?? 0)
        guard let progress = original.eraseProgress, let digest = progress.remainingDigest,
              [.stopped, .denied, .io].contains(progress.issue) else {
            emit(.finished(item, .partial(original)))
            return
        }
        // A crash may leave a stale digest. Verify the entire remaining set
        // before authorizing even the first unlink. Only persist the outcome.
        guard let identity, identity.isDirectory, identity.inode == original.inode,
              identity.device == progress.device, identity.owner == getuid(),
              let plan = EraseTarget.read(folder.path, inode: original.inode, device: progress.device, links: links,
                                          isStopped: { self.isStopped || Task.isCancelled }),
              plan.remainingDigest(checkpoint: false) == digest else {
            if isStopped || Task.isCancelled { return }
            var record = original
            record.eraseProgress?.issue = .changed
            record.eraseProgress?.remainingDigest = nil
            record.eraseProgress?.total = nil
            if !History(support).append(record) { emit(.historyFailed) }
            emit(.finished(item, .partial(record)))
            return
        }
        if isStopped || Task.isCancelled { return }
        emit(.staged(item))
        emit(.finished(item, erase(original, item: item, plan: plan, emit: emit)))
    }

    /// Returns true when `item` will be erased directly rather than moved to Trash.
    public static func willEraseDirectly(_ item: Item, support: URL = Cleaner.defaultSupport) -> Bool {
        if item.isPermanentTrashDelete { return true }
        let canonicalSupport = URL(fileURLWithPath: Scanner.canonical(support.path), isDirectory: true)
        guard item.isDisposable,
              let supportDevice = Identity(canonicalSupport.deletingLastPathComponent().path)?.device,
              let itemDevice = item.device ?? Identity(item.path)?.device else {
            return false
        }
        return itemDevice == supportDevice
    }

    /// Lightweight recursive search for Git repositories/worktrees at or beneath `root` on `rootDevice`.
    private static func discoverRepositories(in root: String, rootDevice: dev_t, reader: DirectoryReader) -> [(path: String, style: Repository.Style)] {
        var found: [(path: String, style: Repository.Style)] = []
        var stack: [String] = [root]
        while let current = stack.popLast() {
            guard let id = Identity(current), !id.isSymlink, id.isDirectory, id.device == rootDevice else { continue }
            var gitFolder = false
            var gitFile = false
            var hasHead = false
            var bareFolders = 0
            var subdirs: [String] = []
            _ = reader.read(current) { ptr, entry in
                switch entry.kind {
                case .directory:
                    let name = String(cString: ptr)
                    if name == "." || name == ".." { return }
                    if name == ".git" {
                        gitFolder = true
                    } else {
                        if name == "objects" || name == "refs" { bareFolders += 1 }
                        subdirs.append(name)
                    }
                case .file:
                    if strcmp(ptr, ".git") == 0 { gitFile = true } else if strcmp(ptr, "HEAD") == 0 { hasHead = true }
                case .other:
                    if strcmp(ptr, ".git") == 0 { gitFile = true }
                }
            }
            if gitFolder {
                found.append((current, .standalone))
            } else if gitFile {
                if Scanner.isLinkedWorktree(current) {
                    found.append((current, .linked))
                } else if Scanner.gitFolder(of: current) != nil || Identity(current + "/.git")?.isSymlink == true {
                    found.append((current, .standalone))
                }
            } else if hasHead && bareFolders == 2 {
                found.append((current, .bare))
                continue
            }
            for name in subdirs where !SafetyPolicy.isPackageName(name) {
                stack.append(current + "/" + name)
            }
        }
        return found
    }

    /// Verifies that every existing ancestor directory of `path` is a real directory (not a symlink).
    /// Returns 0 on success (including missing trailing directories), or the POSIX errno otherwise.
    static func verifyNoSymlinkAncestors(of path: String) -> Int32 {
        guard path.hasPrefix("/") else { return EINVAL }
        let components = path.split(separator: "/", omittingEmptySubsequences: false).dropFirst().map(String.init)
        guard !components.isEmpty, !components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else { return EINVAL }
        var dirFD = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard dirFD >= 0 else { return errno }
        defer { close(dirFD) }
        for comp in components.dropLast() {
            let nextFD = openat(dirFD, comp, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if nextFD < 0 {
                let code = errno
                return code == ENOENT ? 0 : code
            }
            close(dirFD)
            dirFD = nextFD
        }
        return 0
    }

    /// Walks every path component with `O_NOFOLLOW` and verifies the target matches `(expectedInode, expectedDevice)` on the same device as its parent.
    /// Returns 0 on success, or the POSIX errno otherwise.
    static func verifyNoSymlinkTarget(_ path: String, expectedInode: UInt64, expectedDevice: dev_t?) -> Int32 {
        guard path.hasPrefix("/") else { return EINVAL }
        let components = path.split(separator: "/", omittingEmptySubsequences: false).dropFirst().map(String.init)
        guard let leaf = components.last, !components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else { return EINVAL }
        var dirFD = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard dirFD >= 0 else { return errno }
        defer { close(dirFD) }
        for comp in components.dropLast() {
            let nextFD = openat(dirFD, comp, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if nextFD < 0 { return errno }
            close(dirFD)
            dirFD = nextFD
        }
        var parentSt = stat()
        guard fstat(dirFD, &parentSt) == 0 else { return errno }
        var st = stat()
        guard fstatat(dirFD, leaf, &st, AT_SYMLINK_NOFOLLOW) == 0 else { return errno }
        guard (st.st_mode & S_IFMT) != S_IFLNK else { return ELOOP }
        guard parentSt.st_dev == st.st_dev else { return EXDEV }
        guard UInt64(st.st_ino) == expectedInode, expectedDevice.map({ $0 == st.st_dev }) ?? true else { return EINVAL }
        return 0
    }

    static func isTransientPOSIX(_ code: Int32) -> Bool {
        switch code {
        case EINTR, EBUSY, EAGAIN, ETXTBSY: true
        default: false
        }
    }

    /// Bounded retry with short backoff. Stops immediately when `isStopped` is true.
    @discardableResult
    static func retryTransient(attempts: Int = 5, isStopped: () -> Bool = { false }, _ body: () -> Int32) -> Int32 {
        var delay: UInt32 = 1_000
        var last: Int32 = -1
        for attempt in 0..<max(1, attempts) {
            if isStopped() {
                errno = EINTR
                return -1
            }
            last = body()
            if last == 0 { return 0 }
            let code = errno
            if !isTransientPOSIX(code) || attempt == attempts - 1 { return last }
            usleep(delay)
            delay = min(delay * 2, 16_000)
        }
        return last
    }

    /// Worker cap for `eraseTree`. Matches the scan thread budget so large trees cannot explode GCD.
    static var eraseWorkerLimit: Int { min(6, max(2, ProcessInfo.processInfo.activeProcessorCount)) }

    /// Renames without following symlinks and without overwriting any destination.
    static func move(_ source: String, _ target: String, allowPermissionChanges: Bool = true) throws {
        let flags = UInt32(RENAME_EXCL | RENAME_NOFOLLOW_ANY)
        if retryTransient({ renamex_np(source, target, flags) }) == 0 { return }
        if allowPermissionChanges, errno == EACCES, let id = Identity(source), !id.isSymlink {
            let mode = id.mode
            chmod(source, mode | S_IWUSR)
            if retryTransient({ renamex_np(source, target, flags) }) == 0 { return }
            let code = errno
            chmod(source, mode & 0o7777)
            errno = code
        }
        let originalErrno = errno
        if originalErrno == ENOTSUP,
           verifyNoSymlinkAncestors(of: source) == 0,
           verifyNoSymlinkAncestors(of: target) == 0,
           Identity(source)?.isSymlink == false,
           Identity(target) == nil {
            if retryTransient({ renamex_np(source, target, UInt32(RENAME_EXCL)) }) == 0 { return }
            if allowPermissionChanges, errno == ENOTSUP, Identity(target) == nil, retryTransient({ rename(source, target) }) == 0 { return }
            throw CleanFailure(message: String(cString: strerror(errno)))
        }
        throw CleanFailure(message: String(cString: strerror(originalErrno)))
    }

    // MARK: - Move to Trash

    func discard(_ item: Item, archive: String? = nil, id: UUID = UUID(), source: CleanSource? = nil, batch: UUID? = nil) throws -> CleanRecord {
        let linked = item.repositories.filter(\.linked).map(\.path)
        var links: [WorktreeLink] = []
        if !linked.isEmpty {
            guard let git = GitInspector.shared else { throw CleanFailure(message: "git") }
            links = try git.release(linked, in: item.path, name: "\(item.label)-\(id.uuidString.prefix(8))", keepState: archive != nil)
        }
        var record = CleanRecord(
            id: id,
            path: item.path,
            kind: item.kind,
            label: item.label,
            freed: item.freed,
            method: .trashed,
            inode: item.inode,
            worktrees: links,
            archive: archive,
            source: source ?? Self.inferSource(for: item)
        )
        record.batch = batch
        let verifyCode = Self.verifyNoSymlinkTarget(item.path, expectedInode: item.inode, expectedDevice: item.device.map { dev_t($0) })
        if verifyCode != 0 {
            GitInspector.shared?.reconnect(links, in: item.path)
            throw CleanFailure(message: verifyCode == ELOOP ? String(cString: strerror(ELOOP)) : "changed")
        }
        do {
            if archive != nil { History(support).append(record) }
            record.trashPath = try trash(URL(fileURLWithPath: item.path)).path
        } catch where Identity(item.path)?.inode == item.inode {
            GitInspector.shared?.reconnect(links, in: item.path)
            throw error
        } catch {
            // Item already moved despite reported error; preserve history and backup.
        }
        return record
    }

    // MARK: - Restore

    public enum RestoreFailure: Error, Equatable { case occupied, gone, denied }

    /// Returns false when files returned safely but linked worktree metadata could not reconnect.
    @discardableResult
    public func restore(_ record: CleanRecord) throws -> Bool {
        guard operationLock.try() else { throw RestoreFailure.denied }
        defer { operationLock.unlock() }
        guard record.method == .trashed else { throw RestoreFailure.gone }
        let ancestorCode = Self.verifyNoSymlinkAncestors(of: record.path)
        guard ancestorCode == 0 else {
            throw (ancestorCode == ELOOP || ancestorCode == EPERM || ancestorCode == EACCES || ancestorCode == ENOTDIR) ? RestoreFailure.denied : RestoreFailure.gone
        }
        guard Identity(record.path) == nil else { throw RestoreFailure.occupied }
        let folder = (record.path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        guard Self.verifyNoSymlinkAncestors(of: record.path) == 0 else { throw RestoreFailure.denied }
        var verifiedTrashPath: String?
        if let rawTrash = record.trashPath, let trashID = Identity(rawTrash), !trashID.isSymlink, trashID.inode == record.inode {
            let canonicalTrash = Scanner.canonical(rawTrash)
            if let canonID = Identity(canonicalTrash), !canonID.isSymlink, canonID.inode == record.inode {
                verifiedTrashPath = canonicalTrash
            }
        }
        var moved = false
        var code: Int32 = 0
        if let trashPath = verifiedTrashPath {
            errno = 0
            moved = renamex_np(trashPath, record.path, UInt32(RENAME_EXCL | RENAME_NOFOLLOW_ANY)) == 0
            code = errno
            if !moved && code == ENOTSUP,
               Self.verifyNoSymlinkAncestors(of: record.path) == 0,
               Identity(record.path) == nil {
                errno = 0
                moved = renamex_np(trashPath, record.path, UInt32(RENAME_EXCL)) == 0
                code = errno
                if !moved && code == ENOTSUP, Identity(record.path) == nil {
                    errno = 0
                    moved = rename(trashPath, record.path) == 0
                    code = errno
                }
            }
        }
        if moved {
            // Restored directly from Trash.
        } else if code == ELOOP {
            throw RestoreFailure.denied
        } else if let archive = record.archive, FileManager.default.fileExists(atPath: archive) {
            guard Self.verifyNoSymlinkAncestors(of: record.path) == 0 else { throw RestoreFailure.denied }
            try unpack(archive, to: record.path)
        } else {
            throw code == EPERM || code == EACCES ? RestoreFailure.denied : RestoreFailure.gone
        }
        let broken = record.worktrees.isEmpty ? [] : GitInspector.shared?.reconnect(record.worktrees, in: record.path) ?? record.worktrees
        History(support).markRestored(record.id)
        return broken.isEmpty
    }
}

extension Item {
    func hasAncestor(in folders: Set<String>) -> Bool {
        var folder = (path as NSString).deletingLastPathComponent
        while folder.count > 1 {
            if folders.contains(folder) { return true }
            folder = (folder as NSString).deletingLastPathComponent
        }
        return false
    }

    /// True when the item is already inside `~/.Trash` and cleaning it permanently deletes it.
    public var isPermanentTrashDelete: Bool {
        kind == .trashItem && verdict == .review && reasons == [.inTrash]
    }

    /// True for items that can be regenerated and erased directly when on the support volume.
    public var isDisposable: Bool {
        switch kind {
        case .artifact, .cache, .browserClone:
            !reasons.isEmpty && !reasons.contains { $0.verdict != .safe }
        case .browserCache:
            !reasons.contains { reason in
                if case .unreadable = reason { return true }
                return false
            }
        case .appCache, .appLog:
            false
        case .temporary:
            reasons == [.leftover]
        case .worktree, .oldInstaller, .trashItem, .largeFile, .folderItem, .xcodeData, .aiModel, .app, .appData, .agentJunk, .updaterResidual:
            false
        }
    }
}

/// Persistent cleaning history updated atomically after every item completes.
public struct History: Sendable {
    private static let lock = NSLock()
    private static let limit = 2000
    let url: URL

    public init(_ support: URL = Cleaner.defaultSupport) { url = support.appendingPathComponent("history.json") }

    public func load() -> [CleanRecord] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        guard var records = try? JSONDecoder().decode([CleanRecord].self, from: data) else { return [] }
        let staging = url.deletingLastPathComponent().appendingPathComponent("Removing")
        let names = Set((try? FileManager.default.contentsOfDirectory(atPath: staging.path)) ?? [])
        for index in records.indices where records[index].method == .erased {
            let name = "erase-" + records[index].id.uuidString
            if names.contains(name) {
                // Older releases saved the estimate as freed before starting deletion.
                if records[index].eraseProgress == nil {
                    let device = Identity(staging.path)?.device ?? -1
                    records[index].eraseProgress = EraseProgress(device: device, estimate: records[index].freed)
                }
                if records[index].eraseProgress?.remainingDigest == nil, records[index].eraseProgress?.issue != .changed {
                    records[index].eraseProgress?.issue = .unknown
                }
                records[index].freed = 0
            } else if records[index].eraseProgress != nil {
                // Missing after interruption is not proof that we completed deletion.
                records[index].eraseProgress?.issue = .unknown
                records[index].freed = 0
            }
        }
        return records
    }

    @discardableResult
    func append(_ record: CleanRecord) -> Bool { change { $0.removeAll { $0.id == record.id }; $0.append(record) } }
    func remove(_ id: UUID) { change { $0.removeAll { $0.id == id } } }

    func markRestored(_ id: UUID) {
        change { records in if let index = records.firstIndex(where: { $0.id == id }) { records[index].restored = true } }
    }

    @discardableResult
    private func change(_ body: (inout [CleanRecord]) -> Void) -> Bool {
        Self.lock.withLock {
            var records: [CleanRecord] = []
            if let id = Identity(url.path) {
                guard id.isRegularFile, let data = try? Data(contentsOf: url) else { return false }
                if let decoded = try? JSONDecoder().decode([CleanRecord].self, from: data) {
                    records = decoded
                } else {
                    guard (try? FileManager.default.copyItem(at: url, to: url.appendingPathExtension("unreadable"))) != nil else { return false }
                }
            } else if errno != ENOENT { return false }
            body(&records)
            let old = records.dropLast(Self.limit).filter {
                ($0.archive != nil && !$0.restored) || $0.eraseProgress != nil || ($0.trashProgress != nil && $0.trashPath != nil)
            }
            guard let data = try? JSONEncoder().encode(old + records.suffix(Self.limit)) else { return false }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            guard (try? data.write(to: url, options: .atomic)) != nil else { return false }
            chmod(url.path, 0o600)
            return true
        }
    }
}
