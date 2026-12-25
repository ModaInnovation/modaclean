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

    func testGitProtectedRegularFilesInLargeFileScannerAndCleaner() throws {
        try clone("home/repo")
        try writeSized("home/repo/pushed.bin", bytes: 150_000)
        try writeSized("home/repo/dirty.bin", bytes: 150_000)
        try commit("home/repo", "add large files")
        try git(url("home/repo"), "push", "-q", "origin", "main")
        // Modify tracked file with same size and add untracked files (root + nested).
        try Data(repeating: 0x55, count: 150_000).write(to: url("home/repo/dirty.bin"))
        try writeSized("home/repo/untracked.bin", bytes: 150_000)
        try writeSized("home/repo/newdir/nested.bin", bytes: 150_000)

        try clone("home/unpushed")
        try writeSized("home/unpushed/unpushed.bin", bytes: 150_000)
        try commit("home/unpushed", "unpushed large file")

        try FileManager.default.createDirectory(at: url("home/local"), withIntermediateDirectories: true)
        try git(url("home/local"), "init", "-q", "-b", "main")
        try writeSized("home/local/local.bin", bytes: 150_000)
        try commit("home/local", "local only")

        var opts = options
        opts.largeMinBytes = 100_000
        let result = try XCTUnwrap(LargeFileScanner(options: opts, support: support).run())
        func find(_ label: String) throws -> Item {
            try XCTUnwrap(result.items.first { $0.label == label }, label)
        }

        XCTAssertEqual(try find("pushed.bin").verdict, .review)
        for name in ["dirty.bin", "untracked.bin", "nested.bin", "unpushed.bin", "local.bin"] {
            XCTAssertEqual(try find(name).verdict, .keep, name)
        }

        var forged = try find("untracked.bin")
        forged.verdict = .review
        forged.reasons = [.largeFile]
        XCTAssertEqual(cleaner().clean([forged]), [.skipped(.changed)])

        // Dirtying a previously clean pushed large file blocks cleanup.
        let pushed = try find("pushed.bin")
        try Data(repeating: 0x66, count: 150_000).write(to: url("home/repo/pushed.bin"))
        XCTAssertEqual(cleaner().clean([pushed]), [.skipped(.changed)])

        // Adding an unpushed commit in the enclosing repo blocks cleanup of a tracked large file.
        try git(url("home/repo"), "checkout", "--", "pushed.bin")
        let freshResult = try XCTUnwrap(LargeFileScanner(options: opts, support: support).run())
        let freshPushed = try XCTUnwrap(freshResult.items.first { $0.label == "pushed.bin" })
        XCTAssertEqual(freshPushed.verdict, .review)
        try write("home/repo/other.txt", "unpushed")
        try commit("home/repo", "ahead of origin")
        XCTAssertEqual(cleaner().clean([freshPushed]), [.skipped(.changed)])
    }

    func testEnclosingSnapshotCachesRepoStateAndRejectsWrongToplevel() throws {
        try clone("home/repo")
        try writeSized("home/repo/pushed.bin", bytes: 120_000)
        try writeSized("home/repo/dirty.bin", bytes: 120_000)
        try commit("home/repo", "add files")
        try git(url("home/repo"), "push", "-q", "origin", "main")
        try Data(repeating: 0x33, count: 120_000).write(to: url("home/repo/dirty.bin"))
        try writeSized("home/repo/untracked.bin", bytes: 120_000)
        try writeSized("home/repo/newdir/nested.bin", bytes: 120_000)

        let gitInspector = try XCTUnwrap(GitInspector.shared)
        let repoPath = Scanner.canonical(url("home/repo").path)
        let snap = gitInspector.enclosingSnapshot(of: repoPath)
        XCTAssertFalse(snap.failed)

        let pushed = snap.subtreeStatus(for: repoPath + "/pushed.bin", in: repoPath)
        XCTAssertTrue(pushed.tracked && pushed.modified == 0 && pushed.untracked == 0 && !pushed.failed)
        let dirty = snap.subtreeStatus(for: repoPath + "/dirty.bin", in: repoPath)
        XCTAssertTrue(dirty.tracked && dirty.modified == 1 && !dirty.failed)
        let untracked = snap.subtreeStatus(for: repoPath + "/untracked.bin", in: repoPath)
        XCTAssertTrue(!untracked.tracked && untracked.untracked == 1 && !untracked.failed)
        let nested = snap.subtreeStatus(for: repoPath + "/newdir/nested.bin", in: repoPath)
        XCTAssertTrue(!nested.tracked && nested.untracked == 1 && !nested.failed)

        try clone("home/decoy")
        try git(url("home/repo"), "config", "core.worktree", url("home/decoy").path)
        XCTAssertTrue(gitInspector.enclosingSnapshot(of: repoPath).failed)
        XCTAssertTrue(gitInspector.inspectSubtree(repoPath + "/pushed.bin", in: repoPath).failed)
    }
}
