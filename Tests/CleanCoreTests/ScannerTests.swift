@testable import CleanCore
import Foundation
import XCTest

final class ScannerTests: Fixture {
    // MARK: - 可以清理

    func testPushedCloneIsSafe() throws {
        try clone("tmp/job/repo")
        XCTAssertEqual(try verdict("tmp/job"), .safe)
        XCTAssertEqual(try item("tmp/job").reasons, [.everythingPushed])
    }

    func testRebasedAndSquashedCommitsCountAsMerged() throws {
        try clone("tmp/job/repo")
        try git(url("tmp/job/repo"), "checkout", "-qb", "feature")
        try write("tmp/job/repo/b.txt", "b\n")
        try commit("tmp/job/repo", "b")
        try write("tmp/job/repo/c.txt", "c\n")
        try commit("tmp/job/repo", "c")
        XCTAssertEqual(try verdict("tmp/job"), .keep)

        // 主分支先有别的提交，再把两个提交压成一个合入。
        try write("seed/other.txt", "other\n")
        try commit("seed", "other")
        try write("seed/b.txt", "b\n")
        try write("seed/c.txt", "c\n")
        try commit("seed", "squash")
        try git(url("seed"), "push", "-q", "origin", "main")
        try git(url("tmp/job/repo"), "fetch", "-q")
        try age(url("tmp/job"))
        XCTAssertEqual(try item("tmp/job").reasons, [.merged(2)])
        XCTAssertEqual(try verdict("tmp/job"), .safe)
    }

    func testCleanWorktreeKeepsBranchesInOriginalRepository() throws {
        try clone("home/project")
        try git(url("home/project"), "worktree", "add", "-q", "-b", "side", url("home/trees/side").path)
        try write("home/trees/side/b.txt", "b\n")
        try commit("home/trees/side", "only local")
        let item = try item("home/trees/side")
        XCTAssertEqual(item.kind, .worktree)
        XCTAssertEqual(item.verdict, .safe)
        XCTAssertNil(try scan().items.first { $0.path == url("home/project").path }, "正式项目不能出现在清理列表里")
    }

    // MARK: - 必须保留

    func testUnsavedWorkIsNeverSafe() throws {
        for (name, change) in [
            ("modified", { try self.write("tmp/modified/repo/a.txt", "changed\n") }),
            ("untracked", { try self.write("tmp/untracked/repo/new.txt", "new\n") }),
            ("commit", { try self.write("tmp/commit/repo/a.txt", "x\n"); try self.commit("tmp/commit/repo", "local") }),
            ("stash", { try self.write("tmp/stash/repo/a.txt", "x\n"); try self.git(self.url("tmp/stash/repo"), "stash", "-q") }),
            ("branch", {
                let repo = self.url("tmp/branch/repo")
                try self.git(repo, "checkout", "-qb", "other")
                try self.write("tmp/branch/repo/a.txt", "x\n")
                try self.commit("tmp/branch/repo", "local")
                try self.git(repo, "checkout", "-q", "main")
            }),
            ("tag", {
                let repo = self.url("tmp/tag/repo")
                try self.git(repo, "checkout", "-q", "--detach")
                try self.write("tmp/tag/repo/a.txt", "x\n")
                try self.commit("tmp/tag/repo", "local")
                try self.git(repo, "tag", "v1")
                try self.git(repo, "checkout", "-q", "main")
            }),
        ] as [(String, () throws -> Void)] {
            try clone("tmp/\(name)/repo")
            try change()
            XCTAssertEqual(try verdict("tmp/\(name)"), .keep, name)
        }
    }

    func testDetachedWorktreeCommitIsKept() throws {
        try clone("home/project")
        try git(url("home/project"), "worktree", "add", "-q", "--detach", url("home/trees/loose").path)
        try write("home/trees/loose/b.txt", "b\n")
        try commit("home/trees/loose", "unreachable")
        XCTAssertEqual(try item("home/trees/loose").reasons.first, .localCommits(1))
    }

    func testRepositoryWithoutRemoteOrWithMissingOriginIsKept() throws {
        try git(temporary, "init", "-q", "-b", "main", "solo")
        try write("tmp/solo/a.txt", "a\n")
        try commit("tmp/solo", "a")
        XCTAssertEqual(try verdict("tmp/solo"), .keep)

        try git(root, "clone", "-q", "--bare", "origin.git", "gone.git")
        try git(root, "clone", "-q", "gone.git", "tmp/orphan")
        try FileManager.default.removeItem(at: url("gone.git"))
        XCTAssertEqual(try item("tmp/orphan").reasons.first, .originMissing(url("gone.git").path))
    }

