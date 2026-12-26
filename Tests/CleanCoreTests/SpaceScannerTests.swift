@testable import CleanCore
import Darwin
import Foundation
import XCTest

final class SpaceScannerTests: Fixture {
    private func fill(_ path: String, _ bytes: Int) throws {
        try FileManager.default.createDirectory(at: url(path).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x7A, count: bytes).write(to: url(path))
    }

    private func measure(protected: Bool = false, access: Bool = true, threads: Int = 4) throws -> SpaceResult {
        var options = options
        options.includeProtected = protected
        options.threads = threads
        return try XCTUnwrap(SpaceScanner(options: options, applications: url("apps").path, floor: 100_000, fullDiskAccess: access).run())
    }

    private func names(_ result: SpaceResult, _ folder: String) -> [String] { result.children[folder]?.map(\.label) ?? [] }

    func testFolderSizesAddUpAtEveryLevel() throws {
        try fill("home/Library/Caches/big/blob.bin", 400_000)
        try fill("home/Library/Application Support/App/data.db", 200_000)
        try fill("home/Library/small.txt", 5_000)
        try fill("home/movie.mov", 300_000)
        try fill("apps/Tool.app/Contents/MacOS/tool", 500_000)
        for threads in [1, 6] {
            let before = try fingerprint()
            let result = try measure(threads: threads)
            XCTAssertEqual(try fingerprint(), before)
            XCTAssertEqual(names(result, SpaceResult.top), ["Library", "apps", "movie.mov"])
            XCTAssertEqual(names(result, home.path + "/Library"), ["Caches", "Application Support"])
            XCTAssertEqual(names(result, home.path + "/Library/Caches/big"), ["blob.bin"])
            let top = try XCTUnwrap(result.children[SpaceResult.top])
            XCTAssertEqual(result.total, top.reduce(0) { $0 + $1.size })
            let below = try XCTUnwrap(result.children[home.path + "/Library"]).reduce(0) { $0 + $1.size }
            XCTAssertGreaterThan(top[0].size, below, "small files still count")
            // Apps are measured but never opened up.
            XCTAssertEqual(names(result, url("apps").path), ["Tool.app"])
            XCTAssertNil(result.children[url("apps").path + "/Tool.app"])
            XCTAssertEqual(result.files, 5)
        }
    }

    func testNothingInTheResultCanBeCleaned() throws {
        try fill("home/movie.mov", 300_000)
        let items = try measure().children.values.flatMap { $0 }
        XCTAssertFalse(items.isEmpty)
        XCTAssertTrue(items.allSatisfy { $0.verdict == nil })
        let outcomes = Cleaner(options: options, support: url("support")).clean(items)
        XCTAssertTrue(outcomes.allSatisfy { $0 == .skipped(.notAllowed) })
        XCTAssertTrue(FileManager.default.fileExists(atPath: url("home/movie.mov").path))
    }

    func testPlacesWithoutPermissionAreReportedInsteadOfShownAsEmpty() throws {
        try fill("home/Library/Containers/com.example/data", 300_000)
        try fill("home/Pictures/Photos Library.photoslibrary/originals/a", 300_000)
        try fill("home/Documents/report.pdf", 300_000)
        try fill("home/Locked/secret", 300_000)
        try fill("home/Library/Caches/blob", 300_000)
        chmod(url("home/Locked").path, 0)
        defer { chmod(url("home/Locked").path, 0o755) }

        let limited = try measure(access: false)
        func missing(_ result: SpaceResult) -> Set<String> { Set(result.children.values.flatMap { $0 }.filter { $0.reasons == [.notCounted] }.map(\.label)) }
        XCTAssertEqual(missing(limited), ["Containers", "Photos Library.photoslibrary", "Documents", "Locked"])
        XCTAssertTrue(limited.skippedProtected)
        XCTAssertFalse(limited.fullDiskAccess)

        let full = try measure(protected: true, access: true)
        XCTAssertEqual(missing(full), ["Locked"])
        XCTAssertGreaterThanOrEqual(full.total - limited.total, 900_000)
    }

    func testHardLinksCountOnceAndSymlinksAreNotFollowed() throws {
        try fill("home/a/blob", 400_000)
        try FileManager.default.createDirectory(at: url("home/b"), withIntermediateDirectories: true)
        try FileManager.default.linkItem(at: url("home/a/blob"), to: url("home/b/blob"))
        try FileManager.default.createSymbolicLink(at: url("home/loop"), withDestinationURL: home)
        let total = try measure().total
        XCTAssertGreaterThanOrEqual(total, 400_000)
        XCTAssertLessThan(total, 500_000)
    }

    func testAPFSClonesAndHardLinksCountOnce() throws {
        let payload = Data((0..<400_000).map { UInt8(truncatingIfNeeded: $0 &* 17) })
        try FileManager.default.createDirectory(at: url("home/one"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: url("home/two"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: url("home/three"), withIntermediateDirectories: true)
        try payload.write(to: url("home/one/blob"))
        XCTAssertEqual(clonefile(url("home/one/blob").path, url("home/two/blob").path, 0), 0)
        try FileManager.default.linkItem(at: url("home/one/blob"), to: url("home/three/blob"))

        let cloned = try measure()
        XCTAssertGreaterThanOrEqual(cloned.total, 400_000)
        XCTAssertLessThan(cloned.total, 500_000, "APFS clones and hard links must not be added twice")

        try fill("home/four/copy", 400_000)
        let copied = try measure()
        XCTAssertGreaterThanOrEqual(copied.total, 800_000)
    }

    func testRemovingACleanedItemUpdatesEveryFolderAbove() throws {
        try fill("home/work/one/a.bin", 400_000)
        try fill("home/work/two/b.bin", 300_000)
        var result = try measure()
        let total = result.total
        result.remove(home.path + "/work/one")
        XCTAssertNil(result.children[home.path + "/work/one"])
        XCTAssertEqual(names(result, home.path + "/work"), ["two"])
        XCTAssertEqual(result.children[SpaceResult.top]?.first?.size, result.total)
        XCTAssertLessThanOrEqual(result.total, total - 400_000)
        XCTAssertEqual(result.files, 1)
        let same = result.total
        result.remove(home.path + "/never/there")
        XCTAssertEqual(result.total, same)
    }

    func testCancelStopsTheScan() throws {
        try fill("home/a/blob", 400_000)
        let scanner = SpaceScanner(options: options, applications: url("apps").path)
        scanner.cancel()
        XCTAssertNil(scanner.run())
    }
}
