import AppKit
import CleanCore
import Foundation
import ModaAppCore
import Observation

@MainActor
@Observable
final class CleanModel {
    static let smallSize: Int64 = ScanSnapshot.smallSize
    static let refreshInterval: TimeInterval = 600
    static let maxRecentFolders = 5
    /// Streaming UI commits stay between 4 Hz and 8 Hz so the main thread is not rebuilt every scanner tick.
    static let snapshotInterval: Duration = .milliseconds(160)

    static let modeKey = "cleanMode"
    static let autoScanKey = "autoScanOnLaunch"
    static let protectedKey = "includesProtected"
    static let trashMonitorKey = "trashResidualMonitorEnabled"
    static let excludedKey = "excludedPaths"
    static let recentFoldersKey = "recentCustomFolders"

    nonisolated static var isTestOrSandboxProcess: Bool {
        let env = ProcessInfo.processInfo.environment
        return env["XCTestConfigurationFilePath"] != nil
            || env["MODACLEAN_SANDBOX"] != nil
            || NSClassFromString("XCTestCase") != nil
    }

    typealias TrashMonitorFactory = (
        _ options: ScanOptions,
        _ support: URL,
        _ fullDiskAccess: Bool?,
        _ onDetected: @escaping @Sendable (TrashedAppResiduals) -> Void,
        _ onStateChange: @escaping @Sendable (TrashMonitorState) -> Void
    ) -> TrashAppMonitor

    // MARK: - Navigation & Shared Preferences

    var mode: CleanMode = .devAI {
        didSet {
            guard mode != oldValue else { return }
            defaults?.set(mode.rawValue, forKey: Self.modeKey)
            focused = nil
            if !Page.all(for: mode).contains(page) {
                page = .overview
            }
            refreshDerived()
        }
    }

    var page = Page.overview {
        didSet {
            if page != oldValue {
                focused = nil
                refreshDerived()
            }
        }
    }

    var section: Verdict {
        get { if case .verdict(let verdict) = page { verdict } else { .safe } }
        set { page = .verdict(newValue) }
    }

    var query = "" { didSet { if query != oldValue { rebuildDev() } } }
    var devFilter: DevItemFilter = .all { didSet { if devFilter != oldValue { rebuildDev() } } }
    var devSort: DevItemSort = .largest { didSet { if devSort != oldValue { rebuildDev() } } }
    var macJunkQuery = "" { didSet { if macJunkQuery != oldValue { rebuildMac() } } }
    var largeQuery = "" { didSet { if largeQuery != oldValue { rebuildLargeFiles() } } }
    var largeSizeFilter: LargeSizeFilter = .mb100 { didSet { if largeSizeFilter != oldValue { rebuildLargeFiles() } } }
    var largeAgeFilter: LargeAgeFilter = .any { didSet { if largeAgeFilter != oldValue { rebuildLargeFiles() } } }
    var largeKindFilter: LargeKindFilter = .all { didSet { if largeKindFilter != oldValue { rebuildLargeFiles() } } }
    var largeSort: LargeSort = .largest { didSet { if largeSort != oldValue { rebuildLargeFiles() } } }

    var customQuery = "" { didSet { if customQuery != oldValue { rebuildCustom() } } }
    var customFilter: CustomFilter = .all { didSet { if customFilter != oldValue { rebuildCustom() } } }
    var customSort: CustomSort = .largest { didSet { if customSort != oldValue { rebuildCustom() } } }

    var focused: String?
    var expanded: Set<Kind> = []
    var autoScanOnLaunch = false
    /// Conservative default: OFF until the user explicitly enables Trash monitoring in General Settings.
    var trashMonitorEnabled = false
    private(set) var trashMonitorState: TrashMonitorState = .stopped
    private(set) var pendingTrashResiduals: [TrashedAppResiduals] = []
    var presentedTrashResidual: TrashedAppResiduals?
    var folderPickerTrigger = 0
    var includesProtected = false
    var disk = Disk()
    var progress: CleanupProgress?
    var activePlan: PlanSheet.Plan = .clean
    private(set) var restoring = false
    var report: Report?
    var history: [CleanRecord] = []
    var recoveredTrash = false

    // MARK: - Dev & AI State

    var groups: [Group] = []
    var overview: [MapBlock] = []
    var map: [MapBlock] = []
    var summaries: [Verdict: Summary] = [:]
    var devStats = ScanStats()
    var devScanning = false
    var devScannedAt: Date?
    var devZombieCount = 0
    var devTotalZombieCount = 0
    var devTotalZombieFreed: Int64 = 0

    // MARK: - Mac Mode State

    var macJunkGroups: [Group] = []
    var macOverview: [MapBlock] = []
    var macJunkSummary = Summary()
    var macLargeSummary = Summary()
    var macFilteredLargeSummary = Summary()
    var filteredLargeFiles: [Item] = []
    var macTrashIssue: TrashReadIssue?
    var macSkippedDownloads = false
    var macStats = ScanStats()
    var macScanning = false
    var macScannedAt: Date?

    // MARK: - Custom Folder State