    func testCloneOwningWorktreesIsKept() throws {
        try clone("tmp/job/repo")
        try git(url("tmp/job/repo"), "worktree", "add", "-q", "-b", "side", url("home/side").path)
        XCTAssertTrue(try item("tmp/job").reasons.contains(.hasWorktrees(1)))
    }

    func testBrokenRepositoryIsNotSafe() throws {
        try clone("tmp/job/repo")
        try FileManager.default.removeItem(at: url("tmp/job/repo/.git/HEAD"))
        XCTAssertEqual(try verdict("tmp/job"), .keep)
    }

    func testStatesGitDoesNotShowByDefaultAreKept() throws {
        func make(_ name: String, _ change: (URL) throws -> Void) throws {
            try clone("tmp/\(name)/repo")
            try change(url("tmp/\(name)/repo"))
            try age(url("tmp/\(name)"))
        }
        try make("skip") { try self.git($0, "update-index", "--skip-worktree", "a.txt"); try self.write("tmp/skip/repo/a.txt", "x\n") }
        try make("assume") { try self.git($0, "update-index", "--assume-unchanged", "a.txt"); try self.write("tmp/assume/repo/a.txt", "x\n") }
        try make("orphan") {
            try self.git($0, "checkout", "-qb", "work")
            try self.write("tmp/orphan/repo/b.txt", "b\n")
            try self.commit("tmp/orphan/repo", "local")
            try self.git($0, "checkout", "-q", "--orphan", "empty")
            try self.git($0, "rm", "-rfq", ".")
        }
        try make("elsewhere") {
            try self.write("tmp/elsewhere/repo/a.txt", "x\n")
            try self.git(self.root, "clone", "-q", "origin.git", "decoy")
            try self.git($0, "config", "core.worktree", self.url("decoy").path)
        }
        try git(root, "clone", "-q", "origin.git", "outside")
        try write("outside/a.txt", "x\n")
        try FileManager.default.createDirectory(at: url("tmp/symlink/repo"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: url("tmp/symlink/repo/.git"), withDestinationURL: url("outside/.git"))
        try write("tmp/symlink/repo/a.txt", "只在这里\n")
        try git(root, "clone", "-q", "--bare", "origin.git", "tmp/bare/repo.git")
        try make("refs") {
            try self.git($0, "checkout", "-q", "--detach")
            try self.write("tmp/refs/repo/b.txt", "b\n")
            try self.commit("tmp/refs/repo", "kept by another tool")
            try self.git($0, "update-ref", "refs/jj/keep/1", "HEAD")
            try self.git($0, "checkout", "-q", "main")
        }
        try make("submodule") {
            try self.git($0, "submodule", "--quiet", "add", self.url("origin.git").path, "deep/sub")
            try self.write("tmp/submodule/repo/deep/sub/b.txt", "b\n")
            try self.commit("tmp/submodule/repo/deep/sub", "only here")
            try self.git($0, "submodule", "--quiet", "deinit", "-f", "--all")
            try self.git($0, "reset", "-q", "--hard")
        }
        // 子模块换过一个，原来那个的本地提交只剩在 .git/modules 里。
        try make("swapped") {
            let origin = self.url("origin.git").path
            try self.git($0, "submodule", "--quiet", "add", "--name", "one", origin, "sub")
            try self.write("tmp/swapped/repo/sub/b.txt", "b\n")
            try self.commit("tmp/swapped/repo/sub", "only here")
            try self.git($0, "rm", "-rqf", "sub")
            try self.git($0, "submodule", "--quiet", "add", "--name", "two", origin, "sub")
            try self.git($0, "reset", "-q", "--hard")
        }
        let result = try scan()
        XCTAssertTrue(result.items.first { $0.path == url("tmp/swapped").path }?.reasons.contains(.localCommits(1)) == true)
        for name in ["skip", "assume", "orphan", "elsewhere", "symlink", "bare", "refs", "submodule"] {
            XCTAssertEqual(result.items.first { $0.path == url("tmp/\(name)").path }?.verdict, .keep, name)
        }
    }

    func testEditedMergeIsNotTakenAsMerged() throws {
        try clone("tmp/job/repo")
        let repo = url("tmp/job/repo")
        try git(repo, "checkout", "-qb", "feature")
        try write("tmp/job/repo/b.txt", "b\n")
        try commit("tmp/job/repo", "b")
        try write("seed/b.txt", "b\n")
        try commit("seed", "same change")
        try write("seed/c.txt", "c\n")
        try commit("seed", "other")
        try git(url("seed"), "push", "-q", "origin", "main")
        try git(repo, "fetch", "-q")
        try git(repo, "merge", "-q", "--no-commit", "--no-ff", "origin/main")
        try write("tmp/job/repo/only-here.txt", "合并时手工加的\n")
        try commit("tmp/job/repo", "merge")
        try age(url("tmp/job"))
        XCTAssertEqual(try verdict("tmp/job"), .keep)
    }

    func testRepositoriesSharingObjectsAreHeld() throws {
        try clone("tmp/lender/repo")
        try git(root, "clone", "-q", "--shared", "tmp/lender/repo", "home/borrower")
        let lender = try item("tmp/lender")
        XCTAssertEqual(lender.reasons.first, .lendsObjects)
        XCTAssertEqual(lender.verdict, .keep)
        XCTAssertEqual(Cleaner(options: options, support: url("support")).rescue(lender), .skipped(.cannotRescue([.lendsObjects])))

        try clone("home/project")
        try git(root, "clone", "-q", "--shared", "home/project", "tmp/taker")
        try write("tmp/taker/new.txt", "new")
        XCTAssertEqual(Cleaner(options: options, support: url("support")).rescue(try item("tmp/taker")), .skipped(.cannotRescue([.borrowsObjects])))
    }

    func testTrackedOutputIsFoundAfterCaseOnlyRename() throws {
        try clone("home/project")
        try write("home/project/App/package.json", "{}")
        try write("home/project/App/.next/out.js", "x")
        try commit("home/project", "tracked")
        try FileManager.default.moveItem(at: url("home/project/App"), to: url("home/project/tmp-rename"))
        try FileManager.default.moveItem(at: url("home/project/tmp-rename"), to: url("home/project/app"))
        XCTAssertEqual(try verdict("home/project/app/.next"), .review)
    }

    func testLockedWorktreeNeedsReview() throws {
        try clone("home/project")
        try git(url("home/project"), "worktree", "add", "-q", "--lock", "-b", "side", url("home/trees/side").path)
        try age(url("home/trees/side"))
        XCTAssertEqual(try item("home/trees/side").reasons, [.locked])
    }

    /// 扫描来路不明的仓库时，绝不能执行它配置里的命令。
    func testHostileRepositoryNeverRunsPrograms() throws {
        let marker = url("executed").path
        let script = url("evil.sh")
        try Data("#!/bin/sh\ntouch '\(marker)'\ncat\n".utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let attacks: [(String, [[String]])] = [
            ("filter", [["filter.evil.clean", script.path]]),
            ("process", [["filter.evil.process", script.path]]),
            ("tab", [["filter.x\ty.clean", script.path], ["filter.evil.clean", script.path]]),
            ("onlytab", [["filter.x\ty.clean", script.path]]),
            ("monitor", [["core.fsmonitor", script.path]]),
            ("signature", [["log.showSignature", "true"], ["gpg.program", script.path]]),
            ("external", [["diff.external", script.path], ["diff.evil.textconv", script.path], ["diff.evil.command", script.path]]),
        ]
        for (name, settings) in attacks {
            try clone("tmp/\(name)/repo")
            let repo = url("tmp/\(name)/repo")
            // 有本地提交才会走到补丁比对。
            try write("tmp/\(name)/repo/b.txt", "b\n")
            try commit("tmp/\(name)/repo", "local")
            try write("tmp/\(name)/repo/.git/info/attributes", name == "onlytab" ? "* \"filter=x\ty\"\n" : "* filter=evil diff=evil\n")
            for setting in settings { try git(repo, "config", setting[0], setting[1]) }
            try write("tmp/\(name)/repo/a.txt", "two\n")
        }
        // 通过引用的文件藏配置。
        try clone("tmp/include/repo")
        try write("tmp/include/repo/.git/info/attributes", "* filter=evil\n")
        try write("tmp/include/repo/.git/extra", "[filter \"evil\"]\n\tclean = \(script.path)\n")
        try git(url("tmp/include/repo"), "config", "include.path", "extra")
        try write("tmp/include/repo/a.txt", "two\n")

        let result = try scan()
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker), "扫描执行了仓库里的命令")
        for name in attacks.map(\.0) + ["include"] {
            XCTAssertEqual(result.items.first { $0.path == url("tmp/\(name)").path }?.verdict, .keep, name)
        }
    }

