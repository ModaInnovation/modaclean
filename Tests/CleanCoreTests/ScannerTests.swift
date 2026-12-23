@testable import CleanCore
import Foundation
import XCTest

/// 在独立的假用户目录里搭真实的仓库来扫描，不碰本机数据。
final class ScannerTests: XCTestCase {
    private var root: URL!
    private var home: URL { root.appendingPathComponent("home") }
    private var temporary: URL { root.appendingPathComponent("tmp") }

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: "/private/tmp/modaclean-tests-\(UUID().uuidString)")
        for folder in [home, temporary] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        // 远端放在假用户目录之外，避免被当成项目扫到。
        try git(root, "init", "-q", "--bare", "-b", "main", "origin.git")
        try git(root, "clone", "-q", "origin.git", "seed")
        try write("seed/a.txt", "one\n")
        try write("seed/.gitignore", ".env\nnode_modules/\n")
        try commit("seed", "first")
        try git(url("seed"), "push", "-q", "origin", "main")
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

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

    // MARK: - 工具

    private func url(_ path: String) -> URL { root.appendingPathComponent(path) }

    private func scan(protected: Bool = false) throws -> ScanResult {
        var options = ScanOptions()
        options.home = home.path
        options.temporaryRoots = [temporary.path]
        options.userTemporary = nil
        options.includeProtected = protected
        return try XCTUnwrap(Scanner(options: options).run())
    }

    private func item(_ path: String) throws -> Item { try XCTUnwrap(scan().items.first { $0.path == url(path).path }, path) }
    private func verdict(_ path: String) throws -> Verdict? { try item(path).verdict }

    private func write(_ path: String, _ text: String) throws {
        let file = url(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
        try age(file)
    }

    private func clone(_ path: String, old: Bool = true) throws {
        try git(root, "clone", "-q", url("origin.git").path, url(path).path)
        if old { try age(url(path)) }
    }

    private func commit(_ path: String, _ message: String) throws {
        try git(url(path), "add", "-A")
        try git(url(path), "commit", "-qm", message)
        try age(url(path))
    }

    /// 把临时目录里的时间改到一个月前，否则都会算作刚改过。
    private func age(_ target: URL) throws {
        let old = Date(timeIntervalSinceNow: -30 * 86400)
        var folder = target
        while folder.path.count > root.path.count {
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: folder.path)
            folder.deleteLastPathComponent()
        }
        guard let files = FileManager.default.enumerator(at: target, includingPropertiesForKeys: nil) else { return }
        for case let file as URL in files {
            try? FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: file.path)
        }
    }

    private func git(_ folder: URL, _ arguments: String...) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: try XCTUnwrap(GitInspector.shared).executable)
        process.arguments = ["-C", folder.path, "-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false", "-c", "protocol.file.allow=always"] + arguments
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, arguments.joined(separator: " "))
    }

    private func fingerprint() throws -> [String] {
        try FileManager.default.subpathsOfDirectory(atPath: root.path).sorted().map {
            var info = stat()
            lstat(root.path + "/" + $0, &info)
            return "\($0) \(info.st_size) \(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec) \(info.st_ino) \(info.st_mode)"
        }
    }
}
