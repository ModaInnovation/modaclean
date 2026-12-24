@testable import CleanCore
import Foundation
import XCTest

final class LargeFileTests: Fixture {
    private var bin: URL { root.appendingPathComponent("bin") }
    private var support: URL { root.appendingPathComponent("support") }

    private func cleaner() -> Cleaner {
        let bin = bin
        return Cleaner(options: options, support: support) { url in
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            let target = bin.appendingPathComponent(url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: target)
            return target
        }
    }

    private func writeSized(_ path: String, bytes: Int, daysAgo: Double = 60) throws {
        let file = url(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x7A, count: bytes).write(to: file)
        let date = Date(timeIntervalSinceNow: -daysAgo * 86400)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
    }

    func testDefaultFloorIs50MB() {
        XCTAssertEqual(ScanOptions().largeMinBytes, 50_000_000)
    }

    func testDiscoversCategorizesAndSkipsBundlesGitLibraryAndProtected() throws {
        try writeSized("home/Media/demo.mov", bytes: 200_000, daysAgo: 120)
        try writeSized("home/Backups/archive.zip", bytes: 150_000, daysAgo: 40)
        try writeSized("home/Images/disk.dmg", bytes: 120_000, daysAgo: 400)
        try writeSized("home/Audio/track.wav", bytes: 110_000, daysAgo: 10)
        try writeSized("home/Misc/blob.bin", bytes: 105_000, daysAgo: 5)
        try writeSized("home/Misc/tiny.bin", bytes: 20_000, daysAgo: 5)
        // Must all be skipped:
        try writeSized("home/Library/Application Support/big.dat", bytes: 300_000)
        try writeSized("home/Apps/MyApp.app/Contents/MacOS/binary", bytes: 300_000)
        try writeSized("home/Photos/Library.photoslibrary/originals/big.mov", bytes: 300_000)
        try writeSized("home/Repo/.git/objects/pack/big.pack", bytes: 300_000)
        try writeSized("home/Documents/report.pdf", bytes: 300_000)
        try writeSized("support/Rescued/backup.aar", bytes: 300_000)
        try FileManager.default.createSymbolicLink(at: url("home/Media/sym.mov"), withDestinationURL: url("home/Media/demo.mov"))

        var opts = options
        opts.largeMinBytes = 100_000
        opts.includeProtected = false
        let result = try XCTUnwrap(LargeFileScanner(options: opts, support: support).run())

        XCTAssertEqual(result.items.map(\.label), ["demo.mov", "archive.zip", "disk.dmg", "track.wav", "blob.bin"])
        XCTAssertEqual(result.items.map(\.fileKind), [.video, .archive, .diskImage, .audioImage, .other])
        XCTAssertTrue(result.items.allSatisfy { $0.verdict == .review && $0.reasons == [.largeFile] })
        XCTAssertTrue(result.items.allSatisfy { $0.modified != nil && $0.accessed != nil })
        XCTAssertEqual(result.skippedFolders.count, 3)

        // With protected enabled, Documents file appears.
        opts.includeProtected = true
        let withProtected = try XCTUnwrap(LargeFileScanner(options: opts, support: support).run())
        XCTAssertTrue(withProtected.items.contains { $0.label == "report.pdf" })
    }

    func testTrashAndRestoreAndReverification() throws {
        try writeSized("home/Media/movie.mp4", bytes: 200_000, daysAgo: 90)
        var opts = options
        opts.largeMinBytes = 100_000
        let result = try XCTUnwrap(LargeFileScanner(options: opts, support: support).run())
        let movie = try XCTUnwrap(result.items.first)

        // Modified after scan -> skipped.
        try Data(repeating: 0x01, count: 205_000).write(to: url("home/Media/movie.mp4"))
        XCTAssertEqual(cleaner().clean([movie]), [.skipped(.changed)])

        // Fresh scan -> moved to Trash (never rm -rf), recorded with .largeFiles, restorable.
        let fresh = try XCTUnwrap(LargeFileScanner(options: opts, support: support).run())
        let freshMovie = try XCTUnwrap(fresh.items.first)
        guard case .done(let record)? = cleaner().clean([freshMovie]).first else { return XCTFail() }
        XCTAssertEqual(record.method, .trashed)
        XCTAssertEqual(record.source, .largeFiles)
        XCTAssertFalse(FileManager.default.fileExists(atPath: freshMovie.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(record.trashPath)))

        try cleaner().restore(record)
        XCTAssertTrue(FileManager.default.fileExists(atPath: freshMovie.path))
    }
}