    var customRoots: [String] = []
    var customCurrentPath: String?
    var customResult: CustomFolderScanResult?
    var customScannedAt: Date?
    var customStats = ScanStats()
    var customScanning = false
    var customError: String?
    var recentCustomFolders: [String] = []
    var customVisibleItems: [Item] = []
    var customMap: [MapBlock] = []

    /// Folder sizes. View only: nothing here can be selected or cleaned.
    let space: SpaceModel
    /// Installed apps and what each one keeps in the Library.
    let apps: AppsModel
    let access: DiskAccess
    /// Read-only Docker virtual disk & APFS local snapshots inventory.
    let inventory: SystemInventoryModel

    // MARK: - Derived Active Summary

    var selected = Summary()

    // MARK: - Backing Storage

    @ObservationIgnored var devItems: [String: Item] = [:]
    @ObservationIgnored var devCovered: Set<String> = []
    @ObservationIgnored var devResult: ScanResult?

    @ObservationIgnored var macJunkItems: [String: Item] = [:]
    @ObservationIgnored var macLargeItems: [Item] = []
    @ObservationIgnored var macLargeByPath: [String: Item] = [:]
    @ObservationIgnored var macResult: MacScanResult?
    @ObservationIgnored var filteredLargePathSet: Set<String> = []

    @ObservationIgnored var customItemsByPath: [String: Item] = [:]

    /// Safe items default to selected; this records paths the user explicitly unchecked.
    var excluded: Set<String> = []
    /// Review items default to unchecked; tracked independently per mode/source.
    var devIncluded: Set<String> = []
    var macIncluded: Set<String> = []
    var customIncluded: Set<String> = []
    var appsIncluded: Set<String> = []

    @ObservationIgnored let store: ScanStore
    @ObservationIgnored let macStore: MacScanStore
    @ObservationIgnored let cleaner: Cleaner
    @ObservationIgnored private var cleanJob: Task<CleanRecord?, Never>?
    @ObservationIgnored let options: ScanOptions
    @ObservationIgnored let support: URL
    @ObservationIgnored let defaults: UserDefaults?
    @ObservationIgnored private let allowLiveHostSubsystems: Bool
    @ObservationIgnored private let trashMonitorFactory: TrashMonitorFactory?
    @ObservationIgnored private var trashMonitor: TrashAppMonitor?
    @ObservationIgnored private var trashMonitorFDA: Bool?
    @ObservationIgnored private var trashMonitorGeneration = 0

    @ObservationIgnored var devScanner: CleanCore.Scanner?
    @ObservationIgnored var macJunkScanner: MacJunkScanner?
    @ObservationIgnored var largeScanner: LargeFileScanner?
    @ObservationIgnored var customScanner: CustomFolderScanner?
    @ObservationIgnored var customScanGeneration = 0
    @ObservationIgnored var devScanGeneration = 0
    @ObservationIgnored let devInbox = ScanInbox()
    @ObservationIgnored let macInbox = ScanInbox()
    @ObservationIgnored let devIndex = DevItemIndex()
    @ObservationIgnored var pendingDevSnapshot: DevViewSnapshot?
    @ObservationIgnored var lastDevSnapshotAt: ContinuousClock.Instant?

    init(
        store: ScanStore,
        macStore: MacScanStore = MacScanStore(url: nil),
        options: ScanOptions = ScanOptions(),
        support: URL = Cleaner.defaultSupport,
        cleaner: Cleaner? = nil,
        defaults: UserDefaults? = nil,
        access: DiskAccess? = nil,
        inventory: SystemInventoryModel? = nil,
        allowLiveHostSubsystems: Bool = !CleanModel.isTestOrSandboxProcess,
        trashMonitorFactory: TrashMonitorFactory? = nil
    ) {
        self.store = store
        self.macStore = macStore
        self.options = options
        self.support = support
        self.cleaner = cleaner ?? Cleaner(options: options, support: support)
        self.defaults = defaults
        self.allowLiveHostSubsystems = allowLiveHostSubsystems
        self.trashMonitorFactory = trashMonitorFactory
        space = SpaceModel(options: options, store: macStore.folders)
        apps = AppsModel(options: options, support: support, store: macStore.apps)
        self.access = access ?? DiskAccess(defaults: defaults)
        self.inventory = inventory ?? SystemInventoryModel(autoInspectEnabled: allowLiveHostSubsystems) { fda in
            SystemInventoryScanner(home: options.home, fullDiskAccess: fda)
        }

        if let rawMode = defaults?.string(forKey: Self.modeKey), let savedMode = CleanMode(rawValue: rawMode) {
            self.mode = savedMode
        }
        self.autoScanOnLaunch = defaults?.bool(forKey: Self.autoScanKey) ?? false
        self.trashMonitorEnabled = defaults?.bool(forKey: Self.trashMonitorKey) ?? false
        self.includesProtected = defaults?.bool(forKey: Self.protectedKey) ?? false
        self.excluded = Set(defaults?.stringArray(forKey: Self.excludedKey) ?? [])
        self.recentCustomFolders = Array((defaults?.stringArray(forKey: Self.recentFoldersKey) ?? []).prefix(Self.maxRecentFolders))
    }

