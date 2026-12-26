import Synchronization

/// Lightweight counters used by regression tests. Safe under parallel scans.
enum ScanMetrics {
    private static let scannerRuns = Atomic(0)
    private static let homeWalks = Atomic(0)
    private static let directoryReads = Atomic(0)

    static func reset() {
        scannerRuns.store(0, ordering: .relaxed)
        homeWalks.store(0, ordering: .relaxed)
        directoryReads.store(0, ordering: .relaxed)
    }

    static var scannerRunCount: Int { scannerRuns.load(ordering: .relaxed) }
    static var homeWalkCount: Int { homeWalks.load(ordering: .relaxed) }
    static var directoryReadCount: Int { directoryReads.load(ordering: .relaxed) }

    static func noteScannerRun() { scannerRuns.add(1, ordering: .relaxed) }
    static func noteHomeWalk() { homeWalks.add(1, ordering: .relaxed) }
    static func noteDirectoryRead() { directoryReads.add(1, ordering: .relaxed) }
}
