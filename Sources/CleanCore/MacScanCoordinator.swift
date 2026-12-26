import Foundation
import Synchronization

/// Combined Mac-mode scan: Library junk plus one Home walk that collects both installers and large files.
/// Existing `MacJunkScanner` and `LargeFileScanner` APIs stay independently callable.
public final class MacScanCoordinator: @unchecked Sendable {
    private let options: ScanOptions
    private let support: URL
    private let onEvent: @Sendable (ScanEvent) -> Void
    private let junk: MacJunkScanner
    private let files: LargeFileScanner
    private let cancelled = Atomic(false)
    /// Home walks performed by the last `run`. Combined Mac mode walks Home once.
    private(set) var homeWalkCount = 0

    public init(
        options: ScanOptions = ScanOptions(),
        support: URL = Cleaner.defaultSupport,
        onEvent: @escaping @Sendable (ScanEvent) -> Void = { _ in }
    ) {
        self.options = options
        self.support = support
        self.onEvent = onEvent
        junk = MacJunkScanner(options: options, support: support, onEvent: onEvent)
        files = LargeFileScanner(options: options, support: support, onEvent: onEvent)
    }

    public func cancel() {
        cancelled.store(true, ordering: .relaxed)
        junk.cancel()
        files.cancel()
    }

    /// Returns nil when cancelled. Home is walked once; Downloads is not listed a second time.
    public func run() -> MacScanResult? {
        let started = DispatchTime.now()
        homeWalkCount = 0
        guard !cancelled.load(ordering: .relaxed) else { return nil }
        guard var junkOut = junk.runScan(includingInstallers: false, installerNames: nil) else { return nil }
        guard !cancelled.load(ordering: .relaxed) else { return nil }
        guard let walked = files.runWalk(collectInstallers: options.includeProtected) else { return nil }
        homeWalkCount = 1
        guard !cancelled.load(ordering: .relaxed) else { return nil }

        if options.includeProtected {
            guard let installers = junk.installers(named: walked.installerNames) else { return nil }
            junkOut.result.items.append(contentsOf: installers)
            junkOut.result.stats = junk.currentStats()
        }

        let dedupedLarge = MacScanResult.deduplicatingLarge(walked.large, against: junkOut.result)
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
    }
}
