import Darwin
import Foundation

/// Read-only leftovers discovered for an `.app` bundle that was moved into `~/.Trash`.
public struct TrashedAppResiduals: Codable, Equatable, Identifiable, Sendable {
    public var appPath: String
    public var appName: String
    public var bundleID: String
    public var version: String?
    public var inode: UInt64
    public var detectedAt: Date
    /// Exclusively owned, readable `~/Library` leftovers. Nothing is ever removed automatically.
    public var items: [Item]
    /// Paths matched by app name alone; never pre-selected by default.
    public var guessed: Set<String>
    public var skippedSharedCount: Int
    public var uncountedCount: Int

    public init(
        appPath: String,
        appName: String,
        bundleID: String,
        version: String? = nil,
        inode: UInt64,
        detectedAt: Date = Date(),
        items: [Item],
        guessed: Set<String> = [],
        skippedSharedCount: Int = 0,
        uncountedCount: Int = 0
    ) {
        self.appPath = appPath
        self.appName = appName
        self.bundleID = bundleID
        self.version = version
        self.inode = inode
        self.detectedAt = detectedAt
        self.items = items
        self.guessed = guessed
        self.skippedSharedCount = skippedSharedCount
        self.uncountedCount = uncountedCount
    }

    public var id: String { "\(appPath)#\(inode)" }

    /// Only exclusive bundle-ID or alias matches may be pre-selected; name-only matches stay unchecked.
    public var preselectedPaths: [String] {
        items.filter { !guessed.contains($0.path) }.map(\.path)
    }

    public var totalSize: Int64 {
        items.reduce(0) { $0 + $1.size }
    }
}

public enum TrashMonitorState: String, Codable, Equatable, Sendable {
    case stopped
    case watching
    case accessDenied
    case unavailable
}

/// Discovers exclusively owned `~/Library` leftovers for a trashed `.app` bundle. Strictly read-only.
public enum TrashResidualFinder {
    static func isSharedProfileEntry(_ entryName: String) -> Bool {
        entryName.lowercased() == "firefox"
    }

    static func isProtectedLibraryEntry(_ entryName: String) -> Bool {
        let lower = entryName.lowercased()
        let leaf = (lower as NSString).lastPathComponent
        if lower.hasPrefix("com.apple.") || leaf.hasPrefix("com.apple.") { return true }
        return lower == "com.modainnovation.modaclean"
            || lower == "modaclean"
            || leaf == "com.modainnovation.modaclean"
            || leaf == "modaclean"
    }