    // MARK: - Active Convenience Properties

    var scanning: Bool {
        if page == .customFolder { return customScanning }
        if page == .folders { return space.scanning }
        if page == .apps { return apps.scanning }
        return mode == .mac ? macScanning : devScanning
    }

    var scannedAt: Date? {
        if page == .customFolder { return customScannedAt }
        if page == .folders { return space.scannedAt }
        if page == .apps { return apps.scannedAt }
        return mode == .mac ? macScannedAt : devScannedAt
    }

    var restrictedScanDate: Date? {
        switch page {
        case .folders: space.restrictedScanDate
        case .apps: apps.restrictedScanDate
        default: nil
        }
    }

    var stats: ScanStats {
        if page == .customFolder { return customStats }
        if page == .folders { return space.stats }
        if page == .apps { return apps.stats }
        return mode == .mac ? macStats : devStats
    }

    var found: Int64 {
        switch mode {
        case .devAI:
            summaries.values.reduce(0) { $0 + $1.freed }
        case .mac:
            macJunkSummary.freed + macLargeSummary.freed
        }
    }

    var macSafeJunkTotal: Int64 {
        macJunkItems.values.filter { $0.verdict == .safe }.reduce(0) { $0 + $1.freed }
    }

    var customBreadcrumbs: [(name: String, path: String)] {
        guard let current = customCurrentPath,
              let root = customRoots.first(where: { current == $0 || current.hasPrefix($0 + "/") }) else {
            return []
        }
        var crumbs: [(name: String, path: String)] = [(name: (root as NSString).lastPathComponent, path: root)]
        if current != root {
            let relative = String(current.dropFirst(root.count + 1))
            var running = root
            for component in relative.split(separator: "/") {
                running += "/" + component
                crumbs.append((name: String(component), path: running))
            }
        }
        return crumbs
    }

    // MARK: - Lifecycle

    /// Loads cached scan results statically. Only triggers a scan when `autoScanOnLaunch` is enabled
    /// and the active mode's cache is missing or older than 10 minutes.
    func start() {
        disk = .current()
        history = History(support).load()
        if let saved = store.load() {
            if defaults?.object(forKey: Self.protectedKey) == nil {
                includesProtected = saved.includesProtected
            }
            show(saved.result, date: saved.date)
        }
        if let savedMac = macStore.load() {
            showMac(savedMac.result, date: savedMac.date)
        }
        restoreFolderAndAppScans()
        refreshDerived()

        access.monitor.onGranted = { [weak self] _ in self?.countWhatWasMissing() }
        refreshTrashMonitor()
        if cleaner.needsRecovery {
            let recovery = CleanupProgress(total: 0, recovering: true)
            progress = recovery
            Task {
                await run(recovery, scope: .devAI, rescanAfterDev: false) { cleaner, notify in
                    cleaner.resume(onEvent: notify)
                    return nil
                }
                scanOnStart()
            }
        } else {
            scanOnStart()
        }
    }

    private func restoreFolderAndAppScans() {
        space.restore(fullDiskAccess: access.granted, includingProtected: includesProtected)
        apps.restore(fullDiskAccess: access.granted)
    }

    private func scanOnStart() {
        // Back from turning on Full Disk Access: return to the same page and finish the job.
        if comeBack() { return }

        guard autoScanOnLaunch else { return }
        let activeDate = mode == .mac ? macScannedAt : devScannedAt
        if let activeDate, -activeDate.timeIntervalSinceNow < Self.refreshInterval { return }
        rescan()
    }

    private func comeBack() -> Bool {
        guard let back = access.takeReturnPage() else { return false }
        mode = .mac
        page = back
        if back != .general { rescan() }
        return true
    }

    /// Access came on while the app was open, so results made without it are out of date.
    private func countWhatWasMissing() {
        // macOS 可能在启动之后才确认权限，此时也要恢复尚未打开的页面。
        restoreFolderAndAppScans()
        refreshTrashMonitor()
        if inventory.inventory?.docker.vmDisksNeedFullDiskAccess == true
            || inventory.inventory?.advisor?.needsFullDiskAccess == true {
            inventory.refresh(fullDiskAccess: true)
        }
        // macOS can take a moment after launch to apply the switch, so this may still be the way back.
        if !access.asked, comeBack() { return }
        access.forgetPage()
        if page == .macJunk, macTrashIssue == .accessDenied { rescanMac() }
        if page == .folders, space.result?.fullDiskAccess == false { rescan() }
        if page == .apps, apps.result?.fullDiskAccess == false { rescan() }
    }

    func setAutoScanOnLaunch(_ on: Bool) {
        autoScanOnLaunch = on
        defaults?.set(on, forKey: Self.autoScanKey)
    }

    func setTrashMonitorEnabled(_ on: Bool) {
        trashMonitorEnabled = on
        defaults?.set(on, forKey: Self.trashMonitorKey)
        refreshTrashMonitor()
    }

