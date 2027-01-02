import Darwin
import Foundation
import Synchronization

/// Measured disk usage summary for a single file or directory tree.
struct MeasuredTree: Sendable {
    var size: Int64 = 0
    var freed: Int64 = 0
    var files: Int = 0
    var directories: Int = 0
    var newest: Int = 0
    var unreadable: Int = 0
    var hasLocked: Bool = false
    var hasSymlinkEscape: Bool = false
}

/// Scans macOS System Junk: App Caches, Browser Caches, App Logs, Old Installers, and User Trash.
/// Strictly read-only and obeys `SafetyPolicy` hard denylists and running-app protection.
public final class MacJunkScanner: @unchecked Sendable {
    static let logFreshnessWindow: TimeInterval = 5 * 60
    static let installerSafeAge: TimeInterval = 7 * 86400

    private let options: ScanOptions
    private let support: String
    private let onEvent: @Sendable (ScanEvent) -> Void
    private let cancelled = Atomic(false)
    private let agentLock = NSLock()
    private var activeAgentScanner: AgentJunkScanner?
    private var nextID = 0
    private var stats = ScanStats()
    private var scanActivity: Activity?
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
        agentLock.withLock { activeAgentScanner?.cancel() }
    }

    public func run() -> (result: ScanResult, trashUnreadable: Bool)? {
        runScan(includingInstallers: true, installerNames: nil)
    }

    /// Caches, logs, and Trash. Installers are collected by the shared Home walk when requested.
    func runScan(includingInstallers: Bool, installerNames: [String]?) -> (result: ScanResult, trashUnreadable: Bool)? {
        setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_PROCESS, IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        let home = Scanner.canonical(options.home)
        let activity = Activity.current(runningAppsOverride: options.runningAppsOverride)
        scanActivity = activity
        let reader = DirectoryReader()
        let now = Date()

        var items: [Item] = []
        var skippedFolders: [String] = []
        var seenPaths: Set<String> = []

        // 1 & 2. Browser Caches + App Caches inside ~/Library/Caches
        let cachesPath = home + "/Library/Caches"
        if Self.isSafeChildDirectory(cachesPath, expectedParent: home + "/Library", home: home) {
            let cachesRoot = Scanner.canonical(cachesPath)
            scanCaches(
                root: cachesRoot,
                home: home,
                activity: activity,
                reader: reader,
                seenPaths: &seenPaths,
                into: &items
            )
        }
        guard !isCancelled else { return nil }
        onEvent(.progress(snapshot()))

        // 3. App Logs inside ~/Library/Logs
        let logsPath = home + "/Library/Logs"
        if Self.isSafeChildDirectory(logsPath, expectedParent: home + "/Library", home: home) {
            let logsRoot = Scanner.canonical(logsPath)
            scanLogs(
                root: logsRoot,
                home: home,
                now: now,
                activity: activity,
                reader: reader,
                into: &items
            )
        }
        guard !isCancelled else { return nil }
        onEvent(.progress(snapshot()))

        // 4. Old Installers inside ~/Downloads (only when protected folders are enabled)
        let downloadsPath = home + "/Downloads"
        if options.includeProtected {
            if includingInstallers, Self.isSafeChildDirectory(downloadsPath, expectedParent: home, home: home) {
                let downloadsRoot = Scanner.canonical(downloadsPath)
                scanInstallers(
                    root: downloadsRoot,
                    now: now,
                    activity: activity,
                    reader: reader,
                    names: installerNames,
                    into: &items
                )
            }
        } else {
            skippedFolders.append(downloadsPath)
        }
        guard !isCancelled else { return nil }
        onEvent(.progress(snapshot()))

        // 5. Report actual Trash access independently of the app-wide permission probe.
        let trashIssue = scanTrash(home: home, reader: reader, into: &items)
        guard !isCancelled else { return nil }

        // 6. Controlled updater residuals (Lark dual-client + Docker installer) and AI Agent junk.
        var existingPaths = Set(items.map(\.path))
        let updaterItems = AgentJunkScanner.scanUpdaterResiduals(
            home: home,
            support: support,
            now: now,
            activity: activity,
            reader: reader,
            isCancelled: { self.isCancelled },
            allocID: { self.allocID() },
            stats: &stats,
            onEvent: onEvent
        )
        for item in updaterItems where existingPaths.insert(item.path).inserted {
            items.append(item)
        }
        guard !isCancelled else { return nil }

        let agentScanner = AgentJunkScanner(options: options, support: URL(fileURLWithPath: support), now: now)
        agentLock.withLock { activeAgentScanner = agentScanner }
        defer { agentLock.withLock { if activeAgentScanner === agentScanner { activeAgentScanner = nil } } }
        guard let agentResult = agentScanner.run(activity: activity), !isCancelled else { return nil }
        stats.files += agentResult.stats.files
        stats.directories += agentResult.stats.directories
        stats.unreadable += agentResult.stats.unreadable
        for var item in agentResult.items where existingPaths.insert(item.path).inserted {
            item.id = allocID()
            items.append(item)
            onEvent(.item(item))
        }

        let finalStats = snapshot()
        onEvent(.progress(finalStats))
        var result = ScanResult(items: items, bundles: [], stats: finalStats, skippedFolders: skippedFolders)
        result.trashReadIssue = trashIssue
        return (result: result, trashUnreadable: trashIssue != nil)
    }

    /// Builds installer items from names already observed during the shared Home walk.
    func installers(named names: [String]) -> [Item]? {
        let home = Scanner.canonical(options.home)
        let downloadsPath = home + "/Downloads"
        guard options.includeProtected,
              Self.isSafeChildDirectory(downloadsPath, expectedParent: home, home: home) else { return [] }
        var items: [Item] = []
        scanInstallers(
            root: Scanner.canonical(downloadsPath),
            now: Date(),
            activity: scanActivity ?? Activity.current(runningAppsOverride: options.runningAppsOverride),
            reader: DirectoryReader(),
            names: names,
            into: &items
        )
        return isCancelled ? nil : items
    }

    /// Just the caches and logs, judged exactly as in System Junk. Nil when cancelled.
    func cachesAndLogs() -> [Item]? {
        let home = Scanner.canonical(options.home), reader = DirectoryReader()
        let activity = Activity.current(runningAppsOverride: options.runningAppsOverride)
        var items: [Item] = [], seen: Set<String> = []
        let caches = home + "/Library/Caches", logs = home + "/Library/Logs"
        if Self.isSafeChildDirectory(caches, expectedParent: home + "/Library", home: home) {
            scanCaches(root: Scanner.canonical(caches), home: home, activity: activity, reader: reader, seenPaths: &seen, into: &items)
        }
        if Self.isSafeChildDirectory(logs, expectedParent: home + "/Library", home: home) {
            scanLogs(root: Scanner.canonical(logs), home: home, now: Date(), activity: activity, reader: reader, into: &items)
        }
        return isCancelled ? nil : items
    }

    private var isCancelled: Bool { cancelled.load(ordering: .relaxed) }

    func currentStats() -> ScanStats { snapshot() }

    private func snapshot() -> ScanStats {
        var copy = stats
        copy.seconds = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1e9
        return copy
    }

    private func allocID() -> Int {
        defer { nextID += 1 }
        return nextID
    }

    // MARK: - Caches

    private func scanCaches(
        root cachesRoot: String,
        home: String,
        activity: Activity,
        reader: DirectoryReader,
        seenPaths: inout Set<String>,
        into items: inout [Item]
    ) {
        guard let rootDevice = Identity(cachesRoot)?.device else { return }

        // First collect explicit top-level directory names without following symlinks.
        var topNames: [String] = []
        _ = reader.read(cachesRoot) { namePtr, entry in
            guard entry.kind == .directory else { return }
            let name = String(cString: namePtr)
            if name == "." || name == ".." { return }
            topNames.append(name)
        }
        topNames.sort()

        for name in topNames {
            if isCancelled { return }
            let childPath = cachesRoot + "/" + name
            guard let id = Identity(childPath), !id.isSymlink, id.isDirectory, id.device == rootDevice else { continue }
            let canonical = Scanner.canonical(childPath)
            guard SafetyPolicy.isInsideRoot(canonical, root: cachesRoot) else { continue }
            if SafetyPolicy.isDeniedCacheName(name) || SafetyPolicy.isDeniedPath(canonical, home: home, support: support) {
                continue
            }

            if name.lowercased() == "com.openai.codex" {
                scanCodexCacheContainer(
                    path: canonical,
                    cachesRoot: cachesRoot,
                    rootDevice: rootDevice,
                    home: home,
                    activity: activity,
                    reader: reader,
                    seenPaths: &seenPaths,
                    into: &items
                )
                continue
            }

            if SafetyPolicy.browserContainerNames.contains(name) {
                scanBrowserContainer(
                    name: name,
                    path: canonical,
                    cachesRoot: cachesRoot,
                    rootDevice: rootDevice,
                    home: home,
                    activity: activity,
                    reader: reader,
                    seenPaths: &seenPaths,
                    into: &items
                )
                continue
            }

            if let browserSpec = SafetyPolicy.browserCaches.first(where: { $0.relativePath == name }) {
                if name == "com.apple.Safari" {
                    // Opening Safari's cache may return EPERM without Full Disk Access; skip silently.
                    let fd = open(canonical, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    if fd < 0 { continue }
                    close(fd)
                }
                guard seenPaths.insert(canonical).inserted else { continue }
                if let item = buildCacheItem(
                    path: canonical,
                    label: browserSpec.label,
                    kind: .browserCache,
                    identity: id,
                    rootDevice: rootDevice,
                    activity: activity,
                    reader: reader,
                    browserBundleIDs: browserSpec.bundleIDs,
                    browserNames: browserSpec.names
                ) {
                    items.append(item)
                    onEvent(.item(item))
                }
                continue
            }

            guard seenPaths.insert(canonical).inserted else { continue }
            if let item = buildCacheItem(
                path: canonical,
                label: name,
                kind: .appCache,
                identity: id,
                rootDevice: rootDevice,
                activity: activity,
                reader: reader,
                costly: Self.isCostlyCache(path: canonical, home: home)
            ) {
                items.append(item)
                onEvent(.item(item))
            }
        }
    }

    private func scanBrowserContainer(
        name containerName: String,
        path containerPath: String,
        cachesRoot: String,
        rootDevice: dev_t,
        home: String,
        activity: Activity,
        reader: DirectoryReader,
        seenPaths: inout Set<String>,
        into items: inout [Item]
    ) {
        if containerName == "Firefox" {
            // Strictly inspect ONLY Firefox/Profiles/*/cache2 — never cookies, logins, or profiles.
            let profilesPath = containerPath + "/Profiles"
            guard let profilesID = Identity(profilesPath), !profilesID.isSymlink, profilesID.isDirectory, profilesID.device == rootDevice else { return }
            let canonicalProfiles = Scanner.canonical(profilesPath)
            guard SafetyPolicy.isInsideRoot(canonicalProfiles, root: cachesRoot) else { return }

            var profiles: [String] = []
            _ = reader.read(canonicalProfiles) { ptr, entry in
                guard entry.kind == .directory else { return }
                let profile = String(cString: ptr)
                if profile != "." && profile != ".." { profiles.append(profile) }
            }
            for profile in profiles.sorted() {
                if isCancelled { return }
                let cache2Path = canonicalProfiles + "/" + profile + "/cache2"
                guard let id = Identity(cache2Path), !id.isSymlink, id.isDirectory, id.device == rootDevice else { continue }
                let canonical = Scanner.canonical(cache2Path)
                guard SafetyPolicy.isInsideRoot(canonical, root: cachesRoot),
                      SafetyPolicy.isAllowedBrowserCachePath(canonical, cachesRoot: cachesRoot),
                      seenPaths.insert(canonical).inserted else { continue }
                let label = profiles.count > 1 ? "Firefox (\(profile))" : "Firefox"
                if let item = buildCacheItem(
                    path: canonical,
                    label: label,
                    kind: .browserCache,
                    identity: id,
                    rootDevice: rootDevice,
                    activity: activity,
                    reader: reader,
                    browserBundleIDs: SafetyPolicy.firefoxBundleIDs,
                    browserNames: SafetyPolicy.firefoxNames
                ) {
                    items.append(item)
                    onEvent(.item(item))
                }
            }
            return
        }

        // Google / BraveSoftware container directories: match known browser subdirs first, then other non-denylisted subdirs.
        var subNames: [String] = []
        _ = reader.read(containerPath) { ptr, entry in
            guard entry.kind == .directory else { return }
            let sub = String(cString: ptr)
            if sub != "." && sub != ".." { subNames.append(sub) }
        }
        for sub in subNames.sorted() {
            if isCancelled { return }
            let subPath = containerPath + "/" + sub
            guard let id = Identity(subPath), !id.isSymlink, id.isDirectory, id.device == rootDevice else { continue }
            let canonical = Scanner.canonical(subPath)
            let relative = containerName + "/" + sub
            guard SafetyPolicy.isInsideRoot(canonical, root: cachesRoot),
                  !SafetyPolicy.isDeniedCacheName(sub),
                  !SafetyPolicy.isDeniedCacheName(relative),
                  !SafetyPolicy.isDeniedPath(canonical, home: home, support: support),
                  seenPaths.insert(canonical).inserted else { continue }
            if let spec = SafetyPolicy.browserCaches.first(where: { $0.relativePath == relative }) {
                if let item = buildCacheItem(
                    path: canonical,
                    label: spec.label,
                    kind: .browserCache,
                    identity: id,
                    rootDevice: rootDevice,
                    activity: activity,
                    reader: reader,
                    browserBundleIDs: spec.bundleIDs,
                    browserNames: spec.names
                ) {
                    items.append(item)
                    onEvent(.item(item))
                }
            } else {
                if let item = buildCacheItem(
                    path: canonical,
                    label: relative,
                    kind: .appCache,
                    identity: id,
                    rootDevice: rootDevice,
                    activity: activity,
                    reader: reader
                ) {
                    items.append(item)
                    onEvent(.item(item))
                }
            }
        }
    }

    /// Splits `~/Library/Caches/com.openai.codex` so `org.sparkle-project.Sparkle` is owned exclusively by `AgentJunkScanner`.
    private func scanCodexCacheContainer(
        path containerPath: String,
        cachesRoot: String,
        rootDevice: dev_t,
        home: String,
        activity: Activity,
        reader: DirectoryReader,
        seenPaths: inout Set<String>,
        into items: inout [Item]
    ) {
        var subNames: [String] = []
        _ = reader.read(containerPath) { ptr, entry in
            guard entry.kind == .directory else { return }
            let sub = String(cString: ptr)
            if sub != "." && sub != ".." { subNames.append(sub) }
        }
        for sub in subNames.sorted() {
            if isCancelled { return }
            // Sparkle updater cache is exclusively scanned & deduplicated by AgentJunkScanner.
            if sub.lowercased() == "org.sparkle-project.sparkle" { continue }
            let subPath = containerPath + "/" + sub
            guard let id = Identity(subPath), !id.isSymlink, id.isDirectory, id.device == rootDevice else { continue }
            let canonical = Scanner.canonical(subPath)
            guard SafetyPolicy.isInsideRoot(canonical, root: cachesRoot),
                  !SafetyPolicy.isDeniedCacheName(sub),
                  !SafetyPolicy.isDeniedPath(canonical, home: home, support: support),
                  seenPaths.insert(canonical).inserted else { continue }
            if let item = buildCacheItem(
                path: canonical,
                label: "com.openai.codex/\(sub)",
                kind: .appCache,
                identity: id,
                rootDevice: rootDevice,
                activity: activity,
                reader: reader,
                appLookupName: "com.openai.codex"
            ) {
                items.append(item)
                onEvent(.item(item))
            }
        }
    }

    private func buildCacheItem(
        path: String,
        label: String,
        kind: Kind,
        identity: Identity,
        rootDevice: dev_t,
        activity: Activity,
        reader: DirectoryReader,
        browserBundleIDs: [String] = [],
        browserNames: [String] = [],
        costly: Bool = false,
        appLookupName: String? = nil
    ) -> Item? {
        let measured = Self.measureTree(path, rootDevice: rootDevice, reader: reader) { isCancelled }
        stats.files += measured.files
        stats.directories += measured.directories
        stats.unreadable += measured.unreadable
        guard !isCancelled, measured.size > 0 || measured.unreadable > 0 else { return nil }

        let modified = measured.newest > 0 ? Date(timeIntervalSince1970: TimeInterval(measured.newest)) : identity.modified
        let cacheName = appLookupName ?? (path as NSString).lastPathComponent
        var reasons: [Reason] = []
        let verdict: Verdict
        if let app = activity.runningApp(forCacheName: cacheName, path: path, browserBundleIDs: browserBundleIDs, browserNames: browserNames) {
            reasons.append(.appRunning(app))
            verdict = .inUse
        } else if measured.unreadable > 0 || costly {
            if measured.unreadable > 0 { reasons.append(.unreadable(measured.unreadable)) }
            if costly { reasons.append(.costly) }
            reasons.append(kind == .browserCache ? .browserCache : .appCache)
            verdict = .review
        } else {
            reasons.append(kind == .browserCache ? .browserCache : .appCache)
            verdict = .safe
        }

        return Item(
            id: allocID(),
            path: path,
            kind: kind,
            label: label,
            freed: measured.freed,
            size: measured.size,
            files: measured.files,
            inode: identity.inode,
            device: Int32(identity.device),
            modified: modified,
            verdict: verdict,
            reasons: reasons
        )
    }

    // MARK: - Logs

    private func scanLogs(
        root logsRoot: String,
        home: String,
        now: Date,
        activity: Activity,
        reader: DirectoryReader,
        into items: inout [Item]
    ) {
        guard let rootDevice = Identity(logsRoot)?.device else { return }
        var entries: [(name: String, isDir: Bool, allocated: Int64, modified: Int)] = []
        _ = reader.read(logsRoot) { ptr, entry in
            guard entry.kind == .file || entry.kind == .directory else { return }
            let name = String(cString: ptr)
            if name == "." || name == ".." || name == ".DS_Store" { return }
            entries.append((name, entry.kind == .directory, entry.allocated, entry.modified))
        }

        for entry in entries.sorted(by: { $0.name < $1.name }) {
            if isCancelled { return }
            let childPath = logsRoot + "/" + entry.name
            guard let id = Identity(childPath), !id.isSymlink, !id.isLocked, id.device == rootDevice else { continue }
            let canonical = Scanner.canonical(childPath)
            guard SafetyPolicy.isInsideRoot(canonical, root: logsRoot),
                  !SafetyPolicy.isDeniedPath(canonical, home: home, support: support) else { continue }

            if entry.isDir, entry.name.lowercased() == "com.openai.codex" {
                scanCodexLogContainer(
                    path: canonical,
                    logsRoot: logsRoot,
                    rootDevice: rootDevice,
                    home: home,
                    now: now,
                    activity: activity,
                    reader: reader,
                    into: &items
                )
                continue
            }

            let measured: MeasuredTree
            if entry.isDir {
                guard id.isDirectory else { continue }
                measured = Self.measureTree(canonical, rootDevice: rootDevice, reader: reader) { isCancelled }
                stats.files += measured.files
                stats.directories += measured.directories
                stats.unreadable += measured.unreadable
                if measured.unreadable > 0 || measured.hasLocked { continue }
            } else {
                guard id.isRegularFile else { continue }
                guard access(canonical, R_OK) == 0 else { continue }
                let alloc = DirectoryReader.allocatedSize(canonical) ?? entry.allocated
                measured = MeasuredTree(size: alloc, freed: alloc, files: 1, directories: 0, newest: max(entry.modified, Int(id.modified.timeIntervalSince1970)))
                stats.files += 1
            }

            guard !isCancelled, measured.size > 0 else { continue }
            let modifiedDate = measured.newest > 0 ? Date(timeIntervalSince1970: TimeInterval(measured.newest)) : id.modified
            // Skip logs touched in the last 5 minutes.
            if now.timeIntervalSince(modifiedDate) < Self.logFreshnessWindow { continue }

            let reasons: [Reason]
            let verdict: Verdict
            let activeOwner: String? = entry.isDir
                ? activity.runningApp(forCacheName: entry.name, path: canonical)
                : activity.user(of: canonical)
            if let proc = activeOwner {
                reasons = [.appRunning(proc)]
                verdict = .inUse
            } else {
                reasons = [.appLog]
                verdict = .safe
            }

            let item = Item(
                id: allocID(),
                path: canonical,
                kind: .appLog,
                label: entry.name,
                freed: measured.freed,
                size: measured.size,
                files: measured.files,
                inode: id.inode,
                device: Int32(id.device),
                modified: modifiedDate,
                verdict: verdict,
                reasons: reasons
            )
            items.append(item)
            onEvent(.item(item))
        }
    }

    /// Splits `~/Library/Logs/com.openai.codex` by child entry so past-year folders belong exclusively to `AgentJunkScanner`.
    private func scanCodexLogContainer(
        path containerPath: String,
        logsRoot: String,
        rootDevice: dev_t,
        home: String,
        now: Date,
        activity: Activity,
        reader: DirectoryReader,
        into items: inout [Item]
    ) {
        var entries: [(name: String, isDir: Bool, allocated: Int64, modified: Int)] = []
        _ = reader.read(containerPath) { ptr, entry in
            guard entry.kind == .file || entry.kind == .directory else { return }
            let name = String(cString: ptr)
            if name == "." || name == ".." || name == ".DS_Store" { return }
            entries.append((name, entry.kind == .directory, entry.allocated, entry.modified))
        }

        for entry in entries.sorted(by: { $0.name < $1.name }) {
            if isCancelled { return }
            // Past-year logs are owned exclusively by AgentJunkScanner and remain cleanable while Codex runs.
            if entry.isDir, SafetyPolicy.isPastYearDirectory(entry.name, now: now) { continue }
            let childPath = containerPath + "/" + entry.name
            guard let id = Identity(childPath), !id.isSymlink, !id.isLocked, id.device == rootDevice else { continue }
            let canonical = Scanner.canonical(childPath)
            guard SafetyPolicy.isInsideRoot(canonical, root: logsRoot),
                  !SafetyPolicy.isDeniedPath(canonical, home: home, support: support) else { continue }

            let measured: MeasuredTree
            if entry.isDir {
                guard id.isDirectory else { continue }
                measured = Self.measureTree(canonical, rootDevice: rootDevice, reader: reader) { isCancelled }
                stats.files += measured.files
                stats.directories += measured.directories
                stats.unreadable += measured.unreadable
                if measured.unreadable > 0 || measured.hasLocked { continue }
            } else {
                guard id.isRegularFile, access(canonical, R_OK) == 0 else { continue }
                let alloc = DirectoryReader.allocatedSize(canonical) ?? entry.allocated
                measured = MeasuredTree(size: alloc, freed: alloc, files: 1, directories: 0, newest: max(entry.modified, Int(id.modified.timeIntervalSince1970)))
                stats.files += 1
            }

            guard !isCancelled, measured.size > 0 else { continue }
            let modifiedDate = measured.newest > 0 ? Date(timeIntervalSince1970: TimeInterval(measured.newest)) : id.modified
            if now.timeIntervalSince(modifiedDate) < Self.logFreshnessWindow { continue }

            let reasons: [Reason]
            let verdict: Verdict
            if let proc = activity.runningApp(forCacheName: "com.openai.codex", path: canonical) {
                reasons = [.appRunning(proc)]
                verdict = .inUse
            } else {
                reasons = [.appLog]
                verdict = .safe
            }

            let item = Item(
                id: allocID(),
                path: canonical,
                kind: .appLog,
                label: "com.openai.codex/\(entry.name)",
                freed: measured.freed,
                size: measured.size,
                files: measured.files,
                inode: id.inode,
                device: Int32(id.device),
                modified: modifiedDate,
                verdict: verdict,
                reasons: reasons
            )
            items.append(item)
            onEvent(.item(item))
        }
    }

    // MARK: - Old Installers

    private func scanInstallers(
        root downloadsRoot: String,
        now: Date,
        activity: Activity,
        reader: DirectoryReader,
        names: [String]? = nil,
        into items: inout [Item]
    ) {
        guard let rootDevice = Identity(downloadsRoot)?.device else { return }
        var candidates: [(name: String, isDir: Bool, allocated: Int64, modified: Int)] = []
        if let names {
            for name in names {
                let ext = (name as NSString).pathExtension.lowercased()
                guard ext == "dmg" || ext == "pkg" else { continue }
                let childPath = downloadsRoot + "/" + name
                guard let id = Identity(childPath), !id.isSymlink, id.device == rootDevice else { continue }
                if id.isDirectory && ext != "pkg" { continue }
                guard id.isDirectory || id.isRegularFile else { continue }
                candidates.append((name, id.isDirectory, DirectoryReader.allocatedSize(childPath) ?? 0, Int(id.modified.timeIntervalSince1970)))
            }
        } else {
            _ = reader.read(downloadsRoot) { ptr, entry in
                guard entry.kind == .file || entry.kind == .directory else { return }
                let name = String(cString: ptr)
                let ext = (name as NSString).pathExtension.lowercased()
                guard ext == "dmg" || ext == "pkg" else { return }
                if entry.kind == .directory && ext != "pkg" { return }
                candidates.append((name, entry.kind == .directory, entry.allocated, entry.modified))
            }
        }

        for entry in candidates.sorted(by: { $0.name < $1.name }) {
            if isCancelled { return }
            let childPath = downloadsRoot + "/" + entry.name
            guard let id = Identity(childPath), !id.isSymlink, id.device == rootDevice else { continue }
            let canonical = Scanner.canonical(childPath)
            guard SafetyPolicy.isInsideRoot(canonical, root: downloadsRoot) else { continue }

            let measured: MeasuredTree
            if entry.isDir {
                guard id.isDirectory else { continue }
                measured = Self.measureTree(canonical, rootDevice: rootDevice, reader: reader) { isCancelled }
                stats.files += measured.files
                stats.directories += measured.directories
            } else {
                guard id.isRegularFile else { continue }
                let alloc = DirectoryReader.allocatedSize(canonical) ?? entry.allocated
                measured = MeasuredTree(size: alloc, freed: alloc, files: 1, directories: 0, newest: max(entry.modified, Int(id.modified.timeIntervalSince1970)))
                stats.files += 1
            }

            guard !isCancelled, measured.size > 0 else { continue }
            let modifiedDate = entry.isDir && measured.newest > 0 ? max(id.modified, Date(timeIntervalSince1970: TimeInterval(measured.newest))) : id.modified
            let age = now.timeIntervalSince(modifiedDate)
            let reasons: [Reason]
            let verdict: Verdict
            if let proc = activity.user(of: canonical) {
                reasons = [.appRunning(proc)]
                verdict = .inUse
            } else if age > Self.installerSafeAge {
                reasons = [.oldInstaller(max(8, Int(age / 86400)))]
                verdict = .safe
            } else {
                reasons = [.recentInstaller]
                verdict = .review
            }

            let ext = (entry.name as NSString).pathExtension.lowercased()
            let item = Item(
                id: allocID(),
                path: canonical,
                kind: .oldInstaller,
                label: entry.name,
                freed: measured.freed,
                size: measured.size,
                files: measured.files,
                inode: id.inode,
                device: Int32(id.device),
                modified: modifiedDate,
                accessed: id.accessed,
                mainType: ext,
                fileKind: FileCategory.categorize(extension: ext),
                verdict: verdict,
                reasons: reasons
            )
            items.append(item)
            onEvent(.item(item))
        }
    }

    // MARK: - Trash

    private func scanTrash(home: String, reader: DirectoryReader, into items: inout [Item]) -> TrashReadIssue? {
        func issue(for code: Int32?) -> TrashReadIssue {
            code == EPERM || code == EACCES ? .accessDenied : .incomplete
        }

        let trashPath = home + "/.Trash"
        let fd = open(trashPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            let code = errno
            return code == ENOENT ? nil : issue(for: code)
        }
        close(fd)

        let trashRoot = Scanner.canonical(trashPath)
        guard SafetyPolicy.isInsideRoot(trashRoot, root: home) else { return .incomplete }
        guard let rootDevice = Identity(trashRoot)?.device else { return issue(for: errno) }

        var entries: [(name: String, allocated: Int64, modified: Int)] = []
        let complete = reader.read(trashRoot) { ptr, entry in
            guard entry.kind == .file || entry.kind == .directory else { return }
            let name = String(cString: ptr)
            if name == "." || name == ".." || name == ".DS_Store" || name == ".localized" { return }
            entries.append((name, entry.allocated, entry.modified))
        }
        var readIssue: TrashReadIssue?
        if !complete {
            readIssue = entries.isEmpty ? issue(for: reader.readError) : .incomplete
        }

        for entry in entries.sorted(by: { $0.name < $1.name }) {
            if isCancelled { return nil }
            let childPath = trashRoot + "/" + entry.name
            guard let id = Identity(childPath) else {
                if errno != ENOENT { readIssue = .incomplete }
                continue
            }
            guard !id.isSymlink, id.device == rootDevice else { continue }
            let canonical = Scanner.canonical(childPath)
            guard SafetyPolicy.isInsideRoot(canonical, root: trashRoot) else { continue }

            let measured: MeasuredTree
            if id.isDirectory {
                measured = Self.measureTree(canonical, rootDevice: rootDevice, reader: reader) { isCancelled }
                stats.files += measured.files
                stats.directories += measured.directories
                stats.unreadable += measured.unreadable
            } else if id.isRegularFile {
                let alloc = DirectoryReader.allocatedSize(canonical) ?? entry.allocated
                measured = MeasuredTree(size: alloc, freed: alloc, files: 1, directories: 0, newest: max(entry.modified, Int(id.modified.timeIntervalSince1970)))
                stats.files += 1
            } else {
                continue
            }

            let incomplete = measured.unreadable > 0 || measured.hasSymlinkEscape
            if incomplete { readIssue = .incomplete }
            guard !isCancelled, incomplete || measured.size > 0 || measured.files > 0 else { continue }
            let modifiedDate = measured.newest > 0 ? Date(timeIntervalSince1970: TimeInterval(measured.newest)) : id.modified
            let ext = id.isDirectory ? nil : (entry.name as NSString).pathExtension.lowercased()
            // Trash items are NEVER auto-selected and always require explicit confirmation.
            let item = Item(
                id: allocID(),
                path: canonical,
                kind: .trashItem,
                label: entry.name,
                freed: incomplete ? 0 : measured.freed,
                size: measured.size,
                files: measured.files,
                inode: id.inode,
                device: Int32(id.device),
                modified: modifiedDate,
                accessed: id.accessed,
                mainType: ext,
                fileKind: ext.map(FileCategory.categorize(extension:)),
                verdict: incomplete ? .keep : .review,
                reasons: incomplete ? [.unreadable(max(1, measured.unreadable))] : [.inTrash]
            )
            items.append(item)
            onEvent(.item(item))
        }
        return readIssue
    }

    // MARK: - Helpers

    static func isCostlyCache(path: String, home: String) -> Bool {
        Places.isCostlyCache(path: path, home: home)
    }

    private static func isSafeChildDirectory(_ path: String, expectedParent: String, home: String) -> Bool {
        guard let id = Identity(path), !id.isSymlink, id.isDirectory else { return false }
        let canonical = Scanner.canonical(path)
        let parentCanonical = Scanner.canonical(expectedParent)
        return SafetyPolicy.isInsideRoot(canonical, root: parentCanonical)
            && SafetyPolicy.isInsideRoot(canonical, root: home)
    }

    /// Walks a directory tree without following symlinks, crossing mounts, or reading dataless placeholders.
    static func measureTree(
        _ root: String,
        rootDevice: dev_t,
        reader: DirectoryReader,
        trashRemoval: TrashRemoval? = nil,
        isCancelled: () -> Bool = { false }
    ) -> MeasuredTree {
        var result = MeasuredTree()
        var shareCounts: [ShareKey: (bytes: Int64, count: UInt32, total: UInt32)] = [:]
        var stack: [(path: String, expected: Int?)] = [(root, nil)]

        while let current = stack.popLast() {
            if isCancelled() { return result }
            guard let id = Identity(current.path), !id.isSymlink, id.device == rootDevice else {
                result.hasSymlinkEscape = true
                continue
            }
            if id.isLocked { result.hasLocked = true }
            result.directories += 1
            var subdirs: [(String, Int?)] = []

            let complete = reader.read(current.path, expecting: trashRemoval == nil ? current.expected : nil) { ptr, entry in
                if let trashRemoval, !trashRemoval.include(current.path + "/" + String(cString: ptr), inode: entry.fileID) {
                    result.hasLocked = true
                }
                result.newest = max(result.newest, entry.modified)
                switch entry.kind {
                case .directory:
                    let name = String(cString: ptr)
                    if name != "." && name != ".." {
                        subdirs.append((current.path + "/" + name, entry.children))
                    }
                case .file:
                    result.files += 1
                    result.size += entry.allocated
                    if entry.links > 1 {
                        let bytes = entry.cloneRefs > 1 ? 0 : entry.allocated
                        shareCounts[ShareKey(id: entry.fileID, hardLink: true), default: (bytes, 0, entry.links)].count += 1
                    } else if entry.cloneRefs > 1 {
                        shareCounts[ShareKey(id: entry.cloneID, hardLink: false), default: (entry.allocated, 0, entry.cloneRefs)].count += 1
                    } else if entry.mayShare && entry.allocated >= 1 << 20 {
                        result.freed += DirectoryReader.privateSize(current.path + "/" + String(cString: ptr)) ?? 0
                    } else {
                        result.freed += entry.allocated
                    }
                case .other:
                    break
                }
            }
            if !complete { result.unreadable += 1 }
            stack.append(contentsOf: subdirs)
        }

        for share in shareCounts.values where share.count >= share.total {
            result.freed += share.bytes
        }
        return result
    }

    private struct ShareKey: Hashable {
        var id: UInt64
        var hardLink: Bool
    }
}