    public static func findResiduals(
        forTrashedAppAt appPath: String,
        options: ScanOptions = ScanOptions(),
        support: URL = Cleaner.defaultSupport,
        fullDiskAccess: Bool? = nil
    ) -> TrashedAppResiduals? {
        let home = Scanner.canonical(options.home)
        let trashRoot = home + "/.Trash"
        let library = home + "/Library"
        let canonicalApp = Scanner.canonicalFresh(appPath)

        guard canonicalApp == appPath,
              Cleaner.verifyNoSymlinkAncestors(of: canonicalApp) == 0,
              (canonicalApp as NSString).deletingLastPathComponent == trashRoot,
              canonicalApp.lowercased().hasSuffix(".app"),
              let trashID = Identity(trashRoot),
              let appID = Identity(canonicalApp),
              !appID.isSymlink, appID.isDirectory, appID.device == trashID.device,
              let bundle = AppsScanner.readBundle(canonicalApp, preferBundleDisplayName: true),
              !bundle.app.bundleID.isEmpty,
              !Cleaner.isProtectedApp(bundle.app.bundleID) else {
            return nil
        }

        let bundleID = bundle.app.bundleID
        guard !Activity.current(runningAppsOverride: options.runningAppsOverride).isRunning(app: canonicalApp, bundleID: bundleID) else {
            return nil
        }

        let installed = AppsScanner.installed(options)
        // Skip drag-and-drop updates or duplicate copies where the same bundle ID is still installed.
        guard !installed.contains(where: { $0.app.bundleID.lowercased() == bundleID.lowercased() }) else {
            return nil
        }

        let matcher = AppsScanner.matcher([bundle] + installed)
        let hasFDA = fullDiskAccess ?? SpaceScanner.hasFullDiskAccess(home: options.home)
        let homeDevice = Identity(home)?.device
        let ownPaths = [support.path, Bundle.main.bundlePath].map(Scanner.canonical)
        func isOurs(_ path: String) -> Bool {
            ownPaths.contains { $0 == path || $0.hasPrefix(path + "/") || path.hasPrefix($0 + "/") }
        }

        let reader = DirectoryReader()
        var items: [Item] = []
        var guessed: Set<String> = []
        var skippedSharedCount = 0
        var uncountedCount = 0
        var nextID = 0

        func inspect(entryName: String, fullPath: String, readable: Bool) {
            if isProtectedLibraryEntry(entryName) || isOurs(fullPath) { return }
            if isSharedProfileEntry(entryName) {
                if SafetyPolicy.firefoxBundleIDs.contains(where: { $0.lowercased() == bundleID.lowercased() })
                    || matcher.match(entryName).owners.contains(0) {
                    skippedSharedCount += 1
                }
                return
            }

            let (owners, certain) = matcher.match(entryName)
            guard owners.contains(0) else { return }
            guard owners == [0] else {
                skippedSharedCount += 1
                return
            }

            guard let entryID = Identity(fullPath),
                  !entryID.isSymlink,
                  entryID.isDirectory || entryID.isRegularFile,
                  entryID.owner == getuid(),
                  entryID.device == homeDevice,
                  Scanner.canonicalFresh(fullPath) == fullPath,
                  !isOurs(fullPath),
                  !Cleaner.hasMount(inside: fullPath) else {
                return
            }

            guard readable else {
                uncountedCount += 1
                return
            }

            let size: Int64
            let freed: Int64
            let files: Int
            let modified: Date
            if entryID.isDirectory {
                let tree = MacJunkScanner.measureTree(fullPath, rootDevice: entryID.device, reader: reader)
                if tree.hasSymlinkEscape { return }
                if tree.files == 0 && tree.unreadable > 0 {
                    uncountedCount += 1
                    return
                }
                size = tree.size
                freed = tree.freed
                files = tree.files
                modified = tree.newest > 0 ? Date(timeIntervalSince1970: TimeInterval(tree.newest)) : entryID.modified
            } else {
                let alloc = DirectoryReader.allocatedSize(fullPath) ?? 0
                size = alloc
                freed = alloc
                files = 1
                modified = entryID.modified
            }

            var item = Item(
                id: nextID,
                path: fullPath,
                kind: .appData,
                label: (fullPath as NSString).lastPathComponent,
                freed: freed,
                size: size,
                files: files,
                inode: entryID.inode,
                device: Int32(entryID.device),
                modified: modified,
                verdict: .review,
                reasons: []
            )
            item.bundleID = bundleID
            nextID += 1
            items.append(item)
            if !certain { guessed.insert(fullPath) }
        }

        for place in AppsScanner.places {
            let folder = library + "/" + place
            let readable = hasFDA || !AppsScanner.guarded.contains(place)
            let isVendorContainer = place == "Application Support" || place == "Caches" || place == "Logs"
            for name in AppsScanner.names(in: folder) {
                if AppMatcher.vendors.contains(name), isVendorContainer {
                    for product in AppsScanner.names(in: folder + "/" + name) {
                        inspect(entryName: name + "/" + product, fullPath: "\(folder)/\(name)/\(product)", readable: readable)
                    }
                    continue
                }
                inspect(entryName: name, fullPath: "\(folder)/\(name)", readable: readable)
            }
        }

        guard !items.isEmpty else { return nil }
        items.sort { ($0.size, $1.path) > ($1.size, $0.path) }
        return TrashedAppResiduals(
            appPath: canonicalApp,
            appName: bundle.app.name,
            bundleID: bundleID,
            version: bundle.app.version,
            inode: appID.inode,
            detectedAt: Date(),
            items: items,
            guessed: guessed,
            skippedSharedCount: skippedSharedCount,
            uncountedCount: uncountedCount
        )
    }
}

/// Event-driven `~/.Trash` watcher that detects newly trashed `.app` bundles with zero busy polling.
public final class TrashAppMonitor: @unchecked Sendable {
    private let options: ScanOptions
    private let support: URL
    private let debounceInterval: TimeInterval
    private let selfUninstallTTL: TimeInterval
    private let fullDiskAccess: Bool?
    private let onDetected: @Sendable (TrashedAppResiduals) -> Void
    private let onStateChange: @Sendable (TrashMonitorState) -> Void
    private let queue = DispatchQueue(label: "com.modainnovation.modaclean.trash-monitor", qos: .utility)
    private let lock = NSLock()