    func refreshTrashMonitor() {
        guard trashMonitorEnabled else {
            stopTrashMonitor()
            return
        }
        guard trashMonitorFactory != nil || allowLiveHostSubsystems else {
            trashMonitor?.stop()
            trashMonitor = nil
            trashMonitorFDA = nil
            trashMonitorState = .stopped
            return
        }
        let fda = access.granted
        if trashMonitor != nil, trashMonitorFDA == fda, trashMonitorState == .watching {
            return
        }
        trashMonitorGeneration += 1
        let generation = trashMonitorGeneration
        trashMonitor?.stop()
        let onDetected: @Sendable (TrashedAppResiduals) -> Void = { [weak self] residual in
            Task { @MainActor in
                guard let self, self.trashMonitorGeneration == generation else { return }
                self.enqueueTrashResidual(residual)
            }
        }
        let onStateChange: @Sendable (TrashMonitorState) -> Void = { [weak self] state in
            Task { @MainActor in
                guard let self, self.trashMonitorGeneration == generation else { return }
                self.trashMonitorState = state
            }
        }
        let monitor: TrashAppMonitor
        if let trashMonitorFactory {
            monitor = trashMonitorFactory(options, support, fda, onDetected, onStateChange)
        } else {
            monitor = TrashAppMonitor(
                options: options,
                support: support,
                fullDiskAccess: fda,
                onDetected: onDetected,
                onStateChange: onStateChange
            )
        }
        trashMonitor = monitor
        trashMonitorFDA = fda
        trashMonitorState = monitor.start()
    }

    func stopTrashMonitor() {
        trashMonitorGeneration += 1
        trashMonitor?.stop()
        trashMonitor = nil
        trashMonitorFDA = nil
        trashMonitorState = .stopped
    }

    func enqueueTrashResidual(_ residual: TrashedAppResiduals) {
        let alreadyPending = pendingTrashResiduals.contains {
            $0.id == residual.id || ($0.bundleID == residual.bundleID && $0.inode == residual.inode)
        }
        if !alreadyPending {
            pendingTrashResiduals.append(residual)
        }
        if presentedTrashResidual == nil && !working {
            presentedTrashResidual = residual
        }
        if !Self.isTestOrSandboxProcess, let app = NSApp, !app.isActive {
            app.requestUserAttention(.informationalRequest)
        }
    }

    func openTrashResidual(_ residual: TrashedAppResiduals) {
        presentedTrashResidual = residual
    }

    func dismissPresentedTrashResidual() {
        presentedTrashResidual = nil
    }

    func dismissPendingTrashResidual(_ id: String) {
        pendingTrashResiduals.removeAll { $0.id == id }
        if presentedTrashResidual?.id == id {
            presentedTrashResidual = nil
        }
    }

    func setIncludeProtected(_ on: Bool) {
        includesProtected = on
        defaults?.set(on, forKey: Self.protectedKey)
        if on, space.restrictedScanDate != nil {
            space.restore(fullDiskAccess: access.granted, includingProtected: true)
        }
    }

    // MARK: - Scanning

    func rescan(includingProtected: Bool? = nil) {
        guard !working, !scanning else { return }
        if let includingProtected { setIncludeProtected(includingProtected) }
        if page == .customFolder {
            if !customRoots.isEmpty { scanCustomFolders(customRoots) }
            return
        }
        if page == .folders {
            space.scan(includingProtected: includesProtected)
            return
        }
        if page == .apps {
            appsIncluded = []
            updateSelected()
            apps.scan()
            return
        }
        switch mode {
        case .devAI:
            rescanDev()
        case .mac:
            rescanMac()
        }
    }

    func rescanMode(_ targetMode: CleanMode, includingProtected: Bool? = nil) {
        if let includingProtected { setIncludeProtected(includingProtected) }
        switch targetMode {
        case .devAI: rescanDev()
        case .mac: rescanMac()
        }
    }

    func requestFolderPicker() {
        folderPickerTrigger += 1
    }

    func cancel() {
        if page == .customFolder {
            customScanGeneration += 1
            customScanner?.cancel()
            customScanning = false
            customScanner = nil
            return
        }
        if page == .folders {
            space.cancel()
            return
        }
        if page == .apps {
            apps.cancel()
            return
        }
        switch mode {
        case .devAI:
            devScanner?.cancel()
        case .mac:
            macJunkScanner?.cancel()
            largeScanner?.cancel()
        }
    }

    func cancelAllScans() {
        devScanner?.cancel()
        macJunkScanner?.cancel()
        largeScanner?.cancel()
        customScanner?.cancel()
        space.cancel()
        apps.cancel()
    }

    // MARK: - Selection

    func isSelected(_ item: Item) -> Bool {
        if item.isReadOnlyAdvisory { return false }
        // Same caches as System Junk, but nothing here is picked for you.
        if page == .apps { return canSelect(item) && appsIncluded.contains(item.path) }
        // Custom Folder items are never auto-selected (including nested safe artifacts/worktrees).
        if page == .customFolder || item.kind == .folderItem {
            return canSelect(item) && customIncluded.contains(item.path)
        }
        if item.kind == .largeFile || item.kind == .trashItem {
            return canSelect(item) && includedSet(for: item).contains(item.path)
        }
        switch item.verdict {
        case .safe:
            return !excluded.contains(item.path)
        case .review:
            return includedSet(for: item).contains(item.path)
        default:
            return false
        }
    }

