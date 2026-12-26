@testable import CleanCore
import Foundation
import XCTest

final class MacScanCoordinatorTests: Fixture {
    private var support: URL { root.appendingPathComponent("support") }

    private func writeSized(_ path: String, bytes: Int, daysAgo: Double = 14) throws {
        let file = url(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x5A, count: bytes).write(to: file)
        let date = Date(timeIntervalSinceNow: -daysAgo * 86400)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.deletingLastPathComponent().path)
    }

    func testCombinedWalkMatchesSequentialMacScanAndWalksHomeOnce() throws {
        try writeSized("home/Library/Caches/com.example.tool/data.bin", bytes: 16_000, daysAgo: 10)
        try writeSized("home/Library/Logs/com.example.tool/app.log", bytes: 8_000, daysAgo: 10)
        try writeSized("home/Downloads/old-app.dmg", bytes: 120_000, daysAgo: 20)
        try writeSized("home/Media/movie.mov", bytes: 150_000, daysAgo: 40)
        try writeSized("home/.Trash/old.zip", bytes: 9_000, daysAgo: 5)

        var opts = options
        opts.includeProtected = true
        opts.largeMinBytes = 100_000
        opts.runningAppsOverride = []

        let junk = try XCTUnwrap(MacJunkScanner(options: opts, support: support).run())
        let large = try XCTUnwrap(LargeFileScanner(options: opts, support: support).run())
        let sequentialJunk = Set(junk.result.items.map(\.path))
        let sequentialLarge = Set(MacScanResult.deduplicatingLarge(large, against: junk.result).items.map(\.path))

        let coordinator = MacScanCoordinator(options: opts, support: support)
        let combined = try XCTUnwrap(coordinator.run())
        XCTAssertEqual(coordinator.homeWalkCount, 1)
        XCTAssertEqual(Set(combined.junk.items.map(\.path)), sequentialJunk)
        XCTAssertEqual(Set(combined.large.items.map(\.path)), sequentialLarge)
        XCTAssertTrue(combined.junk.items.contains { $0.kind == .oldInstaller && $0.label == "old-app.dmg" })
        XCTAssertTrue(combined.large.items.contains { $0.label == "movie.mov" })
        XCTAssertFalse(combined.large.items.contains { $0.label == "old-app.dmg" })
        XCTAssertEqual(combined.trashUnreadable, junk.trashUnreadable)
    }

    func testIndependentMacAPIsStayBackwardCompatible() throws {
        try writeSized("home/Library/Caches/com.example.tool/data.bin", bytes: 16_000)
        try writeSized("home/Media/movie.mov", bytes: 150_000, daysAgo: 40)
        var opts = options
        opts.largeMinBytes = 100_000
        opts.runningAppsOverride = []
        let junk = try XCTUnwrap(MacJunkScanner(options: opts, support: support).run())
        let large = try XCTUnwrap(LargeFileScanner(options: opts, support: support).run())
        XCTAssertTrue(junk.result.items.contains { $0.kind == .appCache })
        XCTAssertEqual(large.items.map(\.label), ["movie.mov"])
    }

    func testCancelStopsCombinedScan() throws {
        try writeSized("home/Media/movie.mov", bytes: 150_000)
        let coordinator = MacScanCoordinator(options: options, support: support)
        coordinator.cancel()
        XCTAssertNil(coordinator.run())
    }
}
