import CleanCore
import Foundation
import ModaAppCore
import Observation

/// State behind Folder Sizes: one read-only scan plus the folder being looked at.
@MainActor
@Observable
final class SpaceModel {
    private(set) var result: SpaceResult?
    private(set) var current = SpaceResult.top
    private(set) var scanning = false
    private(set) var scannedAt: Date?
    private(set) var restrictedScanDate: Date?
    private(set) var stats = ScanStats()

    @ObservationIgnored private let options: ScanOptions
    @ObservationIgnored private let store: ScanCache<SpaceResult>
    @ObservationIgnored private var scanner: SpaceScanner?

    init(options: ScanOptions, store: ScanCache<SpaceResult>) {
        self.options = options
        self.store = store
    }

    // MARK: - Scanning

    func restore(fullDiskAccess: Bool, includingProtected: Bool) {
        guard result == nil, !scanning, let saved = store.load() else { return }
        // 可以展示范围更小的旧结果，不能展示当前权限或设置已排除的位置。
        guard !saved.result.fullDiskAccess || fullDiskAccess,
              includingProtected || (!saved.includesProtected && saved.result.skippedProtected) else {
            restrictedScanDate = saved.date
            return
        }
        show(saved.result, date: saved.date)
    }

    func scan(includingProtected: Bool) {
        guard !scanning else { return }
        var options = options
        options.includeProtected = includingProtected
        scanning = true
        stats = ScanStats()
        let scanner = SpaceScanner(options: options, applications: options.applicationFolders.first ?? "") { [weak self] event in
            guard case .progress(let stats) = event else { return }
            Task { @MainActor in
                guard let self, self.scanner != nil else { return }
                self.stats = stats
            }
        }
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
        await store.persist(.init(date: scannedAt, includesProtected: !result.skippedProtected, result: result))
    }

    func show(_ result: SpaceResult, date: Date) {
        self.result = result
        restrictedScanDate = nil
        scannedAt = date
        stats = result.stats
        stayInside()
    }

    /// Takes cleaned items off the totals without another full scan.
    func forget(_ paths: Set<String>) {
        guard result != nil else { return }
        for path in paths { result?.remove(path) }
        stayInside()
    }

    /// The folder on screen may be gone or empty now. Fall back to the nearest one that still has contents.
    private func stayInside() {
        guard let result else { return }
        while current != SpaceResult.top, result.children[current]?.isEmpty ?? true { current = result.parent(of: current) }
    }

    // MARK: - Browsing

    var visible: [Item] { result?.children[current] ?? [] }

    var currentSize: Int64 {
        guard let result, current != SpaceResult.top else { return result?.total ?? 0 }
        return result.children[result.parent(of: current)]?.first { $0.path == current }?.size ?? 0
    }

    /// Everything in this folder that is too small to list on its own.
    var smallerSize: Int64 { max(0, currentSize - visible.reduce(0) { $0 + $1.size }) }

    var map: [MapBlock] {
        [MapBlock(id: "folders", verdict: .safe, items: visible, limit: 40, useTotalSize: true, tileTitle: title)].filter { $0.bytes > 0 }
    }

    /// Nil path is the first level.
    var crumbs: [(name: String, path: String?)] {
        var list: [(name: String, path: String?)] = [], path = current
        while let result, path != SpaceResult.top {
            list.insert((name(of: path), path), at: 0)
            path = result.parent(of: path)
        }
        return [(name: tr("这台 Mac", "This Mac"), path: nil)] + list
    }

    func canOpen(_ path: String) -> Bool { !(result?.children[path]?.isEmpty ?? true) }

    func open(_ path: String) -> Bool {
        guard path == SpaceResult.top || canOpen(path) else { return false }
        current = path
        return true
    }

    func leave() -> Bool {
        guard let result, current != SpaceResult.top else { return false }
        current = result.parent(of: current)
        return true
    }

    func title(_ item: Item) -> String { name(of: item.path) }

    func name(of path: String) -> String {
        if path == "/Applications" { return tr("应用程序", "Applications") }
        if path == (result?.home ?? "") + "/Library" { return tr("资源库", "Library") }
        return (path as NSString).lastPathComponent
    }

    // MARK: - Handing over to Custom Folder

    /// The folder Custom Folder should scan for this item, or nil where cleaning by hand isn’t safe.
    func cleanableFolder(for item: Item) -> String? {
        guard let result, item.reasons != [.notCounted] else { return nil }
        let isFolder = item.fileKind == nil && !SafetyPolicy.isPackageName(item.label)
        let folder = isFolder ? item.path : (item.path as NSString).deletingLastPathComponent
        let blocked = SafetyPolicy.isForbiddenCustomFolder(folder, home: result.home, support: Cleaner.defaultSupport.path)
        return blocked ? nil : folder
    }
}