    func isSelected(_ tile: MapTile) -> Bool { tile.items.allSatisfy(isSelected) }

    func canSelect(_ item: Item) -> Bool {
        if item.isReadOnlyAdvisory { return false }
        if item.kind == .trashItem {
            return item.isPermanentTrashDelete && macJunkItems[item.path] == item
        }
        return item.verdict == .safe || item.verdict == .review
    }

    func toggle(_ item: Item) {
        set([item], !isSelected(item))
    }

    func set(_ list: [Item], _ on: Bool) {
        for item in list {
            guard canSelect(item) else { continue }
            if page == .apps {
                if on { appsIncluded.insert(item.path) } else { appsIncluded.remove(item.path) }
                continue
            }
            if page == .customFolder || item.kind == .folderItem {
                if on { customIncluded.insert(item.path) } else { customIncluded.remove(item.path) }
            } else if item.kind == .largeFile || item.kind == .trashItem || item.verdict == .review {
                if on {
                    insertIncluded(item)
                } else {
                    removeIncluded(item)
                }
            } else if item.verdict == .safe {
                if on { excluded.remove(item.path) } else { excluded.insert(item.path) }
            }
        }
        defaults?.set(Array(excluded), forKey: Self.excludedKey)
        updateSelected()
    }

    private func includedSet(for item: Item) -> Set<String> {
        if page == .customFolder || item.kind == .folderItem {
            return customIncluded
        }
        switch item.kind {
        case .appCache, .browserCache, .appLog, .oldInstaller, .trashItem, .largeFile:
            return macIncluded
        case .agentJunk, .updaterResidual:
            return mode == .mac ? macIncluded : devIncluded
        default:
            return devIncluded
        }
    }

    private func insertIncluded(_ item: Item) {
        if page == .customFolder || item.kind == .folderItem {
            customIncluded.insert(item.path)
            return
        }
        switch item.kind {
        case .appCache, .browserCache, .appLog, .oldInstaller, .trashItem, .largeFile:
            macIncluded.insert(item.path)
        case .agentJunk, .updaterResidual:
            if mode == .mac { macIncluded.insert(item.path) } else { devIncluded.insert(item.path) }
        default:
            devIncluded.insert(item.path)
        }
    }

    private func removeIncluded(_ item: Item) {
        if page == .customFolder || item.kind == .folderItem {
            customIncluded.remove(item.path)
            return
        }
        switch item.kind {
        case .appCache, .browserCache, .appLog, .oldInstaller, .trashItem, .largeFile:
            macIncluded.remove(item.path)
        case .agentJunk, .updaterResidual:
            if mode == .mac { macIncluded.remove(item.path) } else { devIncluded.remove(item.path) }
        default:
            devIncluded.remove(item.path)
        }
    }

    /// Hands a folder to Custom Folder, which checks for unsaved work before anything can be cleaned.
    func inspect(_ item: Item) {
        guard let folder = space.cleanableFolder(for: item) else { return }
        page = .customFolder
        scanCustomFolders([folder])
    }

    func openFolder(_ path: String) {
        guard space.open(path) else { return }
        focused = nil
    }

    /// Goes up one level and keeps the folder just left in focus.
    func leaveFolder() {
        let left = space.current
        guard space.leave() else { return }
        focused = left
    }

    func openZombieWorktrees() {
        let zombies = devItems.values.filter { $0.isZombieWorktree && !devCovered.contains($0.path) }
        guard let target = Verdict.allCases.first(where: { verdict in zombies.contains { $0.verdict == verdict } }) else {
            return
        }
        mode = .devAI
        section = target
        devFilter = .zombieWorktrees
        devSort = .zombieFirst
        query = ""
        expanded.insert(.worktree)
    }

    func open(_ tile: MapTile) {
        if page == .apps {
            focused = tile.item?.path
            return
        }
        if page == .folders {
            guard let item = tile.item else { return }
            if space.canOpen(item.path) { openFolder(item.path) } else { focused = item.path }
            return
        }
        if page == .customFolder {
            if let item = tile.item {
                if canDrillCustomFolder(item.path) {
                    enterCustomFolder(item.path)
                } else {
                    focused = item.path
                }
            }
            return
        }
        if mode == .mac {
            if tile.item?.kind == .largeFile || tile.id.hasPrefix("rest-mac-large") {
                page = .largeFiles
                if let item = tile.item {
                    if !filteredLargePathSet.contains(item.path) {
                        largeSizeFilter = .mb50
                        largeAgeFilter = .any
                        largeKindFilter = .all
                        largeQuery = ""
                    }
                    focused = item.path
                }
            } else {
                page = .macJunk
                guard let item = tile.item else {
                    if let kind = tile.items.first?.kind { expanded.insert(kind) }
                    return
                }
                if !visiblePathSet.contains(item.path) { expanded.insert(item.kind) }
                focused = item.path
            }
            return
        }
        section = tile.verdict
        guard let item = tile.item else {
            if let kind = tile.items.first?.kind { expanded.insert(kind) }
            return
        }
        if !visiblePathSet.contains(item.path) { expanded.insert(item.kind) }
        focused = item.path
    }