    private var _state: TrashMonitorState = .stopped
    private var source: (any DispatchSourceFileSystemObject)?
    private var debounceWork: DispatchWorkItem?
    private var knownInodes: Set<UInt64> = []
    private var suppressedInodes: [UInt64: Date] = [:]
    private var suppressedBundleIDs: [String: Date] = [:]

    public var state: TrashMonitorState {
        lock.withLock { _state }
    }

    public init(
        options: ScanOptions = ScanOptions(),
        support: URL = Cleaner.defaultSupport,
        debounceInterval: TimeInterval = 0.75,
        selfUninstallTTL: TimeInterval = 60,
        fullDiskAccess: Bool? = nil,
        onDetected: @escaping @Sendable (TrashedAppResiduals) -> Void,
        onStateChange: @escaping @Sendable (TrashMonitorState) -> Void = { _ in }
    ) {
        self.options = options
        self.support = support
        self.debounceInterval = max(0.05, debounceInterval)
        self.selfUninstallTTL = max(1, selfUninstallTTL)
        self.fullDiskAccess = fullDiskAccess
        self.onDetected = onDetected
        self.onStateChange = onStateChange
    }

    deinit {
        lock.withLock {
            debounceWork?.cancel()
            debounceWork = nil
            source?.cancel()
            source = nil
        }
    }

    /// Suppresses duplicate prompts when modaClean itself trashes an app via its uninstaller.
    public func suppressSelfUninstall(inode: UInt64?, bundleID: String, now: Date = Date()) {
        let expiry = now.addingTimeInterval(selfUninstallTTL)
        let lowerID = bundleID.lowercased()
        lock.withLock {
            pruneSuppressed(now: now)
            if let inode, inode != 0 { suppressedInodes[inode] = expiry }
            if !lowerID.isEmpty { suppressedBundleIDs[lowerID] = expiry }
        }
    }

    @discardableResult
    public func start() -> TrashMonitorState {
        let previousSource: (any DispatchSourceFileSystemObject)? = lock.withLock {
            debounceWork?.cancel()
            debounceWork = nil
            defer { source = nil }
            return source
        }
        previousSource?.cancel()

        if fullDiskAccess == false {
            return transition(to: .accessDenied)
        }

        let trashPath = Scanner.canonical(options.home) + "/.Trash"
        let readFD = open(trashPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard readFD >= 0 else {
            let code = errno
            return transition(to: code == EPERM || code == EACCES ? .accessDenied : .unavailable)
        }
        close(readFD)

        let baseline = readTrashApps(at: trashPath)
        switch baseline {
        case .failure(let error):
            return transition(to: error.code == EPERM || error.code == EACCES ? .accessDenied : .unavailable)
        case .success(let apps):
            let watchFD = open(trashPath, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard watchFD >= 0 else {
                let code = errno
                return transition(to: code == EPERM || code == EACCES ? .accessDenied : .unavailable)
            }

            let newSource = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: watchFD,
                eventMask: [.write, .rename, .delete],
                queue: queue
            )
            newSource.setEventHandler { [weak self, weak newSource] in
                guard let self, let source = newSource else { return }
                let flags = source.data
                if flags.contains(.delete) || flags.contains(.rename) {
                    self.cancelAndTransition(to: .unavailable)
                    return
                }
                self.scheduleEvaluation()
            }
            newSource.setCancelHandler {
                close(watchFD)
            }

            lock.withLock {
                knownInodes = Set(apps.map(\.inode))
                source = newSource
            }
            newSource.resume()
            return transition(to: .watching)
        }
    }

    public func stop() {
        let activeSource: (any DispatchSourceFileSystemObject)? = lock.withLock {
            debounceWork?.cancel()
            debounceWork = nil
            knownInodes.removeAll()
            defer { source = nil }
            return source
        }
        activeSource?.cancel()
        _ = transition(to: .stopped)
    }

    private func cancelAndTransition(to next: TrashMonitorState) {
        let activeSource: (any DispatchSourceFileSystemObject)? = lock.withLock {
            debounceWork?.cancel()
            debounceWork = nil
            defer { source = nil }
            return source
        }
        activeSource?.cancel()
        _ = transition(to: next)
    }

    private func transition(to next: TrashMonitorState) -> TrashMonitorState {
        let changed = lock.withLock { () -> Bool in
            if _state == next { return false }
            _state = next
            return true
        }
        if changed { onStateChange(next) }
        return next
    }

    private func scheduleEvaluation() {
        lock.withLock {
            debounceWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                self?.evaluateTrash()
            }
            debounceWork = work
            queue.asyncAfter(deadline: .now() + debounceInterval, execute: work)
        }
    }

