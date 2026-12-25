import CleanCore
import Foundation
import ModaAppCore
import Observation

/// Cached Dev & AI scan result persisted for instant launch display.
struct ScanStore {
    var url: URL?

    static let standard = ScanStore(url: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
        .appendingPathComponent("modaClean/last-scan.json"))

    struct Saved: Codable {
        var date: Date
        var includesProtected: Bool
        var result: ScanResult
    }

    func load() -> Saved? {
        guard let url, let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Saved.self, from: data)
    }

    func save(_ saved: Saved) {
        guard let url, let data = try? JSONEncoder().encode(saved) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard (try? data.write(to: url, options: .atomic)) != nil else { return }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

/// Cached Mac mode scan result (System Junk + Large & Old Files).
struct MacScanStore {
    var url: URL?

    static let standard = MacScanStore(url: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
        .appendingPathComponent("modaClean/last-scan-mac.json"))

    struct Saved: Codable {
        var date: Date
        var includesProtected: Bool
        var result: MacScanResult
    }

    func load() -> Saved? {
        guard let url, let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Saved.self, from: data)
    }

    func save(_ saved: Saved) {
        guard let url, let data = try? JSONEncoder().encode(saved) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard (try? data.write(to: url, options: .atomic)) != nil else { return }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

enum LargeSizeFilter: Int64, CaseIterable, Hashable {
    case mb50 = 50_000_000
    case mb100 = 100_000_000
    case mb500 = 500_000_000
    case gb1 = 1_000_000_000
}

enum LargeAgeFilter: Int, CaseIterable, Hashable {
    case any = 0
    case days30 = 30
    case days90 = 90
    case year1 = 365
}

enum LargeKindFilter: String, CaseIterable, Hashable {
    case all
    case video
    case diskImage
    case archive
    case audioImage
    case other

    func matches(_ category: FileCategory?) -> Bool {
        switch self {
        case .all: true
        case .video: category == .video
        case .diskImage: category == .diskImage
        case .archive: category == .archive
        case .audioImage: category == .audioImage
        case .other: (category ?? .other) == .other
        }
    }
}

enum LargeSort: String, CaseIterable, Hashable {
    case largest
    case oldest
    case name
}

enum CustomFilter: String, CaseIterable, Hashable {
    case all
    case devGit
    case large
}

enum CustomSort: String, CaseIterable, Hashable {
    case largest
    case name
    case newest
}

/// A grouped list section. Tiny items fold under a toggle row so large items stay visible.
struct Group: Identifiable, Equatable {
    var kind: Kind
    var main: [Item]
    var small: [Item]
    var freed: Int64
    var id: Kind { kind }

    static func == (a: Group, b: Group) -> Bool {
        a.kind == b.kind && a.freed == b.freed && a.main.map(\.path) == b.main.map(\.path) && a.small.count == b.small.count
    }
}

/// A tile inside `SpaceMap`. Tiny items are rolled into a single "more" tile.
struct MapTile: Identifiable {
    var id: String
    var verdict: Verdict
    var items: [Item]
    var bytes: Int64
    var customTitle: String? = nil

    var item: Item? { items.count == 1 ? items[0] : nil }
}

struct MapBlock: Identifiable {
    var id: String
    var verdict: Verdict
    var tiles: [MapTile]
    var bytes: Int64
    var customTitle: String? = nil
    var customSymbol: String? = nil

    init(
        id: String,
        verdict: Verdict,
        items: [Item],
        limit: Int,
        customTitle: String? = nil,
        customSymbol: String? = nil,
        useTotalSize: Bool = false,
        tileTitle: ((Item) -> String)? = nil
    ) {
        let metric: (Item) -> Int64 = { useTotalSize ? $0.size : $0.freed }
        let sorted = items.filter { metric($0) > 0 }.sorted { (metric($0), $1.path) > (metric($1), $0.path) }
        let cut = sorted.count > limit + 1 ? limit : sorted.count
        var tiles = sorted[..<cut].map {
            MapTile(id: $0.path, verdict: $0.verdict ?? verdict, items: [$0], bytes: metric($0), customTitle: tileTitle?($0))
        }
        let rest = Array(sorted[cut...])
        if !rest.isEmpty {
            tiles.append(MapTile(id: "rest-" + id, verdict: verdict, items: rest, bytes: rest.reduce(0) { $0 + metric($1) }))
        }
        self.id = id
        self.verdict = verdict
        self.tiles = tiles.sorted { $0.bytes > $1.bytes }
        self.customTitle = customTitle
        self.customSymbol = customSymbol
        bytes = tiles.reduce(0) { $0 + $1.bytes }
    }
}

struct Disk: Equatable {
    var total: Int64 = 0
    var free: Int64 = 0

    static func current() -> Disk {
        let keys: Set<URLResourceKey> = [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey]
        guard let values = try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: keys) else { return Disk() }
        return Disk(total: Int64(values.volumeTotalCapacity ?? 0), free: Int64(values.volumeAvailableCapacityForImportantUsage ?? 0))
    }
}

enum Page: Hashable {
    case overview
    case verdict(Verdict)
    case macJunk
    case largeFiles
    case folders
    case apps
    case customFolder
    case history
    case general
    case updates

    static func all(for mode: CleanMode) -> [Page] {
        switch mode {
        case .devAI:
            [.overview] + Verdict.allCases.map(Page.verdict) + [.customFolder, .history, .general, .updates]
        case .mac:
            [.overview, .macJunk, .largeFiles, .folders, .apps, .customFolder, .history, .general, .updates]
        }
    }

    static let all: [Page] = all(for: .devAI)

    static func adjacent(to page: Page, delta: Int, mode: CleanMode = .devAI) -> Page {
        let pages = all(for: mode)
        guard let index = pages.firstIndex(of: page) else { return pages[0] }
        return pages[min(max(index + delta, 0), pages.count - 1)]
    }
}

struct Summary: Equatable {
    var count = 0
    var freed: Int64 = 0
}

struct Progress: Equatable {
    var total = 0
    var finished = 0
    var current = ""
    var erasing = false
    var stage: RescueStage?
}

struct Report {
    var rescued: CleanRecord?
    var done: [CleanRecord] = []
    var skipped: [(item: Item, why: String)] = []
    var before = Disk()
    var after = Disk()

    var erased: Int64 { done.filter { $0.method == .erased || $0.method == .deletedFromTrash }.reduce(0) { $0 + $1.freed } }
    var deletedFromTrash: Int64 { done.filter { $0.method == .deletedFromTrash }.reduce(0) { $0 + $1.freed } }
    var trashed: Int64 { done.filter { $0.method == .trashed }.reduce(0) { $0 + $1.freed } }
}

@MainActor
@Observable
final class CleanModel {
    static let smallSize: Int64 = 20_000_000
    static let refreshInterval: TimeInterval = 600
    static let maxRecentFolders = 5

    static let modeKey = "cleanMode"
    static let autoScanKey = "autoScanOnLaunch"
    static let protectedKey = "includesProtected"
    static let excludedKey = "excludedPaths"
    static let recentFoldersKey = "recentCustomFolders"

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
    var folderPickerTrigger = 0
    private(set) var includesProtected = false
    private(set) var disk = Disk()
    private(set) var progress: Progress?
    private(set) var report: Report?
    private(set) var history: [CleanRecord] = []

    // MARK: - Dev & AI State

    private(set) var groups: [Group] = []
    private(set) var overview: [MapBlock] = []
    private(set) var map: [MapBlock] = []
    private(set) var summaries: [Verdict: Summary] = [:]
    private(set) var devStats = ScanStats()
    private(set) var devScanning = false
    private(set) var devScannedAt: Date?

    // MARK: - Mac Mode State

    private(set) var macJunkGroups: [Group] = []
    private(set) var macOverview: [MapBlock] = []
    private(set) var macJunkSummary = Summary()
    private(set) var macLargeSummary = Summary()
    private(set) var macFilteredLargeSummary = Summary()
    private(set) var filteredLargeFiles: [Item] = []
    private(set) var macTrashUnreadable = false
    private(set) var macSkippedDownloads = false
    private(set) var macStats = ScanStats()
    private(set) var macScanning = false
    private(set) var macScannedAt: Date?

    // MARK: - Custom Folder State

    private(set) var customRoots: [String] = []
    private(set) var customCurrentPath: String?
    private(set) var customResult: CustomFolderScanResult?
    private(set) var customScannedAt: Date?
    private(set) var customStats = ScanStats()
    private(set) var customScanning = false
    private(set) var customError: String?
    private(set) var recentCustomFolders: [String] = []
    private(set) var customVisibleItems: [Item] = []
    private(set) var customMap: [MapBlock] = []

    /// Folder sizes. View only: nothing here can be selected or cleaned.
    let space: SpaceModel
    /// Installed apps and what each one keeps in the Library.
    let apps: AppsModel
    let access: DiskAccess

    // MARK: - Derived Active Summary

    private(set) var selected = Summary()

    // MARK: - Backing Storage

    @ObservationIgnored private var devItems: [String: Item] = [:]
    @ObservationIgnored private var devCovered: Set<String> = []
    @ObservationIgnored private var devResult: ScanResult?

    @ObservationIgnored private var macJunkItems: [String: Item] = [:]
    @ObservationIgnored private var macLargeItems: [Item] = []
    @ObservationIgnored private var macLargeByPath: [String: Item] = [:]
    @ObservationIgnored private var macResult: MacScanResult?

    @ObservationIgnored private var customItemsByPath: [String: Item] = [:]

    /// Safe items default to selected; this records paths the user explicitly unchecked.
    private var excluded: Set<String> = []
    /// Review items default to unchecked; tracked independently per mode/source.
    private var devIncluded: Set<String> = []
    private var macIncluded: Set<String> = []
    private var customIncluded: Set<String> = []
    private var appsIncluded: Set<String> = []

    @ObservationIgnored private let store: ScanStore
    @ObservationIgnored private let macStore: MacScanStore
    @ObservationIgnored private let cleaner: Cleaner
    @ObservationIgnored let options: ScanOptions
    @ObservationIgnored private let support: URL
    @ObservationIgnored private let defaults: UserDefaults?

    @ObservationIgnored private var devScanner: CleanCore.Scanner?
    @ObservationIgnored private var macJunkScanner: MacJunkScanner?
    @ObservationIgnored private var largeScanner: LargeFileScanner?
    @ObservationIgnored private var customScanner: CustomFolderScanner?
    @ObservationIgnored private var customScanGeneration = 0
    @ObservationIgnored private let devInbox = Inbox()
    @ObservationIgnored private let macInbox = Inbox()

    init(
        store: ScanStore,
        macStore: MacScanStore = MacScanStore(url: nil),
        options: ScanOptions = ScanOptions(),
        support: URL = Cleaner.defaultSupport,
        cleaner: Cleaner? = nil,
        defaults: UserDefaults? = nil,
        access: DiskAccess? = nil
    ) {
        self.store = store
        self.macStore = macStore
        self.options = options
        self.support = support
        self.cleaner = cleaner ?? Cleaner(options: options, support: support)
        self.defaults = defaults
        space = SpaceModel(options: options)
        apps = AppsModel(options: options, support: support)
        self.access = access ?? DiskAccess(defaults: defaults)

        if let rawMode = defaults?.string(forKey: Self.modeKey), let savedMode = CleanMode(rawValue: rawMode) {
            self.mode = savedMode
        }
        self.autoScanOnLaunch = defaults?.bool(forKey: Self.autoScanKey) ?? false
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
        let cleaner = cleaner
        Task.detached(priority: .utility) { cleaner.resume() }

        if let saved = store.load() {
            if defaults?.object(forKey: Self.protectedKey) == nil {
                includesProtected = saved.includesProtected
            }
            show(saved.result, date: saved.date)
        }
        if let savedMac = macStore.load() {
            showMac(savedMac.result, date: savedMac.date)
        }
        refreshDerived()

        access.monitor.onGranted = { [weak self] _ in self?.countWhatWasMissing() }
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
        // macOS can take a moment after launch to apply the switch, so this may still be the way back.
        if !access.asked, comeBack() { return }
        access.forgetPage()
        if page == .folders, space.result?.fullDiskAccess == false { rescan() }
        if page == .apps, apps.result?.fullDiskAccess == false { rescan() }
    }

    func setAutoScanOnLaunch(_ on: Bool) {
        autoScanOnLaunch = on
        defaults?.set(on, forKey: Self.autoScanKey)
    }

    func setIncludeProtected(_ on: Bool) {
        includesProtected = on
        defaults?.set(on, forKey: Self.protectedKey)
    }

    // MARK: - Scanning

    func rescan(includingProtected: Bool? = nil) {
        if let includingProtected {
            includesProtected = includingProtected
            defaults?.set(includingProtected, forKey: Self.protectedKey)
        }
        if page == .customFolder {
            if !customRoots.isEmpty { scanCustomFolders(customRoots) }
            return
        }
        if page == .folders {
            if progress == nil { space.scan(includingProtected: includesProtected) }
            return
        }
        if page == .apps {
            guard progress == nil, !apps.scanning else { return }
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
        if let includingProtected {
            includesProtected = includingProtected
            defaults?.set(includingProtected, forKey: Self.protectedKey)
        }
        switch targetMode {
        case .devAI: rescanDev()
        case .mac: rescanMac()
        }
    }

    private func rescanDev() {
        guard !devScanning, progress == nil else { return }
        devScanning = true
        devStats = ScanStats()
        let streaming = devResult == nil
        var scanOptions = options
        scanOptions.includeProtected = includesProtected
        let inbox = devInbox
        let scanner = CleanCore.Scanner(options: scanOptions) { inbox.add($0) }
        devScanner = scanner
        Task { [weak self] in
            async let finished = Task.detached(priority: .userInitiated) { scanner.run() }.value
            let ticker = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(120))
                    self?.drainDev(streaming: streaming)
                }
            }
            let result = await finished
            ticker.cancel()
            guard let self else { return }
            _ = inbox.take()
            devScanning = false
            devScanner = nil
            guard let result else {
                if devResult == nil {
                    devItems = [:]
                    rebuildDev()
                    updateSelected()
                }
                return
            }
            let now = Date()
            show(result, date: now)
            let saved = ScanStore.Saved(date: now, includesProtected: includesProtected, result: result)
            let targetStore = store
            Task.detached(priority: .utility) { targetStore.save(saved) }
        }
    }

    private func rescanMac() {
        guard !macScanning, progress == nil else { return }
        macScanning = true
        macStats = ScanStats()
        var scanOptions = options
        scanOptions.includeProtected = includesProtected
        let supportURL = support
        let inbox = macInbox
        let junkScanner = MacJunkScanner(options: scanOptions, support: supportURL) { inbox.add($0) }
        let fileScanner = LargeFileScanner(options: scanOptions, support: supportURL) { inbox.add($0) }
        macJunkScanner = junkScanner
        largeScanner = fileScanner
        let started = DispatchTime.now()
        Task { [weak self] in
            let ticker = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(120))
                    self?.drainMac()
                }
            }
            let outcome: MacScanResult? = await Task.detached(priority: .userInitiated) {
                guard let junkOut = junkScanner.run() else { return nil }
                guard let largeOut = fileScanner.run() else { return nil }
                let dedupedLarge = MacScanResult.deduplicatingLarge(largeOut, against: junkOut.result)
                var combined = ScanStats()
                combined.files = junkOut.result.stats.files + dedupedLarge.stats.files
                combined.directories = junkOut.result.stats.directories + dedupedLarge.stats.directories
                combined.unreadable = junkOut.result.stats.unreadable + dedupedLarge.stats.unreadable
                combined.seconds = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1e9
                let skipped = Array(Set(junkOut.result.skippedFolders + dedupedLarge.skippedFolders)).sorted()
                return MacScanResult(
                    junk: junkOut.result,
                    large: dedupedLarge,
                    trashUnreadable: junkOut.trashUnreadable,
                    stats: combined,
                    skippedFolders: skipped
                )
            }.value
            ticker.cancel()
            guard let self else { return }
            _ = inbox.take()
            macScanning = false
            macJunkScanner = nil
            largeScanner = nil
            guard let outcome else { return }
            let now = Date()
            showMac(outcome, date: now)
            let saved = MacScanStore.Saved(date: now, includesProtected: includesProtected, result: outcome)
            let targetStore = macStore
            Task.detached(priority: .utility) { targetStore.save(saved) }
        }
    }

    func scanCustomFolders(_ rawPaths: [String]) {
        guard !customScanning, progress == nil else { return }
        let paths = rawPaths.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !paths.isEmpty else { return }

        customError = nil
        customScanning = true
        customStats = ScanStats()
        customScanGeneration += 1
        let generation = customScanGeneration
        var scanOptions = options
        scanOptions.customRoots = paths
        let supportURL = support
        let scanner = CustomFolderScanner(roots: paths, options: scanOptions, support: supportURL) { [weak self] event in
            if case .progress(let stats) = event {
                Task { @MainActor in
                    guard let self, self.customScanGeneration == generation, self.customScanning else { return }
                    self.customStats = stats
                }
            }
        }
        customScanner = scanner

        Task { [weak self] in
            let result: Result<CustomFolderScanResult?, Error> = await Task.detached(priority: .userInitiated) {
                Result { try scanner.run() }
            }.value
            guard let self else { return }
            if self.customScanner === scanner {
                self.customScanning = false
                self.customScanner = nil
            }
            guard self.customScanGeneration == generation else { return }
            switch result {
            case .success(let scanned):
                guard let scanned else { return }
                showCustom(scanned, date: Date())
                recordRecentCustomFolders(scanned.roots)
            case .failure(let error):
                if let customErr = error as? CustomFolderError {
                    customError = Wording.customFolderError(customErr)
                } else {
                    customError = error.localizedDescription
                }
            }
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

    // MARK: - Populating Results

    func show(_ result: ScanResult, date: Date) {
        devResult = result
        devScannedAt = date
        devStats = result.stats
        disk = .current()
        devItems = Dictionary(result.items.map { ($0.path, $0) }, uniquingKeysWith: { $1 })
        devIncluded.formIntersection(Set(devItems.keys))
        rebuildDev()
        updateSelected()
    }

    func showMac(_ result: MacScanResult, date: Date) {
        macResult = result
        macScannedAt = date
        macStats = result.stats
        macTrashUnreadable = result.trashUnreadable
        macSkippedDownloads = result.skippedFolders.contains { $0.hasSuffix("/Downloads") }
        disk = .current()
        macJunkItems = Dictionary(result.junk.items.map { ($0.path, $0) }, uniquingKeysWith: { $1 })
        // Keep installers discovered by both scans in System Junk only (prevents duplicate map IDs and double totals).
        macLargeItems = MacScanResult.deduplicatingLarge(result.large, against: result.junk).items
        macLargeByPath = Dictionary(macLargeItems.map { ($0.path, $0) }, uniquingKeysWith: { $1 })
        let validKeys = Set(macJunkItems.keys).union(macLargeByPath.keys)
        macIncluded.formIntersection(validKeys)
        rebuildMac()
        rebuildLargeFiles()
        updateSelected()
    }

    func showCustom(_ result: CustomFolderScanResult, date: Date) {
        customResult = result
        customRoots = result.roots
        customScannedAt = date
        customStats = result.stats
        customCurrentPath = result.roots.count == 1 ? result.roots[0] : nil
        disk = .current()
        var map: [String: Item] = [:]
        for item in result.items { map[item.path] = item }
        for list in result.childrenByDirectory.values {
            for item in list { map[item.path] = item }
        }
        customItemsByPath = map
        customIncluded.formIntersection(Set(map.keys))
        rebuildCustom()
        updateSelected()
    }

    func clearCustomFolderError() { customError = nil }

    func canDrillCustomFolder(_ path: String) -> Bool {
        !(customResult?.childrenByDirectory[path]?.isEmpty ?? true)
    }

    var canNavigateCustomParent: Bool {
        customBreadcrumbs.count > 1 || (customRoots.count > 1 && customCurrentPath != nil)
    }

    func navigateCustomParent() {
        if customBreadcrumbs.count > 1 {
            navigateCustomBreadcrumb(customBreadcrumbs[customBreadcrumbs.count - 2].path)
        } else if customRoots.count > 1 && customCurrentPath != nil {
            navigateCustomBreadcrumb(nil)
        }
    }

    func enterCustomFolder(_ path: String) {
        guard canDrillCustomFolder(path) else { return }
        customCurrentPath = path
        focused = nil
        rebuildCustom()
    }

    func navigateCustomBreadcrumb(_ path: String?) {
        customCurrentPath = path
        focused = nil
        rebuildCustom()
    }

    func removeRecentCustomFolder(_ path: String) {
        recentCustomFolders.removeAll { $0 == path }
        defaults?.set(recentCustomFolders, forKey: Self.recentFoldersKey)
    }

    private func recordRecentCustomFolders(_ paths: [String]) {
        var updated = recentCustomFolders
        for path in paths.reversed() {
            updated.removeAll { $0 == path }
            updated.insert(path, at: 0)
        }
        recentCustomFolders = Array(updated.prefix(Self.maxRecentFolders))
        defaults?.set(recentCustomFolders, forKey: Self.recentFoldersKey)
    }

    private func drainDev(streaming: Bool) {
        let (itemsFound, stats) = devInbox.take()
        if let stats { devStats = stats }
        guard streaming, !itemsFound.isEmpty else { return }
        for item in itemsFound { devItems[item.path] = item }
        rebuildDev()
        updateSelected()
    }

    private func drainMac() {
        let (_, stats) = macInbox.take()
        if let stats { macStats = stats }
    }

    // MARK: - Selection

    func isSelected(_ item: Item) -> Bool {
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
        item.verdict == .safe || item.verdict == .review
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
                    if !filteredLargeFiles.contains(where: { $0.path == item.path }) {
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
                if !visible.contains(where: { $0.path == item.path }) { expanded.insert(item.kind) }
                focused = item.path
            }
            return
        }
        section = tile.verdict
        guard let item = tile.item else {
            if let kind = tile.items.first?.kind { expanded.insert(kind) }
            return
        }
        if !visible.contains(where: { $0.path == item.path }) { expanded.insert(item.kind) }
        focused = item.path
    }

    // MARK: - Cleaning & Rescue

    var working: Bool { progress != nil }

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
        let scope: CleanTargetScope = page == .customFolder ? .customFolder : (mode == .mac ? .mac : .devAI)
        let source: CleanSource? = switch page {
        case .customFolder: .customFolder
        case .macJunk: .macJunk
        case .largeFiles: .largeFiles
        default: mode == .devAI ? .devAI : nil
        }
        let roots = scope == .customFolder ? customRoots : []
        await run(total: chosen.count, scope: scope, rescanAfterDev: scope == .devAI) { cleaner, notify in
            cleaner.clean(chosen, source: source, customRoots: roots, onEvent: notify)
            return nil
        }
    }

    func rescue(_ item: Item) async {
        guard !working else { return }
        let scope: CleanTargetScope = page == .customFolder || item.kind == .folderItem ? .customFolder : .devAI
        let roots = scope == .customFolder ? customRoots : []
        await run(total: 1, scope: scope, rescanAfterDev: scope == .devAI) { cleaner, notify in
            notify(.started(item))
            let outcome = cleaner.rescue(item, customRoots: roots) { stage in Task { @MainActor in self.progress?.stage = stage } }
            notify(.finished(item, outcome))
            if case .done(let record) = outcome { return record }
            return nil
        }
    }

    /// Moves the app and the picked items to the Trash. The app goes first, and if it can’t, nothing else moves.
    func uninstall(_ app: InstalledApp, picked: Set<String>) async {
        let items = app.uninstallItems
        guard !working, app.canUninstall, let body = items.first else { return }
        let related = items.dropFirst().filter { picked.contains($0.path) }
        await run(total: 1 + related.count, scope: .mac, rescanAfterDev: false) { cleaner, notify in
            cleaner.uninstall(body, related: related, onEvent: notify)
            return nil
        }
    }

    func stop() { cleaner.stop() }
    func dismissReport() { report = nil }

    private func run(
        total: Int,
        scope: CleanTargetScope,
        rescanAfterDev: Bool,
        _ body: @escaping @Sendable (Cleaner, @escaping @Sendable (CleanEvent) -> Void) -> CleanRecord?
    ) async {
        progress = Progress(total: total)
        cancelAllScans()
        while devScanning || macScanning || customScanning {
            try? await Task.sleep(for: .milliseconds(20))
        }
        report = nil
        let before = Disk.current(), cleaner = cleaner
        let (events, feed) = AsyncStream.makeStream(of: CleanEvent.self)
        let job = Task.detached(priority: .userInitiated) {
            defer { feed.finish() }
            return body(cleaner) { feed.yield($0) }
        }
        var result = Report(before: before)
        for await event in events {
            switch event {
            case .started(let item): progress?.current = Wording.title(item)
            case .finished(let item, let outcome):
                progress?.finished += 1
                switch outcome {
                case .done(let record): result.done.append(record)
                case .skipped(let reason): result.skipped.append((item, Wording.skip(reason)))
                case .failed(let message): result.skipped.append((item, Wording.failure(message)))
                }
            case .erasing: progress?.erasing = true
            }
        }
        result.rescued = await job.value
        result.after = .current()
        progress = nil
        report = result
        forget(Set(result.done.map(\.path)), in: scope)
        history = History(support).load()
        if rescanAfterDev && !result.done.isEmpty {
            rescanDev()
        }
    }

    private func forget(_ paths: Set<String>, in scope: CleanTargetScope) {
        guard !paths.isEmpty else { return }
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

    private static func hasAncestor(_ path: String, in folders: Set<String>) -> Bool {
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
                return devItems.values.filter { isSelected($0) && !devCovered.contains($0.path) }.sorted { $0.freed > $1.freed }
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

    private func refreshDerived() {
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

    private func rebuildDev() {
        let byID = Dictionary(devItems.values.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        devCovered = Set(devItems.values.filter { $0.parent.flatMap { byID[$0] }?.verdict == .safe }.map(\.path))
        let shown = devItems.values.filter { $0.verdict != nil && !devCovered.contains($0.path) }
        summaries = Dictionary(grouping: shown, by: { $0.verdict! }).mapValues { Summary(count: $0.count, freed: reclaimableDev($0)) }
        let text = query.trimmingCharacters(in: .whitespaces)
        let activeVerdict = section
        let filtered = shown.filter {
            $0.verdict == activeVerdict && (
                text.isEmpty
                    || $0.path.localizedCaseInsensitiveContains(text)
                    || $0.label.localizedCaseInsensitiveContains(text)
                    || Wording.title($0).localizedCaseInsensitiveContains(text)
            )
        }
        let next = Dictionary(grouping: filtered, by: \.kind).map { kind, list in
            let sorted = list.sorted { ($0.freed, $1.path) > ($1.freed, $0.path) }
            let small = sorted.firstIndex { $0.freed < Self.smallSize } ?? sorted.count
            let cut = sorted.count - max(small, 3) < 3 || !text.isEmpty ? sorted.count : max(small, 3)
            return Group(kind: kind, main: Array(sorted[..<cut]), small: Array(sorted[cut...]), freed: reclaimableDev(list))
        }.sorted { $0.freed > $1.freed }
        if next != groups { groups = next }
        let byVerdict = Dictionary(grouping: shown, by: { $0.verdict! })
        overview = Verdict.allCases.map { MapBlock(id: $0.rawValue, verdict: $0, items: byVerdict[$0] ?? [], limit: 64) }
            .filter { $0.bytes > 0 }
            .sorted { $0.bytes > $1.bytes }
        map = [MapBlock(id: activeVerdict.rawValue, verdict: activeVerdict, items: filtered, limit: 64)].filter { $0.bytes > 0 }
    }

    private func rebuildMac() {
        let junkList = Array(macJunkItems.values)
        macJunkSummary = Summary(count: junkList.count, freed: junkList.reduce(0) { $0 + $1.freed })
        macLargeSummary = Summary(count: macLargeItems.count, freed: macLargeItems.reduce(0) { $0 + $1.size })

        let text = macJunkQuery.trimmingCharacters(in: .whitespaces)
        let filtered = junkList.filter { text.isEmpty || $0.path.localizedCaseInsensitiveContains(text) || $0.label.localizedCaseInsensitiveContains(text) }
        let kindOrder: [Kind] = [.appCache, .browserCache, .appLog, .oldInstaller, .trashItem]
        let next = kindOrder.compactMap { kind -> Group? in
            let list = filtered.filter { $0.kind == kind }.sorted { ($0.freed, $1.path) > ($1.freed, $0.path) }
            guard !list.isEmpty else { return nil }
            let small = list.firstIndex { $0.freed < Self.smallSize } ?? list.count
            let cut = list.count - max(small, 5) < 3 || !text.isEmpty ? list.count : max(small, 5)
            return Group(kind: kind, main: Array(list[..<cut]), small: Array(list[cut...]), freed: list.reduce(0) { $0 + $1.freed })
        }
        if next != macJunkGroups { macJunkGroups = next }

        macOverview = [
            MapBlock(id: "mac-junk", verdict: .safe, items: junkList, limit: 64, customSymbol: "sparkles"),
            MapBlock(id: "mac-large", verdict: .review, items: macLargeItems, limit: 48, customSymbol: "doc.badge.clock", useTotalSize: true),
        ].filter { $0.bytes > 0 }.sorted { $0.bytes > $1.bytes }
    }

    private func rebuildLargeFiles() {
        let now = Date()
        let text = largeQuery.trimmingCharacters(in: .whitespaces)
        let minBytes = largeSizeFilter.rawValue
        let minAgeSeconds = TimeInterval(largeAgeFilter.rawValue) * 86400

        var filtered = macLargeItems.filter { item in
            guard item.size >= minBytes else { return false }
            if largeAgeFilter != .any {
                let refDate = item.modified ?? item.accessed
                guard let refDate, now.timeIntervalSince(refDate) >= minAgeSeconds else { return false }
            }
            guard largeKindFilter.matches(item.fileKind) else { return false }
            if !text.isEmpty {
                let matchesPath = item.path.localizedCaseInsensitiveContains(text)
                let matchesLabel = item.label.localizedCaseInsensitiveContains(text)
                guard matchesPath || matchesLabel else { return false }
            }
            return true
        }

        switch largeSort {
        case .largest:
            filtered.sort { ($0.size, $1.path) > ($1.size, $0.path) }
        case .oldest:
            filtered.sort { ($0.modified ?? .distantFuture, $0.path) < ($1.modified ?? .distantFuture, $1.path) }
        case .name:
            filtered.sort { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
        }

        filteredLargeFiles = filtered
        let visiblePaths = Set(filtered.map(\.path))
        // Drop hidden large-file selections immediately so filtered-out items are never silently cleaned from Overview.
        for path in macLargeByPath.keys where !visiblePaths.contains(path) {
            macIncluded.remove(path)
        }
        if page == .largeFiles, let focused, !visiblePaths.contains(focused) {
            self.focused = nil
        }
        macFilteredLargeSummary = Summary(count: filtered.count, freed: filtered.reduce(0) { $0 + $1.size })
        updateSelected()
    }

    private func rebuildCustom() {
        guard let result = customResult else {
            customVisibleItems = []
            customMap = []
            return
        }
        let base: [Item]
        if let current = customCurrentPath {
            base = result.childrenByDirectory[current] ?? []
        } else if customRoots.count == 1, let only = customRoots.first {
            base = result.childrenByDirectory[only] ?? result.items
        } else {
            base = result.items
        }

        let text = customQuery.trimmingCharacters(in: .whitespaces)
        var filtered = base.filter { item in
            switch customFilter {
            case .all: true
            case .devGit: item.kind == .artifact || item.kind == .worktree || !item.repositories.isEmpty
            case .large: item.kind == .largeFile || item.size >= LargeSizeFilter.mb50.rawValue
            }
        }
        if !text.isEmpty {
            filtered = filtered.filter { $0.path.localizedCaseInsensitiveContains(text) || $0.label.localizedCaseInsensitiveContains(text) }
        }
        // When browsing Dev & Git across the entire scanned tree, surface nested repos/artifacts too.
        if customFilter == .devGit {
            let existing = Set(filtered.map(\.path))
            let nested = result.items.filter { item in
                guard !existing.contains(item.path) else { return false }
                let isSpecial = item.kind == .artifact || item.kind == .worktree || !item.repositories.isEmpty
                guard isSpecial else { return false }
                if !text.isEmpty && !item.path.localizedCaseInsensitiveContains(text) && !item.label.localizedCaseInsensitiveContains(text) {
                    return false
                }
                if let current = customCurrentPath {
                    return item.path.hasPrefix(current + "/")
                }
                return true
            }
            filtered.append(contentsOf: nested)
        }

        switch customSort {
        case .largest:
            filtered.sort { ($0.size, $1.path) > ($1.size, $0.path) }
        case .name:
            filtered.sort { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
        case .newest:
            filtered.sort { ($0.modified ?? .distantPast, $0.path) > ($1.modified ?? .distantPast, $1.path) }
        }

        customVisibleItems = filtered
        let byVerdict = Dictionary(grouping: filtered, by: { $0.verdict ?? .review })
        customMap = Verdict.allCases.map {
            MapBlock(id: "custom-" + $0.rawValue, verdict: $0, items: byVerdict[$0] ?? [], limit: 48, useTotalSize: true, tileTitle: Wording.customTitle)
        }.filter { $0.bytes > 0 }.sorted { $0.bytes > $1.bytes }
    }

    private func updateSelected() {
        let chosen = selection
        if page == .customFolder {
            selected = Summary(count: chosen.count, freed: chosen.reduce(0) { $0 + $1.freed })
        } else if page == .largeFiles || mode == .mac {
            selected = Summary(count: chosen.count, freed: chosen.reduce(0) { $0 + ($1.kind == .largeFile ? $1.size : $1.freed) })
        } else {
            selected = Summary(count: chosen.count, freed: reclaimableDev(chosen))
        }
    }

    private func reclaimableDev(_ list: [Item]) -> Int64 {
        guard let devResult else { return list.reduce(0) { $0 + $1.freed } }
        return devResult.reclaimable(Set(list.map(\.id)))
    }
}

private final class Inbox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Item] = []
    private var progress: ScanStats?

    func add(_ event: ScanEvent) {
        lock.withLock {
            switch event {
            case .item(let item): items.append(item)
            case .progress(let stats): progress = stats
            }
        }
    }

    func take() -> ([Item], ScanStats?) {
        lock.withLock {
            defer { items = []; progress = nil }
            return (items, progress)
        }
    }
}
