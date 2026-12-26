@testable import CleanCore
@testable import modaClean
import AppKit
import XCTest

@MainActor
final class SnapshotAndIconCacheTests: XCTestCase {
    private func item(_ id: Int, _ path: String, kind: Kind = .artifact, verdict: Verdict = .safe, freed: Int64 = 50_000_000) -> Item {
        var item = Item(id: id, path: path, kind: kind, label: (path as NSString).lastPathComponent)
        item.freed = freed
        item.size = freed
        item.verdict = verdict
        item.reasons = [.regenerable]
        return item
    }

    private func largeItems(_ count: Int) -> [Item] {
        (0..<count).map { index in
            let kind: Kind = index.isMultiple(of: 3) ? .cache : .artifact
            let verdict: Verdict = index.isMultiple(of: 11) ? .review : .safe
            return item(index, "/scan/p\(index)/item", kind: kind, verdict: verdict, freed: Int64(80_000_000 - index * 1_000))
        }
    }

    func testDevSnapshotMatchesModelRebuildForFoldedLists() {
        let items = (0..<40).map { item($0, "/p\($0)/x", freed: $0 < 5 ? 100_000_000 : 1000) }
        let result = ScanResult(items: items, bundles: [], stats: ScanStats(), skippedFolders: [])
        let snapshot = ScanSnapshot.dev(items: ScanSnapshot.itemsByPath(items), result: result, query: "", section: .safe)
        let model = CleanModel(store: ScanStore(url: nil))
        model.show(result, date: Date())
        XCTAssertEqual(snapshot.groups, model.groups)
        XCTAssertEqual(snapshot.summaries[.safe]?.count, model.summaries[.safe]?.count)
        XCTAssertEqual(model.groups.first?.main.count, 5)
        XCTAssertEqual(model.groups.first?.small.count, 35)
    }

    func testLargeDevSnapshotBuildAndMainThreadCommitStayUnderFrameBudget() async {
        let items = largeItems(1_200)
        let result = ScanResult(items: items, bundles: [], stats: ScanStats(), skippedFolders: [])
        let byPath = ScanSnapshot.itemsByPath(items)
        _ = ScanSnapshot.dev(items: byPath, result: result, query: "", section: .safe)

        let buildStart = ContinuousClock.now
        let snapshot = ScanSnapshot.dev(items: byPath, result: result, query: "", section: .safe)
        let buildElapsed = ContinuousClock.now - buildStart
        XCTAssertEqual(snapshot.items.count, 1_200)
        XCTAssertFalse(snapshot.groups.isEmpty)
        XCTAssertLessThan(buildElapsed, .milliseconds(50), "background snapshot build should stay cheap for 1,200 items")

        let detached = await Task.detached(priority: .userInitiated) {
            ScanSnapshot.dev(items: byPath, result: result, query: "", section: .safe)
        }.value
        XCTAssertEqual(detached.groups, snapshot.groups)

        let model = CleanModel(store: ScanStore(url: nil))
        model.commitDevSnapshot(snapshot)
        let commitStart = ContinuousClock.now
        model.commitDevSnapshot(detached)
        let commitElapsed = ContinuousClock.now - commitStart
        XCTAssertLessThan(commitElapsed, .milliseconds(16), "main-thread snapshot commit must stay under one 60 Hz frame")

        model.show(result, date: Date())
        var rebuildSamples: [Duration] = []
        var commitSamples: [Duration] = []
        for _ in 0..<7 {
            let rebuildStart = ContinuousClock.now
            model.rebuildDev()
            rebuildSamples.append(ContinuousClock.now - rebuildStart)
            let applyStart = ContinuousClock.now
            model.commitDevSnapshot(snapshot)
            commitSamples.append(ContinuousClock.now - applyStart)
        }
        rebuildSamples.sort()
        commitSamples.sort()
        XCTAssertEqual(model.summaries.values.reduce(0) { $0 + $1.count }, 1_200)
        // Full synchronous rebuild still builds the snapshot on the caller. Debug `--parallel` CI sits
        // around 16 ms, so keep a realistic budget that still catches multi-frame regressions.
        XCTAssertLessThan(rebuildSamples[rebuildSamples.count / 2], .milliseconds(50), "synchronous rebuild must stay cheap for 1,200 items")
        XCTAssertLessThan(commitSamples[commitSamples.count / 2], .milliseconds(16), "main-thread snapshot commit must stay under one 60 Hz frame")
    }

    func testAppIconCacheHitsOnSecondLookupAndHonorsCapacity() async {
        let loads = LoadCounter()
        let cache = AppIconCache(capacity: 2) { path in
            loads.increment()
            let image = NSImage(size: NSSize(width: 8, height: 8))
            image.setName(path)
            return image
        }

        let first = await cache.image(for: "/Apps/One.app")
        XCTAssertEqual(loads.value, 1)
        XCTAssertEqual(cache.misses, 1)
        XCTAssertTrue(cache.contains("/Apps/One.app"))

        let second = await cache.image(for: "/Apps/One.app")
        XCTAssertEqual(loads.value, 1, "second lookup must hit the cache instead of asking Launch Services again")
        XCTAssertEqual(cache.hits, 1)
        XCTAssertTrue(first === second)

        _ = await cache.image(for: "/Apps/Two.app")
        _ = await cache.image(for: "/Apps/Three.app")
        XCTAssertEqual(cache.count, 2)
        XCTAssertFalse(cache.contains("/Apps/One.app"), "least-recently used icon should be evicted at capacity")
        XCTAssertTrue(cache.contains("/Apps/Three.app"))

        cache.prefetch(["/Apps/Four.app", "/Apps/Three.app"])
        let deadline = ContinuousClock.now + .seconds(2)
        while !cache.contains("/Apps/Four.app"), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(cache.contains("/Apps/Four.app"))
        XCTAssertEqual(cache.count, 2)
    }
}

private final class LoadCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}
