import CleanCore
import Foundation
import Observation

/// State behind Apps: one read-only scan. Selection and cleaning stay in `CleanModel`.
@MainActor
@Observable
final class AppsModel {
    /// Focus target for the row that gathers everything no app could be matched to.
    static let unclaimed = "unclaimed"

    private(set) var result: AppsResult?
    private(set) var scanning = false
    private(set) var scannedAt: Date?
    private(set) var restrictedScanDate: Date?
    private(set) var stats = ScanStats()
    private(set) var visible: [InstalledApp] = []
    private(set) var duplicateFamilies: [AppVersionFamily] = []
    private(set) var visibleFamilies: [AppVersionFamily] = []
    private(set) var familyByAppPath: [String: AppVersionFamily] = [:]
    private(set) var map: [MapBlock] = []
    var query = "" { didSet { if query != oldValue { rebuild() } } }
    var filter: AppsFilter = .all { didSet { if filter != oldValue { rebuild() } } }

    @ObservationIgnored private let options: ScanOptions
    @ObservationIgnored private let support: URL
    @ObservationIgnored private let store: ScanCache<AppsResult>
    @ObservationIgnored private var scanner: AppsScanner?

    init(options: ScanOptions, support: URL, store: ScanCache<AppsResult>) {
        self.options = options
        self.support = support
        self.store = store
    }

    func restore(fullDiskAccess: Bool) {
        guard result == nil, !scanning, let saved = store.load() else { return }
        guard !saved.result.fullDiskAccess || fullDiskAccess else {
            restrictedScanDate = saved.date
            return
        }
        show(saved.result, date: saved.date)
    }

    func scan() {
        guard !scanning else { return }
        scanning = true
        stats = ScanStats()
        let scanner = AppsScanner(options: options, support: support, onEvent: { [weak self] event in
            guard case .progress(let stats) = event else { return }
            Task { @MainActor in
                guard let self, self.scanner != nil else { return }
                self.stats = stats
            }
        })
        self.scanner = scanner
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) { scanner.run() }.value
            guard let self else { return }
            let cancelled = self.scanner == nil
            self.scanner = nil
            if let result, !cancelled {
                show(result, date: Date())
                await persist()
            } else if let old = self.result {
                stats = old.stats
            }
            scanning = false
        }
    }

    func cancel() {
        scanner?.cancel()
        scanner = nil
    }

    func persist() async {
        guard let result, let scannedAt else {
            restrictedScanDate = nil
            return store.invalidate()
        }
        await store.persist(.init(date: scannedAt, result: result))
    }

    func show(_ result: AppsResult, date: Date) {
        self.result = result
        restrictedScanDate = nil
        scannedAt = date
        stats = result.stats
        rebuild()
    }

    func forget(_ paths: Set<String>) {
        guard result != nil else { return }
        result?.remove(paths)
        rebuild()
    }

    var total: Int64 { result?.apps.reduce(0) { $0 + $1.size } ?? 0 }
    var unclaimedSize: Int64 { result?.unclaimed.reduce(0) { $0 + $1.size } ?? 0 }
    /// Every cache that may be cleaned, once each even when two apps share it.
    var cleanable: [Item] {
        var seen: Set<String> = []
        return (result?.apps ?? []).flatMap(\.caches).filter { $0.verdict != nil && seen.insert($0.path).inserted }
    }

    /// Keyboard order: the apps, then the unclaimed row.
    var rows: [String] { visible.map(\.path) + (showsUnclaimed ? [Self.unclaimed] : []) }
    var showsUnclaimed: Bool { filter == .all && query.isEmpty && !(result?.unclaimed.isEmpty ?? true) }
    var duplicateFamilyCount: Int { duplicateFamilies.count }
    var duplicateAppCount: Int { duplicateFamilies.reduce(0) { $0 + $1.apps.count } }

    func family(for app: InstalledApp) -> AppVersionFamily? {
        familyByAppPath[app.path]
    }

    func isMostRecentlyUsedInDuplicateFamily(_ app: InstalledApp) -> Bool {
        familyByAppPath[app.path]?.mostRecentlyUsedPath == app.path
    }

    private func rebuild() {
        let allApps = result?.apps ?? []
        duplicateFamilies = AppsScanner.multiVersionFamilies(in: allApps)
        var byPath: [String: AppVersionFamily] = [:]
        for family in duplicateFamilies {
            for app in family.apps {
                byPath[app.path] = family
            }
        }
        familyByAppPath = byPath

        let text = query.trimmingCharacters(in: .whitespaces)
        func matches(_ app: InstalledApp) -> Bool {
            if text.isEmpty { return true }
            let familyName = byPath[app.path]?.displayName ?? ""
            return app.name.localizedCaseInsensitiveContains(text)
                || app.bundleID.localizedCaseInsensitiveContains(text)
                || app.path.localizedCaseInsensitiveContains(text)
                || (!familyName.isEmpty && familyName.localizedCaseInsensitiveContains(text))
        }

        if filter == .multiVersion {
            visibleFamilies = duplicateFamilies.compactMap { family in
                guard text.isEmpty
                    || family.displayName.localizedCaseInsensitiveContains(text)
                    || family.apps.contains(where: matches) else {
                    return nil
                }
                return family
            }
            visible = visibleFamilies.flatMap(\.apps)
        } else {
            visibleFamilies = duplicateFamilies
            visible = allApps.filter(matches)
        }

        let names = Dictionary(visible.map { ($0.path, $0.name) }, uniquingKeysWith: { $1 })
        let tiles = visible.map { app in
            var item = app.body
            item.size = app.size
            return item
        }
        map = [MapBlock(id: "apps", verdict: .safe, items: tiles, limit: 40, useTotalSize: true, tileTitle: { names[$0.path] ?? $0.label })].filter { $0.bytes > 0 }
    }
}
