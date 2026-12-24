@testable import CleanCore
import Foundation
import XCTest

final class CustomFolderTests: Fixture {
    private var bin: URL { root.appendingPathComponent("bin") }
    private var support: URL { root.appendingPathComponent("support") }
    private var customRoot: URL { root.appendingPathComponent("external") }

    private func cleaner(trash: (@Sendable (URL) throws -> URL)? = nil) -> Cleaner {
        var opts = options
        opts.customRoots = [customRoot.path]
        let bin = bin
        return Cleaner(options: opts, support: support, trash: trash ?? { url in
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            let target = bin.appendingPathComponent(url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: target)
            return target
        })
    }

    func testRefusesSystemRootsAndSymlinksToSystemRoots() throws {
        for forbidden in ["/", "/System", "/Library", "/Applications", url("home/Library").path, url("home/.Trash").path] {
            if !FileManager.default.fileExists(atPath: forbidden) {
                try? FileManager.default.createDirectory(atPath: forbidden, withIntermediateDirectories: true)
            }
            XCTAssertThrowsError(try CustomFolderScanner(roots: [forbidden], options: options, support: support).run()) { error in
                guard case CustomFolderError.systemProtected = error else {
                    return XCTFail("Expected systemProtected for \(forbidden), got \(error)")
                }
            }
        }

        let link = url("sym-to-system")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "/System")
        XCTAssertThrowsError(try CustomFolderScanner(roots: [link.path], options: options, support: support).run()) { error in
            guard case CustomFolderError.systemProtected = error else {
                return XCTFail("Expected systemProtected for symlink to /System, got \(error)")
            }
        }
    }

    func testDetectsReposArtifactsAndSpaceUsageWithRescueAndTrashRestore() throws {
        try FileManager.default.createDirectory(at: customRoot, withIntermediateDirectories: true)
        // 1. Unsaved Git repo with node_modules inside custom folder.
        try clone("external/dirty-repo")
        try write("external/dirty-repo/package.json", "{}")
        try write("external/dirty-repo/node_modules/pkg/index.js", String(repeating: "x", count: 50_000))
        try write("external/dirty-repo/untracked.txt", "precious work")

        // 2. Large media folder inside custom folder.
        let bigFile = customRoot.appendingPathComponent("videos/clip.mp4")
        try FileManager.default.createDirectory(at: bigFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0xAA, count: 180_000).write(to: bigFile)

        var opts = options
        opts.largeMinBytes = 100_000
        let result = try XCTUnwrap(CustomFolderScanner(roots: [customRoot.path], options: opts, support: support).run())

        let dirtyRepo = try XCTUnwrap(result.items.first { $0.path.hasSuffix("/dirty-repo") })
        XCTAssertEqual(dirtyRepo.verdict, .keep)
        XCTAssertFalse(dirtyRepo.repositories.isEmpty)

        let artifact = try XCTUnwrap(result.items.first { $0.path.hasSuffix("/dirty-repo/node_modules") })
        XCTAssertEqual(artifact.kind, .artifact)
        XCTAssertEqual(artifact.verdict, .safe)

        let videosDir = try XCTUnwrap(result.childrenByDirectory[Scanner.canonical(customRoot.path)]?.first { $0.label == "videos" })
        XCTAssertEqual(videosDir.verdict, .review)
        XCTAssertTrue(result.childrenByDirectory[videosDir.path]?.contains { $0.label == "clip.mp4" } == true)

        // Rescue the dirty Git repo and restore after Trash is emptied.
        guard case .done(let rescueRecord) = cleaner().rescue(dirtyRepo, customRoots: [customRoot.path]) else {
            return XCTFail("Rescue failed for dirty repo inside custom folder")
        }
        XCTAssertEqual(rescueRecord.source, .customFolder)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dirtyRepo.path))

        try FileManager.default.removeItem(at: bin)
        try cleaner().restore(rescueRecord)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dirtyRepo.path + "/untracked.txt"))

        // Plain custom folder item moves to Trash and restores cleanly.
        guard case .done(let trashRecord)? = cleaner().clean([videosDir], source: .customFolder, customRoots: [customRoot.path]).first else {
            return XCTFail("Cleaning custom folder entry failed")
        }
        XCTAssertEqual(trashRecord.method, .trashed)
        XCTAssertEqual(trashRecord.source, .customFolder)
        XCTAssertFalse(FileManager.default.fileExists(atPath: videosDir.path))
        try cleaner().restore(trashRecord)
        XCTAssertTrue(FileManager.default.fileExists(atPath: bigFile.path))
    }

    func testNoTrashErrorNeverDeletesCustomFolderItem() throws {
        let dir = customRoot.appendingPathComponent("docs")
        let file = dir.appendingPathComponent("important.txt")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("keep me".utf8).write(to: file)

        let result = try XCTUnwrap(CustomFolderScanner(roots: [customRoot.path], options: options, support: support).run())
        let docsItem = try XCTUnwrap(result.items.first { $0.label == "docs" })

        let noTrashCleaner = cleaner { _ in throw CleanFailure(message: "noTrash") }
        XCTAssertEqual(noTrashCleaner.clean([docsItem], source: .customFolder, customRoots: [customRoot.path]), [.failed("noTrash")])
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }
}
