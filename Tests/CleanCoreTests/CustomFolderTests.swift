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

    func testRefusesUsersHomeAndPrivateVar() throws {
        for forbidden in ["/Users", "/private/var", url("home").path] {
            XCTAssertThrowsError(try CustomFolderScanner(roots: [forbidden], options: options, support: support).run()) { error in
                guard case CustomFolderError.systemProtected = error else {
                    return XCTFail("Expected systemProtected for \(forbidden), got \(error)")
                }
            }
        }
        let link = url("sym-to-users")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "/Users")
        XCTAssertThrowsError(try CustomFolderScanner(roots: [link.path], options: options, support: support).run()) { error in
            guard case CustomFolderError.systemProtected = error else {
                return XCTFail("Expected systemProtected for symlink to /Users, got \(error)")
            }
        }
    }

    func testPlainParentSubfolderPropagatesDescendantGitStateAndBlocksLateRepoCreation() throws {
        try FileManager.default.createDirectory(at: customRoot.appendingPathComponent("wrapper/empty-dir"), withIntermediateDirectories: true)
        try clone("external/wrapper/dirty-child")
        try write("external/wrapper/dirty-child/unsaved.txt", "keep")

        let result = try XCTUnwrap(CustomFolderScanner(roots: [customRoot.path], options: options, support: support).run())
        let wrapper = try XCTUnwrap(result.childrenByDirectory[Scanner.canonical(customRoot.path)]?.first { $0.label == "wrapper" })
        XCTAssertEqual(wrapper.verdict, .keep)
        XCTAssertFalse(wrapper.repositories.isEmpty)
        XCTAssertNil(result.childrenByDirectory[Scanner.canonical(customRoot.appendingPathComponent("wrapper/empty-dir").path)], "Empty subdirectory should not advertise drill-down")

        // Rescue works on wrapper and restores via sibling staging (simulating cross-device external drive).
        let siblingCleaner = cleaner()
        siblingCleaner.forceSiblingStageForRestore = true
        guard case .done(let record) = siblingCleaner.rescue(wrapper, customRoots: [customRoot.path]) else {
            return XCTFail("Expected wrapper rescue to succeed")
        }
        try FileManager.default.removeItem(at: bin)
        try siblingCleaner.restore(record)
        XCTAssertTrue(FileManager.default.fileExists(atPath: wrapper.path + "/dirty-child/unsaved.txt"))
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: customRoot.path)) ?? []
        XCTAssertFalse(leftovers.contains { $0.hasPrefix(".modaclean-restore-") })

        // Newly created dirty repo inside a previously clean folder must be caught by Cleaner.check.
        try write("external/clean-dir/note.txt", "hello")
        let scan2 = try XCTUnwrap(CustomFolderScanner(roots: [customRoot.path], options: options, support: support).run())
        let cleanDir = try XCTUnwrap(scan2.childrenByDirectory[Scanner.canonical(customRoot.path)]?.first { $0.label == "clean-dir" })
        XCTAssertEqual(cleanDir.verdict, .review)
        try clone("external/clean-dir/late-repo")
        try write("external/clean-dir/late-repo/secret.txt", "unsaved")
        XCTAssertEqual(cleaner().clean([cleanDir], source: .customFolder, customRoots: [customRoot.path]), [.skipped(.changed)])
        XCTAssertTrue(FileManager.default.fileExists(atPath: cleanDir.path + "/late-repo/secret.txt"))
    }

    func testParentGitRepoAboveCustomRootProtectsTrackedArtifactsAndDirtySubtrees() throws {
        try clone("external/monorepo")
        try write("external/monorepo/sub/package.json", "{}")
        try write("external/monorepo/sub/.next/tracked.js", "tracked")
        try commit("external/monorepo", "track next output")
        try write("external/monorepo/sub/dirty.txt", "uncommitted")

        let subRoot = customRoot.appendingPathComponent("monorepo/sub")
        var opts = options
        opts.customRoots = [subRoot.path]
        let result = try XCTUnwrap(CustomFolderScanner(roots: [subRoot.path], options: opts, support: support).run())

        let nextArtifact = try XCTUnwrap(result.items.first { $0.label == ".next" })
        XCTAssertEqual(nextArtifact.verdict, .review)
        XCTAssertTrue(nextArtifact.reasons.contains(.tracked))

        // Subdirectory inside a dirty parent repo must be held with `.keep`.
        try write("external/monorepo/sub/nested/a.txt", "committed")
        try commit("external/monorepo", "add nested")
        try write("external/monorepo/sub/nested/a.txt", "modified")
        let result2 = try XCTUnwrap(CustomFolderScanner(roots: [subRoot.path], options: opts, support: support).run())
        let nested = try XCTUnwrap(result2.childrenByDirectory[Scanner.canonical(subRoot.path)]?.first { $0.label == "nested" })
        XCTAssertEqual(nested.verdict, .keep)
        XCTAssertTrue(nested.reasons.contains(.uncommitted(1)))
    }

    func testBlocksPrivateAndOptPrefixesWhilePreservingSandboxRoots() throws {
        let realHome = "/Users/demo"
        let realSupport = "/Users/demo/Library/Application Support/modaClean"
        for forbidden in ["/private", "/private/var", "/private/var/folders", "/private/var/folders/xx/yy/T", "/private/tmp", "/opt", "/opt/homebrew"] {
            XCTAssertTrue(SafetyPolicy.isForbiddenCustomFolder(forbidden, home: realHome, support: realSupport), forbidden)
            XCTAssertTrue(SafetyPolicy.isForbiddenCustomFolder(forbidden, home: home.path, support: support.path), forbidden)
        }

        XCTAssertThrowsError(try CustomFolderScanner(roots: ["/private/var/folders"], options: options, support: support).run()) { error in
            guard case CustomFolderError.systemProtected = error else {
                return XCTFail("Expected systemProtected for /private/var/folders, got \(error)")
            }
        }
        let link = url("sym-to-var-folders")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "/private/var/folders")
        XCTAssertThrowsError(try CustomFolderScanner(roots: [link.path], options: options, support: support).run()) { error in
            guard case CustomFolderError.systemProtected = error else {
                return XCTFail("Expected systemProtected for symlink to /private/var/folders, got \(error)")
            }
        }
        if FileManager.default.fileExists(atPath: "/opt") {
            XCTAssertThrowsError(try CustomFolderScanner(roots: ["/opt"], options: options, support: support).run()) { error in
                guard case CustomFolderError.systemProtected = error else {
                    return XCTFail("Expected systemProtected for /opt, got \(error)")
                }
            }
        }

        try FileManager.default.createDirectory(at: customRoot, withIntermediateDirectories: true)
        XCTAssertFalse(SafetyPolicy.isForbiddenCustomFolder(Scanner.canonical(customRoot.path), home: home.path, support: support.path))

        #if DEBUG
        let sandboxDir = URL(fileURLWithPath: "/private/tmp/modaclean-sandbox-\(UUID().uuidString)")
        let sandboxWork = sandboxDir.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: sandboxWork, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandboxDir) }
        let previous = ProcessInfo.processInfo.environment["MODACLEAN_SANDBOX"]
        setenv("MODACLEAN_SANDBOX", sandboxDir.path, 1)
        defer {
            if let previous { setenv("MODACLEAN_SANDBOX", previous, 1) } else { unsetenv("MODACLEAN_SANDBOX") }
        }
        XCTAssertFalse(SafetyPolicy.isForbiddenCustomFolder(Scanner.canonical(sandboxWork.path), home: realHome, support: realSupport))
        setenv("MODACLEAN_SANDBOX", "/opt", 1)
        XCTAssertTrue(SafetyPolicy.isForbiddenCustomFolder("/opt/homebrew", home: realHome, support: realSupport))
        setenv("MODACLEAN_SANDBOX", "/private", 1)
        XCTAssertTrue(SafetyPolicy.isForbiddenCustomFolder("/private/var/folders", home: realHome, support: realSupport))
        #endif
    }

    func testRegularFileGitProtectionInCustomFolderAndCleaner() throws {
        try clone("external/repo")
        try Data(repeating: 0x11, count: 1_100_000).write(to: customRoot.appendingPathComponent("repo/pushed-folder.bin"))
        try Data(repeating: 0x22, count: 1_100_000).write(to: customRoot.appendingPathComponent("repo/dirty-folder.bin"))
        try Data(repeating: 0x33, count: 2_100_000).write(to: customRoot.appendingPathComponent("repo/dirty-large.bin"))
        try commit("external/repo", "add files")
        try git(url("external/repo"), "push", "-q", "origin", "main")
        try Data(repeating: 0x44, count: 1_100_000).write(to: customRoot.appendingPathComponent("repo/dirty-folder.bin"))
        try Data(repeating: 0x55, count: 2_100_000).write(to: customRoot.appendingPathComponent("repo/dirty-large.bin"))
        try Data(repeating: 0x66, count: 1_100_000).write(to: customRoot.appendingPathComponent("repo/untracked.bin"))

        try clone("external/unpushed")
        try Data(repeating: 0x77, count: 1_100_000).write(to: customRoot.appendingPathComponent("unpushed/unpushed.bin"))
        try commit("external/unpushed", "local commit")

        var opts = options
        opts.customRoots = [customRoot.path]
        opts.largeMinBytes = 2_000_000
        let result = try XCTUnwrap(CustomFolderScanner(roots: [customRoot.path], options: opts, support: support).run())
        let repoChildren = try XCTUnwrap(result.childrenByDirectory[Scanner.canonical(url("external/repo").path)])
        let unpushedChildren = try XCTUnwrap(result.childrenByDirectory[Scanner.canonical(url("external/unpushed").path)])

        let pushedFolder = try XCTUnwrap(repoChildren.first { $0.label == "pushed-folder.bin" })
        let dirtyFolder = try XCTUnwrap(repoChildren.first { $0.label == "dirty-folder.bin" })
        let dirtyLarge = try XCTUnwrap(repoChildren.first { $0.label == "dirty-large.bin" })
        let untracked = try XCTUnwrap(repoChildren.first { $0.label == "untracked.bin" })
        let unpushed = try XCTUnwrap(unpushedChildren.first { $0.label == "unpushed.bin" })

        XCTAssertEqual(pushedFolder.kind, .folderItem)
        XCTAssertEqual(pushedFolder.verdict, .review)
        XCTAssertEqual(dirtyFolder.kind, .folderItem)
        XCTAssertEqual(dirtyFolder.verdict, .keep)
        XCTAssertEqual(dirtyLarge.kind, .largeFile)
        XCTAssertEqual(dirtyLarge.verdict, .keep)
        XCTAssertEqual(untracked.verdict, .keep)
        XCTAssertEqual(unpushed.verdict, .keep)

        // Modifying a previously clean tracked regular file blocks cleanup.
        try Data(repeating: 0x99, count: 1_100_000).write(to: url("external/repo/pushed-folder.bin"))
        XCTAssertEqual(cleaner().clean([pushedFolder], source: .customFolder, customRoots: [customRoot.path]), [.skipped(.changed)])

        // Adding an unpushed commit also blocks cleanup of a tracked regular file.
        try git(url("external/repo"), "checkout", "--", "pushed-folder.bin")
        let fresh = try XCTUnwrap(CustomFolderScanner(roots: [customRoot.path], options: opts, support: support).run())
        let freshPushed = try XCTUnwrap(fresh.childrenByDirectory[Scanner.canonical(url("external/repo").path)]?.first { $0.label == "pushed-folder.bin" })
        try write("external/repo/note.txt", "ahead")
        try commit("external/repo", "unpushed")
        XCTAssertEqual(cleaner().clean([freshPushed], source: .customFolder, customRoots: [customRoot.path]), [.skipped(.changed)])
    }

    func testAlternatesLenderProtectedInCustomFolder() throws {
        try clone("external/wrapper/lender")
        try git(customRoot, "clone", "-q", "--shared", "wrapper/lender", "borrower")

        var opts = options
        opts.customRoots = [customRoot.path]
        let result = try XCTUnwrap(CustomFolderScanner(roots: [customRoot.path], options: opts, support: support).run())
        let lender = try XCTUnwrap(result.items.first { $0.path == Scanner.canonical(url("external/wrapper/lender").path) })
        let wrapper = try XCTUnwrap(result.items.first { $0.path == Scanner.canonical(url("external/wrapper").path) })

        XCTAssertEqual(lender.verdict, .keep)
        XCTAssertTrue(lender.reasons.contains(.lendsObjects))
        XCTAssertEqual(wrapper.verdict, .keep)
        XCTAssertTrue(wrapper.reasons.contains(.lendsObjects))

        XCTAssertEqual(cleaner().clean([lender], source: .customFolder, customRoots: [customRoot.path]), [.skipped(.notAllowed)])
        XCTAssertEqual(cleaner().clean([wrapper], source: .customFolder, customRoots: [customRoot.path]), [.skipped(.notAllowed)])
        XCTAssertEqual(cleaner().rescue(lender, customRoots: [customRoot.path]), .skipped(.cannotRescue([.lendsObjects])))
        XCTAssertEqual(cleaner().rescue(wrapper, customRoots: [customRoot.path]), .skipped(.cannotRescue([.lendsObjects])))
    }

    func testSubmoduleDirtyFileProtectedInCustomFolderAndCleaner() throws {
        try clone("external/parent")
        try git(url("external/parent"), "submodule", "--quiet", "add", url("origin.git").path, "sub")
        try commit("external/parent", "add submodule")
        try git(url("external/parent"), "push", "-q", "origin", "main")
        try Data(repeating: 0xAB, count: 1_100_000).write(to: customRoot.appendingPathComponent("parent/sub/dirty.bin"))

        var opts = options
        opts.customRoots = [customRoot.path]
        opts.largeMinBytes = 2_000_000
        let result = try XCTUnwrap(CustomFolderScanner(roots: [customRoot.path], options: opts, support: support).run())
        let subPath = Scanner.canonical(url("external/parent/sub").path)
        let parentPath = Scanner.canonical(url("external/parent").path)
        let subChildren = try XCTUnwrap(result.childrenByDirectory[subPath])
        let dirtyFile = try XCTUnwrap(subChildren.first { $0.label == "dirty.bin" })
        let subItem = try XCTUnwrap(result.items.first { $0.path == subPath })
        let parentItem = try XCTUnwrap(result.items.first { $0.path == parentPath })

        XCTAssertEqual(dirtyFile.verdict, .keep)
        XCTAssertEqual(subItem.verdict, .keep)
        XCTAssertEqual(parentItem.verdict, .keep)

        var forgedFile = dirtyFile
        forgedFile.verdict = .review
        forgedFile.reasons = [.customFolderEntry]
        var forgedSub = subItem
        forgedSub.verdict = .review
        forgedSub.reasons = [.customFolderEntry]
        XCTAssertEqual(cleaner().clean([forgedFile], source: .customFolder, customRoots: [customRoot.path]), [.skipped(.changed)])
        XCTAssertEqual(cleaner().clean([forgedSub], source: .customFolder, customRoots: [customRoot.path]), [.skipped(.changed)])
        XCTAssertTrue(FileManager.default.fileExists(atPath: dirtyFile.path))
    }

    func testCancelTerminatesInFlightGitDuringCustomFolderScan() throws {
        try FileManager.default.createDirectory(at: customRoot, withIntermediateDirectories: true)
        try clone("external/repo")
        let bulk = url("external/repo/bulk")
        try FileManager.default.createDirectory(at: bulk, withIntermediateDirectories: true)
        for index in 0..<4000 {
            try Data("payload-\(index)\n".utf8).write(to: bulk.appendingPathComponent("\(index).txt"))
        }
        let scanner = CustomFolderScanner(roots: [customRoot.path], options: options, support: support)
        let finished = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var result: CustomFolderScanResult?
        GitTestHooks.beginHold()
        defer { GitTestHooks.endHold() }
        DispatchQueue.global(qos: .userInitiated).async {
            result = try? scanner.run()
            finished.signal()
        }
        XCTAssertTrue(GitTestHooks.waitUntilSpawned(timeout: 3), "custom folder scan never spawned git")
        XCTAssertFalse(childGitPIDs().isEmpty, "git child exited before cancel could observe it")
        let cancelledAt = Date()
        scanner.cancel()
        XCTAssertEqual(finished.wait(timeout: .now() + 1), .success)
        XCTAssertLessThan(Date().timeIntervalSince(cancelledAt), 1.0)
        XCTAssertNil(result)
        let reapDeadline = Date().addingTimeInterval(1)
        while Date() < reapDeadline, !leftoverGitChildren().isEmpty || !zombieChildPIDs().isEmpty {
            Thread.sleep(forTimeInterval: 0.02)
        }
        XCTAssertEqual(leftoverGitChildren(), [])
        XCTAssertEqual(zombieChildPIDs(), [])
    }

    func testInspectSpawnCountPerRepositoryIsSingleDigit() throws {
        try clone("external/repo")
        try write("external/repo/package.json", "{}")
        try write("external/repo/node_modules/pkg/index.js", "x")
        GitSpawnMetrics.reset()
        let git = try XCTUnwrap(GitInspector.shared)
        let inspected = git.inspect(Scanner.canonical(url("external/repo").path), .standalone)
        XCTAssertFalse(inspected.failed)
        let inspectSpawns = GitSpawnMetrics.snapshot
        XCTAssertGreaterThan(inspectSpawns, 0)
        XCTAssertLessThan(inspectSpawns, 10, "inspect spawned \(inspectSpawns) git processes")
        print("PR2 inspect spawn count: \(inspectSpawns)")

        GitSpawnMetrics.reset()
        let result = try XCTUnwrap(CustomFolderScanner(roots: [customRoot.path], options: options, support: support).run())
        XCTAssertNotNil(result.items.first { $0.path.hasSuffix("/repo") })
        let scanSpawns = GitSpawnMetrics.snapshot
        XCTAssertGreaterThan(scanSpawns, 0)
        XCTAssertLessThan(scanSpawns, 10, "custom folder scan spawned \(scanSpawns) git processes for one repo")
        print("PR2 custom folder spawn count for one repo: \(scanSpawns)")
    }

    func testFortySmallRepositoriesCustomFolderScanUnderFiveSeconds() throws {
        // Fixture roots already live under /private/tmp, which Custom Folder allows for sandbox homes.
        let bench = root.appendingPathComponent("pr2-bench")
        try FileManager.default.createDirectory(at: bench, withIntermediateDirectories: true)
        for index in 0..<40 {
            let repo = bench.appendingPathComponent("repo-\(index)")
            try git(root, "clone", "-q", url("origin.git").path, repo.path)
        }

        var opts = options
        opts.customRoots = [bench.path]
        let started = Date()
        let result = try XCTUnwrap(CustomFolderScanner(roots: [bench.path], options: opts, support: support).run())
        let elapsed = Date().timeIntervalSince(started)
        let benchPath = Scanner.canonical(bench.path)
        XCTAssertEqual(result.items.filter { $0.path.hasPrefix(benchPath + "/repo-") && !$0.repositories.isEmpty }.count, 40)
        XCTAssertLessThan(elapsed, 5.0, "40-repo custom folder scan took \(elapsed)s")
        print("PR2 40-repo Custom Folder scan: \(String(format: "%.3f", elapsed))s")
    }

    func testCustomFolderHostileRepositoryNeverRunsPrograms() throws {
        let marker = url("executed-custom").path
        let script = url("evil-custom.sh")
        try Data("#!/bin/sh\ntouch '\(marker)'\ncat\n".utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        try clone("external/hostile")
        try write("external/hostile/.git/info/attributes", "* filter=evil\n")
        try git(url("external/hostile"), "config", "filter.evil.clean", script.path)
        try git(url("external/hostile"), "config", "core.fsmonitor", script.path)
        try write("external/hostile/a.txt", "two\n")

        let result = try XCTUnwrap(CustomFolderScanner(roots: [customRoot.path], options: options, support: support).run())
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker), "custom folder scan executed repository programs")
        let hostile = try XCTUnwrap(result.items.first { $0.path.hasSuffix("/hostile") })
        XCTAssertEqual(hostile.verdict, .keep)
    }

    func testCustomFolderLockedWorktreeAndLinkedDetection() throws {
        try clone("external/project")
        try git(url("external/project"), "worktree", "add", "-q", "--lock", "-b", "side", url("external/side").path)
        let result = try XCTUnwrap(CustomFolderScanner(roots: [customRoot.path], options: options, support: support).run())
        let side = try XCTUnwrap(result.items.first { $0.path == Scanner.canonical(url("external/side").path) })
        XCTAssertEqual(side.kind, .worktree)
        XCTAssertTrue(side.reasons.contains(.locked) || side.verdict == .review || side.verdict == .keep)
        let project = try XCTUnwrap(result.items.first { $0.path == Scanner.canonical(url("external/project").path) })
        XCTAssertTrue(project.repositories.contains { $0.worktrees >= 1 } || project.verdict == .keep)
    }
}
