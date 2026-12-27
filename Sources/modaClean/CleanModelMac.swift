import CleanCore
import Foundation

extension CleanModel {
    func rescanMac() {
        guard !macScanning, progress == nil else { return }
        let startedWithAccess = access.granted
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
                    try? await Task.sleep(for: Self.snapshotInterval)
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
            self.macScanning = false
            self.macJunkScanner = nil
            self.largeScanner = nil
            guard let outcome else { return }
            // A grant can arrive after Trash was skipped but before the large-file scan finishes.
            if !startedWithAccess, self.access.granted, self.page == .macJunk,
               outcome.junk.trashReadIssue == .accessDenied {
                self.rescanMac()
                return
            }
            let now = Date()
            self.showMac(outcome, date: now)
            let saved = MacScanStore.Saved(date: now, includesProtected: self.includesProtected, result: outcome)
            let targetStore = self.macStore
            Task.detached(priority: .utility) { targetStore.save(saved) }
        }
    }

    func showMac(_ result: MacScanResult, date: Date) {
        macResult = result
        macScannedAt = date
        macStats = result.stats
        macTrashIssue = result.junk.trashReadIssue ?? (result.trashUnreadable ? .accessDenied : nil)
        macSkippedDownloads = result.skippedFolders.contains { $0.hasSuffix("/Downloads") }
        disk = .current()
        macJunkItems = ScanSnapshot.itemsByPath(result.junk.items)
        // Keep installers discovered by both scans in System Junk only (prevents duplicate map IDs and double totals).
        macLargeItems = MacScanResult.deduplicatingLarge(result.large, against: result.junk).items
        macLargeByPath = ScanSnapshot.itemsByPath(macLargeItems)
        // A permanent deletion always requires a new choice after a scan.
        macIncluded = macIncluded.filter { path in
            if let item = macJunkItems[path] { return item.kind != .trashItem }
            return macLargeByPath[path] != nil
        }
        rebuildMac()
        rebuildLargeFiles()
        updateSelected()
    }

    func drainMac() {
        let (_, stats) = macInbox.take()
        if let stats { macStats = stats }
    }

    func rebuildMac() {
        let snapshot = ScanSnapshot.macJunk(junkItems: macJunkItems, largeItems: macLargeItems, query: macJunkQuery)
        macJunkSummary = snapshot.junkSummary
        macLargeSummary = snapshot.largeSummary
        if snapshot.groups != macJunkGroups { macJunkGroups = snapshot.groups }
        macOverview = snapshot.overview
    }

    func rebuildLargeFiles() {
        let snapshot = ScanSnapshot.largeFiles(
            items: macLargeItems,
            query: largeQuery,
            sizeFilter: largeSizeFilter,
            ageFilter: largeAgeFilter,
            kindFilter: largeKindFilter,
            sort: largeSort
        )
        filteredLargeFiles = snapshot.files
        filteredLargePathSet = snapshot.visiblePaths
        // Drop hidden large-file selections immediately so filtered-out items are never silently cleaned from Overview.
        macIncluded.subtract(Set(macLargeByPath.keys).subtracting(snapshot.visiblePaths))
        if page == .largeFiles, let focused, !snapshot.visiblePaths.contains(focused) {
            self.focused = nil
        }
        macFilteredLargeSummary = snapshot.summary
        updateSelected()
    }
}