    // MARK: - Cleaning & Rescue

    var working: Bool { progress != nil || restoring }

    var backups: Summary {
        let archives = history.filter { !$0.restored }.compactMap(\.archive)
        let sizes = archives.compactMap { try? URL(fileURLWithPath: $0).resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize }
        return Summary(count: sizes.count, freed: Int64(sizes.reduce(0, +)))
    }

    var backupFolder: URL { support.appendingPathComponent("Rescued") }

    enum CleanTargetScope { case devAI, mac, customFolder }

    func willEraseDirectly(_ item: Item) -> Bool {
        Cleaner.willEraseDirectly(item, support: support)
    }

    var isCleaningExternalVolume: Bool {
        guard page == .customFolder, !customRoots.isEmpty else { return false }
        let bootPath = NSHomeDirectory()
        return customRoots.contains { !Cleaner.willEraseDirectly(Item(id: 0, path: $0, kind: .artifact, label: "x", reasons: [.regenerable]), support: support) && !($0 == bootPath || $0.hasPrefix(bootPath + "/")) }
    }

    func clean() async {
        let chosen = selection
        guard !working, !chosen.isEmpty else { return }
        if macScanning, chosen.contains(where: \.isPermanentTrashDelete) { return }
        let scope: CleanTargetScope = page == .customFolder ? .customFolder : (mode == .mac ? .mac : .devAI)
        let source: CleanSource? = switch page {
        case .customFolder: .customFolder
        case .macJunk: .macJunk
        case .largeFiles: .largeFiles
        default: mode == .devAI ? .devAI : nil
        }
        let roots = scope == .customFolder ? customRoots : []
        activePlan = .clean
        await run(CleanupProgress(total: chosen.count), scope: scope, rescanAfterDev: scope == .devAI) { cleaner, notify in
            cleaner.clean(chosen, source: source, customRoots: roots, onEvent: notify)
            return nil
        }
    }

    func rescue(_ item: Item) async {
        guard !working else { return }
        let scope: CleanTargetScope = page == .customFolder || item.kind == .folderItem ? .customFolder : .devAI
        let roots = scope == .customFolder ? customRoots : []
        activePlan = .rescue(item)
        let progress = CleanupProgress(total: 1)
        await run(progress, scope: scope, rescanAfterDev: scope == .devAI) { cleaner, notify in
            notify(.started(item))
            let outcome = cleaner.rescue(item, customRoots: roots) { stage in Task { @MainActor in progress.stage = stage } }
            notify(.finished(item, outcome))
            if case .done(let record) = outcome { return record }
            return nil
        }
    }

    /// Moves the app and the picked items to the Trash. The app goes first, and if it can’t, nothing else moves.
    func uninstall(_ app: InstalledApp, picked: Set<String>) async {
        let items = app.uninstallItems
        guard !working, app.canUninstall, let body = items.first else { return }
        trashMonitor?.suppressSelfUninstall(inode: body.inode, bundleID: app.bundleID)
        let related = items.dropFirst().filter { picked.contains($0.path) }
        activePlan = .uninstall(app)
        await run(CleanupProgress(total: 1 + related.count), scope: .mac, rescanAfterDev: false) { cleaner, notify in
            cleaner.uninstall(body, related: related, onEvent: notify)
            return nil
        }
    }

    /// Moves user-confirmed Library leftovers for an app already in Trash to Trash (reversible via History).
    func cleanTrashedAppResiduals(_ residual: TrashedAppResiduals, picked: Set<String>) async {
        let chosen = residual.items.filter { picked.contains($0.path) }
        guard !working, !chosen.isEmpty else { return }
        activePlan = .trashResiduals(residual)
        await run(CleanupProgress(total: chosen.count), scope: .mac, rescanAfterDev: false) { cleaner, notify in
            cleaner.removeTrashedAppResiduals(for: residual, picked: chosen, onEvent: notify)
            return nil
        }
        pendingTrashResiduals.removeAll { $0.id == residual.id }
        if presentedTrashResidual?.id == residual.id {
            presentedTrashResidual = nil
        }
    }

    func stop() {
        progress?.stop()
        cleanJob?.cancel()
        cleaner.stop()
    }
    func dismissReport() { report = nil }