    private func evaluateTrash() {
        let isActive = lock.withLock { () -> Bool in
            debounceWork = nil
            return source != nil
        }
        guard isActive else { return }

        let trashPath = Scanner.canonical(options.home) + "/.Trash"
        switch readTrashApps(at: trashPath) {
        case .failure(let error):
            if error.code == EPERM || error.code == EACCES {
                cancelAndTransition(to: .accessDenied)
            }
            return
        case .success(let apps):
            let currentInodes = Set(apps.map(\.inode))
            let newApps: [(path: String, inode: UInt64)] = lock.withLock {
                // Prune removed inodes so restoring an app and trashing it again later triggers normally.
                knownInodes.formIntersection(currentInodes)
                var added: [(path: String, inode: UInt64)] = []
                for app in apps where knownInodes.insert(app.inode).inserted {
                    added.append(app)
                }
                return added
            }

            let now = Date()
            let history = History(support).load()
            for app in newApps {
                if isSuppressed(inode: app.inode, path: app.path, bundleID: nil, history: history, now: now) {
                    continue
                }
                guard let bundle = AppsScanner.readBundle(app.path, preferBundleDisplayName: true) else {
                    continue
                }
                if isSuppressed(inode: app.inode, path: app.path, bundleID: bundle.app.bundleID, history: history, now: now) {
                    continue
                }
                let effectiveFDA = fullDiskAccess ?? SpaceScanner.hasFullDiskAccess(home: options.home)
                if let residuals = TrashResidualFinder.findResiduals(
                    forTrashedAppAt: app.path,
                    options: options,
                    support: support,
                    fullDiskAccess: effectiveFDA
                ) {
                    onDetected(residuals)
                }
            }
        }
    }

    private func isSuppressed(
        inode: UInt64,
        path: String,
        bundleID: String?,
        history: [CleanRecord],
        now: Date
    ) -> Bool {
        let suppressedInMemory = lock.withLock { () -> Bool in
            pruneSuppressed(now: now)
            if suppressedInodes[inode] != nil { return true }
            if let lowerID = bundleID?.lowercased(), suppressedBundleIDs[lowerID] != nil { return true }
            return false
        }
        if suppressedInMemory { return true }

        return history.contains { record in
            guard record.source == .apps, record.kind == .app else { return false }
            let age = now.timeIntervalSince(record.date)
            guard age >= -5 && age <= selfUninstallTTL else { return false }
            return record.inode == inode || record.trashPath == path
        }
    }

    private func pruneSuppressed(now: Date) {
        suppressedInodes = suppressedInodes.filter { $0.value > now }
        suppressedBundleIDs = suppressedBundleIDs.filter { $0.value > now }
    }

    private struct POSIXFailure: Error {
        let code: Int32
    }

    private func readTrashApps(at trashPath: String) -> Result<[(path: String, inode: UInt64)], POSIXFailure> {
        let reader = DirectoryReader()
        var found: [(path: String, inode: UInt64)] = []
        let ok = reader.read(trashPath) { namePtr, entry in
            guard entry.kind == .directory else { return }
            let name = String(cString: namePtr)
            guard name != ".", name != "..", name.lowercased().hasSuffix(".app") else { return }
            let fullPath = trashPath + "/" + name
            guard let id = Identity(fullPath), !id.isSymlink, id.isDirectory, id.inode != 0 else { return }
            found.append((fullPath, id.inode))
        }
        if !ok, let err = reader.readError {
            return .failure(POSIXFailure(code: err))
        }
        found.sort { $0.path < $1.path }
        return .success(found)
    }
}
