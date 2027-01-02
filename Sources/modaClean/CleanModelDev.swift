import CleanCore
import Foundation

extension CleanModel {
    func rescanDev() {
        guard !devScanning, progress == nil else { return }
        if inventory.autoInspectEnabled || inventory.inventory != nil {
            inventory.refresh(fullDiskAccess: access.granted)
        }
        devScanning = true
        devStats = ScanStats()
        pendingDevSnapshot = nil
        lastDevSnapshotAt = nil
        devScanGeneration += 1
        let generation = devScanGeneration
        let streaming = devResult == nil
        var scanOptions = options
        scanOptions.includeProtected = includesProtected
        let inbox = devInbox
        let scanner = CleanCore.Scanner(options: scanOptions, support: support) { inbox.add($0) }
        devScanner = scanner
        Task { [weak self] in
            if streaming { await self?.devIndex.replace([:]) }
            async let finished = Task.detached(priority: .userInitiated) { scanner.run() }.value
            let ticker = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: Self.snapshotInterval)
                    await self?.drainDev(streaming: streaming, generation: generation)
                }
            }
            let result = await finished
            ticker.cancel()
            guard let self else { return }
            _ = inbox.take()
            self.devScanGeneration += 1
            self.pendingDevSnapshot = nil
            self.devScanning = false
            self.devScanner = nil
            guard let result else {
                if self.devResult == nil {
                    self.devItems = [:]
                    self.rebuildDev()
                    self.updateSelected()
                    let index = self.devIndex
                    Task { await index.replace([:]) }
                }
                return
            }
            let now = Date()
            self.show(result, date: now)
            let saved = ScanStore.Saved(date: now, includesProtected: self.includesProtected, result: result)
            let targetStore = self.store
            Task.detached(priority: .utility) { targetStore.save(saved) }
        }
    }

    func show(_ result: ScanResult, date: Date) {
        pendingDevSnapshot = nil
        devResult = result
        devScannedAt = date
        devStats = result.stats
        disk = .current()
        devItems = ScanSnapshot.itemsByPath(result.items)
        devIncluded.formIntersection(Set(devItems.keys))
        rebuildDev()
        let items = devItems
        let index = devIndex
        Task { await index.replace(items) }
    }

    func drainDev(streaming: Bool, generation: Int) async {
        guard generation == devScanGeneration, devScanning else { return }
        let (itemsFound, stats) = devInbox.take()
        if let stats { devStats = stats }
        if streaming, !itemsFound.isEmpty {
            await devIndex.merge(itemsFound)
            guard generation == devScanGeneration, devScanning else { return }
            pendingDevSnapshot = await devIndex.snapshot(result: devResult, query: query, section: section, filter: devFilter, sort: devSort)
        }
        commitPendingDevSnapshot(force: false, generation: generation)
    }

    /// Applies a prepared snapshot on the main actor. Kept tiny so a 1,000+ item list stays inside one frame.
    func commitDevSnapshot(_ snapshot: DevViewSnapshot, replaceItems: Bool = true) {
        if replaceItems { devItems = snapshot.items }
        devCovered = snapshot.covered
        summaries = snapshot.summaries
        devZombieCount = snapshot.sectionZombieCount
        devTotalZombieCount = snapshot.totalZombieCount
        devTotalZombieFreed = snapshot.totalZombieFreed
        if snapshot.groups != groups { groups = snapshot.groups }
        overview = snapshot.overview
        map = snapshot.map
        updateSelected()
        lastDevSnapshotAt = ContinuousClock.now
    }

    func rebuildDev() {
        let snapshot = ScanSnapshot.dev(items: devItems, result: devResult, query: query, section: section, filter: devFilter, sort: devSort, includeItems: false)
        commitDevSnapshot(snapshot, replaceItems: false)
    }

    func reclaimableDev(_ list: [Item]) -> Int64 {
        ScanSnapshot.reclaimableDev(list, result: devResult)
    }

    private func commitPendingDevSnapshot(force: Bool, generation: Int) {
        guard generation == devScanGeneration, let snapshot = pendingDevSnapshot else { return }
        if !force, let lastDevSnapshotAt, ContinuousClock.now - lastDevSnapshotAt < Self.snapshotInterval {
            return
        }
        pendingDevSnapshot = nil
        commitDevSnapshot(snapshot)
    }
}