    private func run(
        _ task: CleanupProgress,
        scope: CleanTargetScope,
        rescanAfterDev: Bool,
        _ body: @escaping @Sendable (Cleaner, @escaping @Sendable (CleanEvent) -> Void) -> CleanRecord?
    ) async {
        let recovering = task.phase == .recovering
        progress = task
        report = nil
        let timer = Task {
            while !Task.isCancelled {
                task.sample()
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        defer { timer.cancel() }
        cancelAllScans()
        // Finish any outstanding snapshot writes before removing cleaned paths.
        while devScanning || macScanning || customScanning || space.scanning || apps.scanning {
            if Task.isCancelled { break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        if Task.isCancelled { task.stop() }
        if task.stopping && !recovering {
            task.finish()
            progress = nil
            report = task.report
            return
        }
        task.report.before = .current()
        let cleaner = cleaner
        let (events, feed) = AsyncStream.makeStream(of: CleanEvent.self)
        let job = Task.detached(priority: .userInitiated) {
            defer { feed.finish() }
            return body(cleaner) { feed.yield($0) }
        }
        cleanJob = job
        // Cancelling an AsyncStream consumer would drop the final partial results.
        let reader = Task {
            for await event in events { task.handle(event) }
        }
        await withTaskCancellationHandler {
            await reader.value
        } onCancel: {
            job.cancel()
            cleaner.stop()
        }
        if Task.isCancelled { task.stop() }
        task.report.rescued = await job.value
        cleanJob = nil
        task.transition(.verifying)
        let partialTrash = task.report.partial.contains { $0.trashProgress != nil }
        let moved = task.report.done + task.report.partial.filter { $0.eraseProgress != nil }
        if recovering {
            let paths = Set(moved.filter { $0.eraseProgress?.issue != .changed && $0.eraseProgress?.issue != .unknown }.map(\.path))
            if !paths.isEmpty {
                forget(paths, in: .devAI, saveMac: false)
                forget(paths, in: .mac, saveMac: false)
            }
        } else if !moved.isEmpty {
            forget(Set(moved.map(\.path)), in: scope, saveMac: !partialTrash)
            await space.persist()
            await apps.persist()
        }
        let historyStore = History(support)
        history = await Task.detached { historyStore.load() }.value
        disk = .current()
        task.report.after = disk
        task.finish()
        progress = nil
        if !recovering || !moved.isEmpty { report = task.report }
        if partialTrash || task.report.recoveredTrash {
            discardTrashSnapshot()
            recoveredTrash = task.report.recoveredTrash
            if partialTrash { rescanMac() }
        }
        if rescanAfterDev && !moved.isEmpty { rescanDev() }
    }

    private func discardTrashSnapshot() {
        macStore.invalidate()
        if var mac = macResult {
            mac.junk.items.removeAll { $0.kind == .trashItem }
            mac.junk.trashReadIssue = .incomplete
            showMac(mac, date: macScannedAt ?? Date())
        }
    }

    private func forget(_ paths: Set<String>, in scope: CleanTargetScope, saveMac: Bool) {
        space.forget(paths)
        apps.forget(paths)
        appsIncluded.subtract(paths)
        updateSelected()
        switch scope {
        case .customFolder:
            guard var custom = customResult else { return }
            custom.items.removeAll { item in paths.contains { item.path == $0 || item.path.hasPrefix($0 + "/") } }
            for key in custom.childrenByDirectory.keys {
                custom.childrenByDirectory[key]?.removeAll { item in paths.contains { item.path == $0 || item.path.hasPrefix($0 + "/") } }
            }
            showCustom(custom, date: customScannedAt ?? Date())
        case .mac:
            guard var mac = macResult else { return }
            mac.junk.items.removeAll { item in paths.contains { item.path == $0 || item.path.hasPrefix($0 + "/") } }
            mac.large.items.removeAll { item in paths.contains { item.path == $0 || item.path.hasPrefix($0 + "/") } }
            let now = macScannedAt ?? Date()
            showMac(mac, date: now)
            guard saveMac else { return }
            let saved = MacScanStore.Saved(date: now, includesProtected: includesProtected, result: mac)
            let targetStore = macStore
            Task.detached(priority: .utility) { targetStore.save(saved) }
        case .devAI:
            guard var dev = devResult else { return }
            let gone = Set(dev.items.filter { item in paths.contains { item.path == $0 || item.path.hasPrefix($0 + "/") } }.map(\.id))
            dev.items.removeAll { gone.contains($0.id) }
            dev.bundles.removeAll { !gone.isDisjoint(with: $0.items) }
            show(dev, date: devScannedAt ?? Date())
        }
    }

    func restore(_ record: CleanRecord) async -> String? {
        guard !working else { return Wording.failure("busy") }
        restoring = true
        defer { restoring = false }
        let cleaner = cleaner
        let result = await Task.detached(priority: .userInitiated) { Result { try cleaner.restore(record) } }.value
        history = History(support).load()
        switch result {
        case .success(let connected):
            if record.source == .devAI || record.source == nil {
                rescanDev()
            }
            return connected ? nil : Wording.disconnected
        case .failure(let error):
            return Wording.restoreFailure(error)
        }
    }

    /// Puts back everything one uninstall moved. Each item stands alone: when the app has been installed again,
    /// its old data must still come back.
    func restoreUninstall(_ records: [CleanRecord]) async -> String? {
        var problem: String?
        for record in records.sorted(by: { ($0.kind == .app ? 0 : 1) < ($1.kind == .app ? 0 : 1) }) {
            guard let failure = await restore(record) else { continue }
            problem = problem ?? "\(Wording.title(record)): \(failure)"
        }
        if apps.result != nil { apps.scan() }
        return problem
    }

    // MARK: - List Helpers

    var visible: [Item] {
        switch page {
        case .macJunk:
            macJunkGroups.flatMap { $0.main + (expanded.contains($0.kind) ? $0.small : []) }
        case .largeFiles:
            filteredLargeFiles
        case .folders:
            space.visible
        case .apps:
            apps.visible.map(\.body)
        case .customFolder:
            customVisibleItems
        default:
            groups.flatMap { $0.main + (expanded.contains($0.kind) ? $0.small : []) }
        }
    }

    var visiblePathSet: Set<String> { Set(visible.map(\.path)) }

    var all: [Item] {
        switch page {
        case .macJunk:
            macJunkGroups.flatMap { $0.main + $0.small }
        case .largeFiles:
            filteredLargeFiles
        case .folders:
            space.visible
        case .apps:
            apps.visible.map(\.body)
        case .customFolder:
            customVisibleItems
        default:
            groups.flatMap { $0.main + $0.small }
        }
    }

    var focusedItem: Item? {
        guard let focused else { return nil }
        switch page {
        case .macJunk: return macJunkItems[focused]
        case .largeFiles: return macLargeByPath[focused]
        case .customFolder: return customItemsByPath[focused]
        case .folders: return space.visible.first { $0.path == focused }
        case .apps: return apps.visible.first { $0.path == focused }?.body
        default: return devItems[focused]
        }
    }

    static func hasAncestor(_ path: String, in folders: Set<String>) -> Bool {
        var folder = (path as NSString).deletingLastPathComponent
        while folder.count > 1 {
            if folders.contains(folder) { return true }
            folder = (folder as NSString).deletingLastPathComponent
        }
        return false
    }

    var selection: [Item] {
        switch page {
        case .folders:
            return []
        case .apps:
            return apps.cleanable.filter { isSelected($0) }.sorted { $0.freed > $1.freed }
        case .customFolder:
            let selected = customItemsByPath.values.filter { isSelected($0) }
            let paths = Set(selected.map(\.path))
            return selected.filter { !Self.hasAncestor($0.path, in: paths) }.sorted { $0.freed > $1.freed }
        case .macJunk:
            return macJunkItems.values.filter { isSelected($0) }.sorted { $0.freed > $1.freed }
        case .largeFiles:
            return filteredLargeFiles.filter { isSelected($0) }.sorted { $0.size > $1.size }
        default:
            switch mode {
            case .devAI:
                var chosen: [Item] = []
                chosen.reserveCapacity(devItems.count)
                for item in devItems.values where isSelected(item) && !devCovered.contains(item.path) {
                    chosen.append(item)
                }
                chosen.sort { $0.freed > $1.freed }
                return chosen
            case .mac:
                let junkSelected = macJunkItems.values.filter { isSelected($0) }
                let largeSelected = macLargeItems.filter { isSelected($0) }
                return (junkSelected + largeSelected).sorted { $0.freed > $1.freed }
            }
        }
    }

    func move(_ step: Int) {
        let list = page == .apps ? apps.rows : visible.map(\.path)
        guard !list.isEmpty else { return }
        let index = list.firstIndex { $0 == focused }.map { min(max($0 + step, 0), list.count - 1) } ?? (step > 0 ? 0 : list.count - 1)
        focused = list[index]
    }

    // MARK: - Rebuilding View State

    func refreshDerived() {
        switch page {
        case .macJunk: rebuildMac()
        case .largeFiles: rebuildLargeFiles()
        case .customFolder: rebuildCustom()
        case .folders, .apps: break
        default:
            if mode == .devAI { rebuildDev() } else { rebuildMac(); rebuildLargeFiles() }
        }
        updateSelected()
    }

    func updateSelected() {
        if page == .folders {
            selected = Summary()
            return
        }
        if page == .customFolder {
            let picked = customItemsByPath.values.filter { isSelected($0) }
            let paths = Set(picked.map(\.path))
            let chosen = picked.filter { !Self.hasAncestor($0.path, in: paths) }
            selected = Summary(count: chosen.count, freed: chosen.reduce(0) { $0 + $1.freed })
            return
        }
        if page == .apps {
            let chosen = apps.cleanable.filter { isSelected($0) }
            selected = Summary(count: chosen.count, freed: chosen.reduce(0) { $0 + $1.freed })
            return
        }
        if page == .largeFiles || mode == .mac {
            var count = 0
            var freed: Int64 = 0
            if page == .largeFiles {
                for item in filteredLargeFiles where isSelected(item) {
                    count += 1
                    freed += item.size
                }
            } else if page == .macJunk {
                for item in macJunkItems.values where isSelected(item) {
                    count += 1
                    freed += item.freed
                }
            } else {
                for item in macJunkItems.values where isSelected(item) {
                    count += 1
                    freed += item.freed
                }
                for item in macLargeItems where isSelected(item) {
                    count += 1
                    freed += item.size
                }
            }
            selected = Summary(count: count, freed: freed)
            return
        }
        var chosen: [Item] = []
        chosen.reserveCapacity(devItems.count)
        for item in devItems.values where isSelected(item) && !devCovered.contains(item.path) {
            chosen.append(item)
        }
        selected = Summary(count: chosen.count, freed: ScanSnapshot.reclaimableDev(chosen, result: devResult))
    }
}
