import CleanCore
import Foundation

extension CleanModel {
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
                self.showCustom(scanned, date: Date())
                self.recordRecentCustomFolders(scanned.roots)
            case .failure(let error):
                if let customErr = error as? CustomFolderError {
                    self.customError = Wording.customFolderError(customErr)
                } else {
                    self.customError = error.localizedDescription
                }
            }
        }
    }

    func showCustom(_ result: CustomFolderScanResult, date: Date) {
        customResult = result
        customRoots = result.roots
        customScannedAt = date
        customStats = result.stats
        customCurrentPath = result.roots.count == 1 ? result.roots[0] : nil
        disk = .current()
        var map: [String: Item] = [:]
        map.reserveCapacity(result.items.count + result.childrenByDirectory.values.reduce(0) { $0 + $1.count })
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

    func recordRecentCustomFolders(_ paths: [String]) {
        var updated = recentCustomFolders
        var seen = Set(updated)
        for path in paths.reversed() {
            if seen.contains(path) {
                updated.removeAll { $0 == path }
            }
            updated.insert(path, at: 0)
            seen.insert(path)
        }
        recentCustomFolders = Array(updated.prefix(Self.maxRecentFolders))
        defaults?.set(recentCustomFolders, forKey: Self.recentFoldersKey)
    }

    func rebuildCustom() {
        let snapshot = ScanSnapshot.custom(
            result: customResult,
            roots: customRoots,
            currentPath: customCurrentPath,
            query: customQuery,
            filter: customFilter,
            sort: customSort
        )
        customVisibleItems = snapshot.items
        customMap = snapshot.map
    }
}