    func testSubmoduleIsCheckedOnItsOwnWithoutRunningItsPrograms() throws {
        let marker = url("executed").path
        try clone("tmp/job/repo")
        try git(url("tmp/job/repo"), "submodule", "--quiet", "add", url("origin.git").path, "sub")
        try commit("tmp/job/repo", "submodule")
        try git(url("tmp/job/repo"), "push", "-q", "origin", "main")
        try age(url("tmp/job"))
        XCTAssertEqual(try verdict("tmp/job"), .safe)

        try write("tmp/job/repo/sub/a.txt", "two\n")
        XCTAssertEqual(try item("tmp/job").reasons, [.uncommitted(1)])

        try write("tmp/job/repo/.git/modules/sub/info/attributes", "* filter=evil\n")
        try git(url("tmp/job/repo/sub"), "config", "filter.evil.clean", "touch '\(marker)'; cat")
        XCTAssertEqual(try verdict("tmp/job"), .keep)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker))
    }

    // MARK: - 需要确认

    func testSecretsAndLooseFilesNeedReview() throws {
        try clone("tmp/secret/repo")
        try write("tmp/secret/repo/.env", "KEY=1\n")
        XCTAssertEqual(try item("tmp/secret").reasons, [.ignoredFiles([".env"])])

        try clone("tmp/loose/repo")
        try write("tmp/loose/notes.md", "没有仓库管它\n")
        XCTAssertEqual(try item("tmp/loose").reasons, [.looseFiles(1)])

        try write("tmp/plain/film.mov", "video")
        XCTAssertEqual(try item("tmp/plain").reasons, [.notGit])
    }

    func testMainFileTypeHintsWhatTheFolderIs() throws {
        try write("tmp/film/a.MOV", String(repeating: "x", count: 3_000_000))
        try write("tmp/film/b.txt", String(repeating: "x", count: 1_100_000))
        XCTAssertEqual(try item("tmp/film").mainType, "mov")
    }

    func testFreshFoldersNeedReview() throws {
        try clone("tmp/job/repo", old: false)
        XCTAssertEqual(try item("tmp/job").reasons, [.recentlyChanged])
    }

    func testOpenFolderIsInUse() throws {
        try clone("tmp/job/repo")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        process.currentDirectoryURL = url("tmp/job/repo")
        try process.run()
        defer { process.terminate() }
        XCTAssertEqual(try item("tmp/job").reasons.first, .usedBy("sleep"))
        XCTAssertEqual(try verdict("tmp/job"), .inUse)
    }

    func testDependenciesOfProjectInUseAreHeldBack() throws {
        try clone("home/project")
        try write("home/project/package.json", "{}")
        try write("home/project/node_modules/x.js", "x")
        XCTAssertEqual(try verdict("home/project/node_modules"), .safe)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        process.currentDirectoryURL = url("home/project")
        try process.run()
        defer { process.terminate() }
        XCTAssertEqual(try verdict("home/project/node_modules"), .inUse)
    }

    func testProcessNamingIgnoresNestedAppToolchainBinaries() {
        XCTAssertEqual(Activity.processName(executable: "/bin/sleep"), "sleep")
        XCTAssertEqual(Activity.processName(executable: "/Applications/Xcode-27.2.app/Contents/MacOS/Xcode"), "Xcode-27.2")
        XCTAssertEqual(
            Activity.processName(executable: "/Applications/Xcode-27.2.app/Contents/Developer/usr/bin/git"),
            "git"
        )
        XCTAssertEqual(
            Activity.processName(executable: "/Applications/Xcode-27.2.app/Contents/Developer/usr/libexec/git-core/git"),
            "git"
        )
        XCTAssertNil(Activity.runningAppBundle(executable: "/Applications/Xcode-27.2.app/Contents/Developer/usr/bin/git"))
        XCTAssertEqual(Activity.runningAppBundle(executable: "/Applications/Xcode-27.2.app/Contents/MacOS/Xcode"), "Xcode-27.2.app")
        XCTAssertTrue(Activity.ignoresOccupancy(executable: "/Applications/Xcode-27.2.app/Contents/Developer/usr/bin/git"))
        XCTAssertTrue(Activity.ignoresOccupancy(executable: "/opt/homebrew/opt/git/libexec/git-core/git"))
        XCTAssertTrue(Activity.ignoresOccupancy(executable: "/usr/bin/time"))
        XCTAssertFalse(Activity.ignoresOccupancy(executable: "/bin/sleep"))
        XCTAssertFalse(Activity.ignoresOccupancy(executable: "/Applications/Xcode-27.2.app/Contents/Developer/usr/bin/python3"))
    }

    func testFsmonitorDaemonDoesNotMarkRepositoryInUse() throws {
        try clone("tmp/job/repo")
        let git = try XCTUnwrap(GitInspector.shared).executable
        let daemon = try startFsmonitorDaemon(git: git, repo: url("tmp/job/repo"))
        defer { daemon.terminate(); daemon.waitUntilExit() }
        XCTAssertNotEqual(try verdict("tmp/job"), .inUse)
        XCTAssertFalse(try item("tmp/job").reasons.contains { if case .usedBy = $0 { return true }; return false })
    }

    func testNestedXcodeGitFsmonitorDoesNotMarkRepositoryInUse() throws {
        try clone("tmp/job/repo")
        let git = try XCTUnwrap(nestedXcodeTool("git"), "Xcode git is required for nested toolchain occupancy")
        XCTAssertTrue(git.contains(".app/"), git)
        let daemon = try startFsmonitorDaemon(git: git, repo: url("tmp/job/repo"))
        defer { daemon.terminate(); daemon.waitUntilExit() }
        let item = try item("tmp/job")
        XCTAssertNotEqual(item.verdict, .inUse)
        XCTAssertFalse(item.reasons.contains { reason in
            if case .usedBy(let name) = reason { return name.lowercased().contains("xcode") || name == "git" }
            return false
        })
    }

    func testNestedXcodePythonStillMarksFolderInUse() throws {
        try clone("tmp/job/repo")
        let python = try XCTUnwrap(nestedXcodeTool("python3"), "Xcode python3 is required")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: python)
        process.arguments = ["-c", "import time; time.sleep(30)"]
        process.currentDirectoryURL = url("tmp/job/repo")
        try process.run()
        defer { process.terminate(); process.waitUntilExit() }
        let scanned = try item("tmp/job")
        guard case .usedBy(let name) = scanned.reasons.first else {
            return XCTFail("expected nested python to mark the folder in use, got \(scanned.reasons)")
        }
        XCTAssertFalse(name.lowercased().contains("xcode"), name)
        XCTAssertEqual(scanned.verdict, .inUse)
    }

    func testTimeWrapperDoesNotMarkBuildDirectoryInUse() throws {
        try write("home/project/Package.swift", "// swift-tools-version: 6.0\n")
        try write("home/project/.build/debug.o", String(repeating: "x", count: 4096))
        try age(url("home/project/.build"))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/time")
        process.arguments = ["sleep", "30"]
        process.currentDirectoryURL = url("home/project/.build")
        try process.run()
        defer { process.terminate(); process.waitUntilExit() }
        let reasons = try item("home/project/.build").reasons
        XCTAssertFalse(reasons.contains(.usedBy("time")), "\(reasons)")
    }

    func testCancelTerminatesInFlightGitDuringScan() throws {
        try clone("tmp/job/repo")
        let bulk = url("tmp/job/repo/bulk")
        try FileManager.default.createDirectory(at: bulk, withIntermediateDirectories: true)
        for index in 0..<4000 {
            try Data("payload-\(index)\n".utf8).write(to: bulk.appendingPathComponent("\(index).txt"))
        }
        try age(url("tmp/job"))
        let scanner = Scanner(options: options)
        let finished = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var result: ScanResult?
        GitTestHooks.beginHold()
        defer { GitTestHooks.endHold() }
        DispatchQueue.global(qos: .userInitiated).async {
            result = scanner.run()
            finished.signal()
        }
        XCTAssertTrue(GitTestHooks.waitUntilSpawned(timeout: 3), "scan never spawned git")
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

    // MARK: - 产物

    func testArtifactsNeedProjectFileAndMustNotBeTracked() throws {
        try write("home/app/package.json", "{}")
        try write("home/app/node_modules/x/index.js", "x")
        try write("home/data/node_modules/x/index.js", "x")
        try write("home/app/target/keep.txt", "不是 Rust 项目")
        try clone("home/project")
        try write("home/project/package.json", "{}")
        try write("home/project/.next/tracked.js", "x")
        try commit("home/project", "tracked output")
        let result = try scan()
        func find(_ path: String) -> Item? { result.items.first { $0.path == url(path).path } }
        XCTAssertEqual(find("home/app/node_modules")?.verdict, .safe)
        XCTAssertNil(find("home/data/node_modules"))
        XCTAssertNil(find("home/app/target"))
        XCTAssertEqual(find("home/project/.next")?.verdict, .review)
    }

    func testArtifactInsideDirtyWorktreeIsOfferedSeparately() throws {
        try clone("home/project")
        try git(url("home/project"), "worktree", "add", "-q", "-b", "side", url("home/trees/side").path)
        try write("home/trees/side/package.json", "{}")
        try write("home/trees/side/node_modules/x.js", String(repeating: "x", count: 9000))
        let result = try scan()
        let tree = try XCTUnwrap(result.items.first { $0.path == url("home/trees/side").path })
        let modules = try XCTUnwrap(result.items.first { $0.path == url("home/trees/side/node_modules").path })
        XCTAssertEqual(tree.verdict, .keep)
        XCTAssertEqual(modules.verdict, .safe)
        XCTAssertEqual(modules.parent, tree.id)
        XCTAssertEqual(result.reclaimable([tree.id]), tree.freed + modules.freed)
        XCTAssertEqual(result.reclaimable([tree.id, modules.id]), tree.freed + modules.freed, "不能重复计算")
    }

    // MARK: - 真实可释放量

    func testClonesAndHardLinksOnlyCountWhenAllCopiesGo() throws {
        let data = Data((0..<2_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        for name in ["one", "two", "link"] { try FileManager.default.createDirectory(at: url("tmp/\(name)"), withIntermediateDirectories: true) }
        try data.write(to: url("tmp/one/big"))
        XCTAssertEqual(clonefile(url("tmp/one/big").path, url("tmp/two/big").path, 0), 0)
        try data.write(to: url("tmp/link/a"))
        try FileManager.default.linkItem(at: url("tmp/link/a"), to: url("seed/outside"))

        var result = try scan()
        func id(_ name: String) -> Int { result.items.first { $0.path == url("tmp/\(name)").path }!.id }
        XCTAssertGreaterThan(result.items.first { $0.id == id("one") }!.size, 1_900_000)
        XCTAssertEqual(result.reclaimable([id("one")]), 0)
        XCTAssertGreaterThan(result.reclaimable([id("one"), id("two")]), 1_900_000)
        XCTAssertLessThan(result.reclaimable([id("one"), id("two")]), 2_100_000)
        XCTAssertEqual(result.reclaimable([id("link")]), 0, "另一处硬链接还在，删了不会释放")

        try FileManager.default.removeItem(at: url("seed/outside"))
        result = try scan()
        XCTAssertGreaterThan(result.reclaimable([id("link")]), 1_900_000)
    }

    // MARK: - 只读与隐私

    func testScanChangesNothing() throws {
        try clone("tmp/job/repo")
        try write("tmp/job/repo/a.txt", "changed\n")
        let before = try fingerprint()
        _ = try scan()
        XCTAssertEqual(try fingerprint(), before)
    }

    func testRemoteNeverShowsCredentials() {
        XCTAssertEqual(GitInspector.displayRemote("https://user:ghp_secret@github.com/a/b.git"), "github.com/a/b")
        XCTAssertEqual(GitInspector.displayRemote("git@github.com:a/b.git"), "github.com/a/b")
        XCTAssertEqual(GitInspector.displayRemote("https://host/a/b?token=secret"), "host/a/b")
        XCTAssertEqual(GitInspector.displayRemote("/Users/x/project/."), "project")
    }

    func testProtectedFoldersAreSkippedByDefault() throws {
        try write("home/Documents/app/package.json", "{}")
        try write("home/Documents/app/node_modules/x.js", "x")
        XCTAssertTrue(try scan().items.isEmpty)
        XCTAssertEqual(try scan().skippedFolders.count, 3)
        XCTAssertEqual(try scan(protected: true).items.count, 1)
    }

    func testSessionFolderIsReadFromHeadOnly() {
        XCTAssertEqual(AgentSessions.workingDirectory(Data(#"{"type":"x","cwd":"/tmp/a \"b\"","more":1}"#.utf8)), nil)
        XCTAssertEqual(AgentSessions.workingDirectory(Data(#"{"type":"x","cwd":"/tmp/中文","more":1}"#.utf8)), "/tmp/中文")
    }

    func testXcodeAndLocalAIBigHittersAreReviewSplitAndKeepAuthUntouched() throws {
        // Xcode big hitters (all 8 locations)
        try write("home/Library/Developer/Xcode/Archives/2026-12-01/MyApp.xcarchive/Info.plist", "plist")
        try write("home/Library/Developer/Xcode/Archives/2026-12-01/.DS_Store", "ds")
        try write("home/Library/Developer/Xcode/Archives/Direct.xcarchive/Info.plist", "plist")
        try write("home/Library/Developer/Xcode/iOS DeviceSupport/18.2/Symbols/sym", "sym")
        try write("home/Library/Developer/Xcode/watchOS DeviceSupport/11.2/Symbols/sym", "sym")
        try write("home/Library/Developer/Xcode/visionOS DeviceSupport/2.2/Symbols/sym", "sym")
        try write("home/Library/Developer/Xcode/tvOS DeviceSupport/18.2/Symbols/sym", "sym")
        try write("home/Library/Developer/Xcode/UserData/Previews/cache.bin", "preview")
        try write("home/Library/Developer/Xcode/UserData/CodeSnippets/mine.codesnippet", "keep")
        try write("home/Library/CoreSimulator/not-this", "ignore")
        try write("home/Library/Developer/CoreSimulator/Caches/sim.bin", "sim")
        try write("home/Library/Developer/XCTestDevices/dev/data", "test")

        // Hugging Face Hub + auth files (must stay untouched)
        try write("home/.cache/huggingface/token", "hf_secret")
        try write("home/.cache/huggingface/stored_tokens", "hf_secret2")
        try write("home/.cache/huggingface/hub/.locks/models--meta-llama--Llama-3.1-8B-Instruct/lock", "l")
        try write("home/.cache/huggingface/hub/datasets--org--ds/data", "ds")
        try write("home/.cache/huggingface/hub/models--meta-llama--Llama-3.1-8B-Instruct/blobs/w", "weights")
        try write("home/.cache/huggingface/hub/models--gpt2/blobs/w", "weights")

        // LM Studio (both roots, 2-level publisher/model + 1-level dir + standalone .gguf + protected config/chats)
        try write("home/.lmstudio/models/lmstudio-community/Qwen2.5-7B-GGUF/model.gguf", "qwen")
        try write("home/.lmstudio/models/lmstudio-community/.DS_Store", "ds")
        try write("home/.lmstudio/models/standalone.gguf", "gguf")
        try write("home/.lmstudio/conversations/chat.json", "chat")
        try write("home/.lmstudio/settings.json", "{}")
        try write("home/.cache/lm-studio/models/flat-model/weights.gguf", "flat")

        // Ollama (aggregated ~/.ollama/models with shared blobs + protected keys/history/config)
        try write("home/.ollama/models/manifests/registry.ollama.ai/library/llama3/latest", "m1")
        try write("home/.ollama/models/manifests/registry.ollama.ai/library/codellama/latest", "m2")
        try write("home/.ollama/models/blobs/sha256-shared", "blob")
        try write("home/.ollama/id_ed25519", "key")
        try write("home/.ollama/history", "hist")
        try write("home/.ollama/config.json", "{}")

        // PyTorch Hub & dev package caches
        try write("home/.cache/torch/hub/checkpoints/resnet.pt", "pt")
        try write("home/.cargo/git/checkouts/crate/lib.rs", "rs")
        try write("home/.cargo/credentials.toml", "token")
        try write("home/Library/Caches/pip/http/wheel", "whl")
        try write("home/Library/Caches/pypoetry/cache/pkg", "pkg")

        // HF display name parsing edge cases
        XCTAssertEqual(Places.huggingFaceDisplayName("models--meta-llama--Llama-3.1-8B-Instruct"), "meta-llama/Llama-3.1-8B-Instruct")
        XCTAssertEqual(Places.huggingFaceDisplayName("models--gpt2"), "gpt2")
        XCTAssertEqual(Places.huggingFaceDisplayName("models--org--a--b"), "org/a--b")
        XCTAssertNil(Places.huggingFaceDisplayName("models--"))
        XCTAssertNil(Places.huggingFaceDisplayName("models----foo"))
        XCTAssertNil(Places.huggingFaceDisplayName("models--foo--"))
        XCTAssertNil(Places.huggingFaceDisplayName("datasets--org--ds"))

        let result = try scan()
        func find(_ rel: String) -> Item? { result.items.first { $0.path == url(rel).path } }

        let expectedXcode = [
            "home/Library/Developer/Xcode/Archives/2026-12-01/MyApp.xcarchive",
            "home/Library/Developer/Xcode/Archives/Direct.xcarchive",
            "home/Library/Developer/Xcode/iOS DeviceSupport/18.2",
            "home/Library/Developer/Xcode/watchOS DeviceSupport/11.2",
            "home/Library/Developer/Xcode/visionOS DeviceSupport/2.2",
            "home/Library/Developer/Xcode/tvOS DeviceSupport/18.2",
            "home/Library/Developer/Xcode/UserData/Previews",
            "home/Library/Developer/CoreSimulator/Caches",
            "home/Library/Developer/XCTestDevices",
        ]
        for path in expectedXcode {
            let entry = try XCTUnwrap(find(path), path)
            XCTAssertEqual(entry.kind, .xcodeData, path)
            XCTAssertEqual(entry.verdict, .review, path)
            XCTAssertFalse(entry.isDisposable, path)
        }

        XCTAssertEqual(find("home/.cache/huggingface/hub/models--meta-llama--Llama-3.1-8B-Instruct")?.label, "meta-llama/Llama-3.1-8B-Instruct")
        XCTAssertEqual(find("home/.cache/huggingface/hub/models--gpt2")?.label, "gpt2")
        XCTAssertEqual(find("home/.lmstudio/models/lmstudio-community/Qwen2.5-7B-GGUF")?.label, "lmstudio-community/Qwen2.5-7B-GGUF")
        XCTAssertEqual(find("home/.lmstudio/models/standalone.gguf")?.label, "standalone.gguf")
        XCTAssertEqual(find("home/.cache/lm-studio/models/flat-model")?.label, "flat-model")
        let ollama = try XCTUnwrap(find("home/.ollama/models"))
        XCTAssertEqual(ollama.reasons, [.sharedModelBlobs])
        XCTAssertNil(find("home/.ollama/models/blobs/sha256-shared"))

        for path in [
            "home/.cache/huggingface/hub/models--meta-llama--Llama-3.1-8B-Instruct",
            "home/.cache/huggingface/hub/models--gpt2",
            "home/.lmstudio/models/lmstudio-community/Qwen2.5-7B-GGUF",
            "home/.lmstudio/models/standalone.gguf",
            "home/.cache/lm-studio/models/flat-model",
            "home/.ollama/models",
            "home/.cache/torch/hub",
        ] {
            let entry = try XCTUnwrap(find(path), path)
            XCTAssertEqual(entry.kind, .aiModel, path)
            XCTAssertEqual(entry.verdict, .review, path)
            XCTAssertFalse(entry.isDisposable, path)
        }

        for path in ["home/.cargo/git", "home/Library/Caches/pip", "home/Library/Caches/pypoetry"] {
            let entry = try XCTUnwrap(find(path), path)
            XCTAssertEqual(entry.kind, .cache, path)
            XCTAssertEqual(entry.verdict, .review, path)
            XCTAssertTrue(entry.reasons.contains(.costly), path)
            XCTAssertFalse(entry.isDisposable, path)
        }

        // Auth, config, chats, parent HF dir, and unrelated folders must never appear.
        for excluded in [
            "home/.cache/huggingface",
            "home/.cache/huggingface/token",
            "home/.cache/huggingface/stored_tokens",
            "home/.cache/huggingface/hub/.locks",
            "home/.cache/huggingface/hub/datasets--org--ds",
            "home/.lmstudio/conversations",
            "home/.lmstudio/settings.json",
            "home/.ollama/id_ed25519",
            "home/.ollama/history",
            "home/.ollama/config.json",
            "home/.cargo/credentials.toml",
            "home/Library/Developer/Xcode/UserData/CodeSnippets",
        ] {
            XCTAssertNil(find(excluded), "Sensitive path leaked: \(excluded)")
        }
    }

    func testGitInspectorPassesGcAutoZeroAndGuardsUnknownScope() throws {
        let args = GitInspector.commandArguments(path: "/repo", arguments: ["status"])
        XCTAssertTrue(zip(args, args.dropFirst()).contains { $0 == "-c" && $1 == "gc.auto=0" })

        try clone("tmp/gc/repo")
        let git = try XCTUnwrap(GitInspector.shared)
        XCTAssertEqual(git.lines(url("tmp/gc/repo").path, ["config", "--get", "gc.auto"]), ["0"])

        func configData(_ triples: [(String, String, String)]) -> Data {
            Data(triples.flatMap { [$0.0, $0.1, $0.2] }.joined(separator: "\0").utf8) + Data([0])
        }
        let trusted: Set<String> = ["/Library/Developer/CommandLineTools/usr/share/git-core/gitconfig"]
        XCTAssertFalse(GitInspector.definesPrograms(
            inConfigOutput: configData([("unknown", "file:/Library/Developer/CommandLineTools/usr/share/git-core/gitconfig", "filter.lfs.clean")]),
            trustedUnknownOrigins: trusted
        ))
        XCTAssertTrue(GitInspector.definesPrograms(
            inConfigOutput: configData([("unknown", "file:/tmp/evil/gitconfig", "filter.evil.clean")]),
            trustedUnknownOrigins: trusted
        ))
        XCTAssertTrue(GitInspector.definesPrograms(
            inConfigOutput: configData([("unknown", "blob:deadbeef", "hook.evil.command")]),
            trustedUnknownOrigins: trusted
        ))
        XCTAssertTrue(GitInspector.definesPrograms(
            inConfigOutput: configData([("local", "file:.git/config", "hook.evil.command")]),
            trustedUnknownOrigins: trusted
        ))
        XCTAssertTrue(GitInspector.definesPrograms(
            inConfigOutput: Data("unknown\0file:/x\0".utf8),
            trustedUnknownOrigins: trusted
        ))
        XCTAssertTrue(GitInspector.definesPrograms(
            inConfigOutput: configData([("unknown", "file:Library/Developer/CommandLineTools/usr/share/git-core/gitconfig", "filter.lfs.clean")]),
            trustedUnknownOrigins: trusted
        ))
        XCTAssertTrue(GitInspector.definesPrograms(
            inConfigOutput: configData([("unknown", "file:./gitconfig", "filter.lfs.clean")]),
            trustedUnknownOrigins: trusted
        ))
        XCTAssertTrue(GitInspector.definesPrograms(
            inConfigOutput: configData([("unknown", "file:/Applications/Sub/Xcode.app/Contents/Developer/usr/share/git-core/gitconfig", "filter.lfs.clean")]),
            trustedUnknownOrigins: trusted
        ))
        XCTAssertTrue(GitInspector.definesPrograms(
            inConfigOutput: configData([("unknown", "file:/Applications/NotApp/Contents/Developer/usr/share/git-core/gitconfig", "filter.lfs.clean")]),
            trustedUnknownOrigins: trusted
        ))
    }
}
