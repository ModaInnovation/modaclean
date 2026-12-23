@testable import CleanCore
import Foundation
import XCTest

/// 全部在临时的假用户目录里进行，废纸篓也换成测试目录，不碰真实文件。
final class CleanerTests: Fixture {
    private var bin: URL { root.appendingPathComponent("bin") }
    private var support: URL { root.appendingPathComponent("support") }
    private var records: [CleanRecord] { History(support).load() }

    private func cleaner(trash: (@Sendable (URL) throws -> URL)? = nil) -> Cleaner {
        let bin = bin
        return Cleaner(options: options, support: support, trash: trash ?? { url in
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            let target = bin.appendingPathComponent(url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: target)
            return target
        })
    }

    private func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: url(path).path) }

    private func output(_ folder: String, _ arguments: String...) -> String {
        String(decoding: GitInspector.shared?.run(url(folder).path, arguments) ?? Data(), as: UTF8.self)
    }

    private func project(_ path: String = "home/app") throws -> Item {
        try write(path + "/package.json", "{}")
        try write(path + "/index.js", "source")
        try write(path + "/node_modules/a/b/c.js", "x")
        return try item(path + "/node_modules")
    }

    // MARK: - 清理

    func testErasesArtifactOnly() throws {
        let modules = try project()
        nonisolated(unsafe) var staged = false
        let outcome = cleaner().clean([modules]) { if case .erasing = $0 { staged = true } }
        guard case .done(let record)? = outcome.first else { return XCTFail("\(outcome)") }
        XCTAssertEqual(record.method, .erased)
        XCTAssertTrue(staged)
        XCTAssertFalse(exists("home/app/node_modules"))
        XCTAssertTrue(exists("home/app/index.js"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: support.appendingPathComponent("Removing").path), [], "暂存区要清空")
        XCTAssertEqual(records.map(\.path), [modules.path])
        XCTAssertThrowsError(try cleaner().restore(record)) { XCTAssertEqual($0 as? Cleaner.RestoreFailure, .gone) }
    }

    func testReadOnlyFoldersAreErased() throws {
        let modules = try project()
        for folder in ["home/app/node_modules/a/b", "home/app/node_modules/a", "home/app/node_modules"] { chmod(url(folder).path, 0o555) }
        XCTAssertEqual(cleaner().clean([modules]).count, 1)
        XCTAssertFalse(exists("home/app/node_modules"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: support.appendingPathComponent("Removing").path), [])
    }

    func testAnythingChangedSinceScanIsSkipped() throws {
        // 同一路径换成了别的文件夹。
        let modules = try project()
        try FileManager.default.moveItem(at: url("home/app/node_modules"), to: url("home/app/old"))
        try write("home/app/node_modules/mine.txt", "新的内容")
        XCTAssertEqual(cleaner().clean([modules]), [.skipped(.changed)])
        XCTAssertTrue(exists("home/app/node_modules/mine.txt"))

        // 旁边的项目文件没了，说明不了它能重新生成。
        let other = try project("home/other")
        try FileManager.default.removeItem(at: url("home/other/package.json"))
        XCTAssertEqual(cleaner().clean([other]), [.skipped(.changed)])

        // 扫描后有了未提交的内容。
        try clone("tmp/job/repo")
        let job = try item("tmp/job")
        XCTAssertEqual(job.verdict, .safe)
        try write("tmp/job/repo/a.txt", "changed\n")
        XCTAssertEqual(cleaner().clean([job]), [.skipped(.changed)])

        // 用户点头之后又放进了文件。
        try write("tmp/plain/a.txt", "a")
        let plain = try item("tmp/plain")
        XCTAssertEqual(plain.verdict, .review)
        try write("tmp/plain/b.txt", "b")
        XCTAssertEqual(cleaner().clean([plain]), [.skipped(.changed)])

        // 已经没了。
        try FileManager.default.removeItem(at: url("tmp/plain"))
        XCTAssertEqual(cleaner().clean([plain]), [.skipped(.missing)])
        XCTAssertTrue(records.isEmpty)
    }

    func testArtifactTrackedAfterScanIsSkipped() throws {
        try clone("home/project")
        try write("home/project/package.json", "{}")
        try write("home/project/.next/out.js", "x")
        let next = try item("home/project/.next")
        XCTAssertEqual(next.verdict, .safe)
        try commit("home/project", "track it")
        XCTAssertEqual(cleaner().clean([next]), [.skipped(.changed)])
        XCTAssertTrue(exists("home/project/.next/out.js"))
    }

    func testFoldersInUseAreSkipped() throws {
        let modules = try project()
        try clone("tmp/job/repo")
        let job = try item("tmp/job")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        process.currentDirectoryURL = url("home/app/node_modules/a")
        try process.run()
        let second = Process()
        second.executableURL = process.executableURL
        second.arguments = ["30"]
        second.currentDirectoryURL = url("tmp/job/repo")
        try second.run()
        defer { process.terminate(); second.terminate() }
        Thread.sleep(forTimeInterval: 1.1)
        XCTAssertEqual(Set(cleaner().clean([modules, job]).map(String.init(describing:))), [String(describing: CleanOutcome.skipped(.usedBy("sleep")))])
        XCTAssertTrue(exists("home/app/node_modules/a/b/c.js"))
    }

    /// 存档被改过，或扫描规则将来写错，也不能删到范围之外。
    func testForgedItemsAreRefused() throws {
        try write("home/project/a.txt", "a")
        try write("home/Library/Data/a.txt", "a")
        try write("tmp/real/a.txt", "a")
        try FileManager.default.createSymbolicLink(at: url("tmp/link"), withDestinationURL: url("home/project"))
        func forge(_ path: String, _ kind: Kind, _ verdict: Verdict = .safe) -> Item {
            var item = Item(id: 0, path: url(path).path, kind: kind, label: "x")
            item.verdict = verdict
            item.reasons = [.regenerable]
            item.inode = Identity(url(path).path)?.inode ?? 0
            return item
        }
        for item in [
            forge("home", .artifact), forge("home/project", .temporary), forge("home/project", .worktree), forge("home/project", .cache), forge("home/project", .browserClone),
            forge("home/Library/Data", .artifact), forge("tmp", .temporary), forge("tmp/link", .temporary), forge("home/../home/project", .temporary),
            forge("tmp/real", .temporary, .keep), forge("tmp/real", .temporary, .inUse), forge("seed", .temporary),
        ] {
            XCTAssertEqual(cleaner().clean([item]), [.skipped(.notAllowed)], "\(item.path) \(item.kind)")
        }
        // 名字不是产物的，靠产物规则拦下。
        XCTAssertEqual(cleaner().clean([forge("home/project", .artifact)]), [.skipped(.changed)])
        XCTAssertTrue(exists("home/project/a.txt") && exists("home/Library/Data/a.txt") && exists("tmp/real/a.txt"))
    }

    func testNestedItemsAreAllCleaned() throws {
        try clone("home/project")
        try git(url("home/project"), "worktree", "add", "-q", "-b", "side", url("home/trees/side").path)
        try write("home/trees/side/package.json", "{}")
        try commit("home/trees/side", "package")
        try write("home/trees/side/node_modules/x.js", "x")
        try age(url("home/project"))
        try age(url("home/trees/side"))
        let items = try scan().items
        XCTAssertEqual(items.count, 2)
        let outcomes = cleaner().clean(items)
        XCTAssertTrue(outcomes.allSatisfy { if case .done = $0 { true } else { false } }, "\(outcomes)")
        XCTAssertFalse(exists("home/trees/side"))
    }

    func testResumeOnlyTouchesConfirmedLeftovers() throws {
        try write("support/Removing/erase-1/a", "a")
        try write("support/Removing/pending-2/a", "a")
        cleaner().resume()
        XCTAssertFalse(exists("support/Removing/erase-1"))
        XCTAssertTrue(exists("support/Removing/pending-2/a"))
    }

    // MARK: - 工作树

    func testWorktreeGoesToTrashFreesBranchAndComesBack() throws {
        try clone("home/project")
        try git(url("home/project"), "worktree", "add", "-q", "-b", "side", url("home/trees/side").path)
        try age(url("home/project"))
        try age(url("home/trees/side"))
        let tree = try item("home/trees/side")
        XCTAssertEqual(tree.verdict, .safe)
        guard case .done(let record)? = cleaner().clean([tree]).first else { return XCTFail() }
        XCTAssertEqual(record.branch, "refs/heads/side")
        XCTAssertFalse(exists("home/trees/side"))
        try git(url("home/project"), "checkout", "-q", "side")
        try git(url("home/project"), "checkout", "-q", "main")

        try cleaner().restore(record)
        XCTAssertEqual(output("home/trees/side", "symbolic-ref", "HEAD"), "refs/heads/side\n")
        XCTAssertEqual(output("home/trees/side", "status", "--porcelain"), "")
        XCTAssertEqual(records.map(\.restored), [true])
        XCTAssertThrowsError(try cleaner().restore(record)) { XCTAssertEqual($0 as? Cleaner.RestoreFailure, .occupied) }
    }

    func testFailedTrashLeavesWorktreeUntouched() throws {
        try clone("home/project")
        try git(url("home/project"), "worktree", "add", "-q", "-b", "side", url("home/trees/side").path)
        try write("home/trees/side/new.txt", "new")
        let tree = try item("home/trees/side")
        let failing = cleaner { _ in throw CleanFailure(message: "no") }
        XCTAssertEqual(failing.rescue(tree), .failed("no"))
        XCTAssertEqual(output("home/trees/side", "symbolic-ref", "HEAD"), "refs/heads/side\n")
        XCTAssertTrue(exists("home/trees/side/new.txt"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: support.appendingPathComponent("Rescued").path), [], "没动原文件夹，就不留备份")
        XCTAssertTrue(records.isEmpty)
    }

    // MARK: - 保全

    /// 各种只存在本机的内容都放一份。
    private func messy() throws -> Item {
        try clone("tmp/job/repo")
        let repo = url("tmp/job/repo")
        try write("tmp/job/repo/a.txt", "stashed\n")
        try git(repo, "stash", "-q")
        try git(repo, "checkout", "-qb", "feature")
        try write("tmp/job/repo/b.txt", "local commit\n")
        try commit("tmp/job/repo", "local")
        try write("tmp/job/repo/a.txt", "staged\n")
        try git(repo, "add", "a.txt")
        try write("tmp/job/repo/a.txt", "staged then edited\n")
        try write("tmp/job/repo/未跟踪 文件.txt", "untracked\n")
        try write("tmp/job/repo/.env", "SECRET=1\n")
        try write("tmp/job/repo/run.sh", "#!/bin/sh\n")
        chmod(url("tmp/job/repo/run.sh").path, 0o755)
        try FileManager.default.createSymbolicLink(atPath: url("tmp/job/repo/link").path, withDestinationPath: "a.txt")
        try FileManager.default.createDirectory(at: url("tmp/job/repo/empty"), withIntermediateDirectories: true)
        try write("tmp/job/notes.md", "仓库外的笔记\n")
        try write("tmp/job/repo/package.json", "{}")
        try write("tmp/job/repo/node_modules/x.js", "x")
        try write("tmp/job/repo/node_modules2/keep.js", "名字相近，不能漏")
        return try item("tmp/job")
    }

    private func assertIntact(_ status: String, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(output("tmp/job/repo", "status", "--porcelain=v2", "--branch"), status, file: file, line: line)
        XCTAssertEqual(output("tmp/job/repo", "stash", "list").split(separator: "\n").count, 1, file: file, line: line)
        XCTAssertEqual(output("tmp/job/repo", "show", ":a.txt"), "staged\n", file: file, line: line)
        XCTAssertEqual(try String(contentsOf: url("tmp/job/repo/a.txt"), encoding: .utf8), "staged then edited\n", file: file, line: line)
        XCTAssertEqual(try String(contentsOf: url("tmp/job/repo/.env"), encoding: .utf8), "SECRET=1\n", file: file, line: line)
        XCTAssertEqual(try String(contentsOf: url("tmp/job/notes.md"), encoding: .utf8), "仓库外的笔记\n", file: file, line: line)
        XCTAssertTrue(exists("tmp/job/repo/未跟踪 文件.txt") && exists("tmp/job/repo/node_modules2/keep.js") && exists("tmp/job/repo/empty"), file: file, line: line)
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: url("tmp/job/repo/run.sh").path), file: file, line: line)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: url("tmp/job/repo/link").path), "a.txt", file: file, line: line)
    }

    func testRescueKeepsEverythingEvenAfterTrashIsEmptied() throws {
        let job = try messy()
        XCTAssertEqual(job.verdict, .keep)
        let status = output("tmp/job/repo", "status", "--porcelain=v2", "--branch")
        nonisolated(unsafe) var stages: [RescueStage] = []
        guard case .done(let record) = cleaner().rescue(job, onStage: { stages.append($0) }) else { return XCTFail() }
        XCTAssertEqual(stages, RescueStage.allCases)
        XCTAssertFalse(exists("tmp/job"))
        let archive = try XCTUnwrap(record.archive)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: archive)[.posixPermissions] as? Int, 0o600, "备份里可能有密钥")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: support.appendingPathComponent("Working").path), [])

        // 废纸篓还在：原样移回，连依赖都在。
        try cleaner().restore(record)
        try assertIntact(status)
        XCTAssertTrue(exists("tmp/job/repo/node_modules/x.js"))

        // 废纸篓清空了：从备份解出来，只少能重新生成的。
        try FileManager.default.removeItem(at: url("tmp/job"))
        try cleaner().restore(record)
        try assertIntact(status)
        XCTAssertFalse(exists("tmp/job/repo/node_modules"))
    }

    func testRescueStopsWhenFilesChangeMeanwhile() throws {
        let job = try messy()
        for stage in [RescueStage.verifying, .moving] {
            let target = url("tmp/job/repo/late.txt")
            let outcome = cleaner().rescue(job) { if $0 == stage { try? Data("写入中".utf8).write(to: target) } }
            if case .done = outcome { XCTFail("\(stage)") }
            XCTAssertTrue(exists("tmp/job/repo/late.txt"))
            try FileManager.default.removeItem(at: target)
        }
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: support.appendingPathComponent("Rescued").path)) ?? [], [])
        XCTAssertTrue(records.isEmpty)
    }

    /// 备份工具报告成功，解出来却少了或错了内容。
    func testBadBackupNeverTouchesOriginal() throws {
        let job = try messy()
        for (name, damage) in [("missing", "rm"), ("altered", "printf x >>")] {
            try write("\(name).sh", "#!/bin/sh\n/usr/bin/aa \"$@\" || exit 1\nif [ \"$1\" = extract ]; then \(damage) \"$5/repo/.env\"; fi\n")
            chmod(url("\(name).sh").path, 0o755)
            let cleaner = cleaner()
            cleaner.archiver = url("\(name).sh").path
            XCTAssertEqual(cleaner.rescue(job), .failed("verify"), name)
            XCTAssertTrue(exists("tmp/job/repo/.env"))
        }
        XCTAssertTrue(records.isEmpty)
    }

    func testDetachedCommitSurvivesGarbageCollection() throws {
        try clone("home/project")
        try git(url("home/project"), "worktree", "add", "-q", "--detach", url("home/trees/loose").path)
        try write("home/trees/loose/b.txt", "b\n")
        try commit("home/trees/loose", "unreachable")
        let commit = output("home/trees/loose", "rev-parse", "HEAD").trimmingCharacters(in: .newlines)
        guard case .done(let record) = cleaner().rescue(try item("home/trees/loose")) else { return XCTFail() }
        try FileManager.default.removeItem(at: url("bin"))
        try git(url("home/project"), "worktree", "prune", "--expire=now")
        try git(url("home/project"), "reflog", "expire", "--expire=now", "--all")
        try git(url("home/project"), "gc", "-q", "--prune=now")
        XCTAssertEqual(output("home/project", "cat-file", "-t", commit), "commit\n")
        try cleaner().restore(record)
        XCTAssertTrue(exists("home/trees/loose/b.txt"))
    }

    func testRescueRefusesWhatItCannotProtect() throws {
        try clone("tmp/job/repo")
        try git(url("tmp/job/repo"), "worktree", "add", "-q", "-b", "side", url("home/side").path)
        XCTAssertEqual(cleaner().rescue(try item("tmp/job")), .skipped(.cannotRescue([.hasWorktrees(1)])))
        try clone("tmp/broken/repo")
        try FileManager.default.removeItem(at: url("tmp/broken/repo/.git/HEAD"))
        XCTAssertEqual(cleaner().rescue(try item("tmp/broken")), .skipped(.cannotRescue([.unchecked])))
        XCTAssertTrue(exists("tmp/job/repo") && exists("tmp/broken/repo"))
    }

    func testManifestNoticesEveryKindOfDifference() throws {
        func make(_ name: String, _ change: (String) throws -> Void) throws -> Manifest {
            try write("m/\(name)/a.txt", "a")
            try write("m/\(name)/d/b.txt", "b")
            try FileManager.default.createSymbolicLink(atPath: url("m/\(name)/l").path, withDestinationPath: "a.txt")
            try change("m/\(name)")
            return try Manifest(url("m/\(name)").path, skipping: [])
        }
        let base = try make("base") { _ in }
        XCTAssertEqual(try make("same") { _ in }, base)
        for (name, change) in [
            ("content", { try self.write($0 + "/a.txt", "b") }), ("extra", { try self.write($0 + "/c", "") }),
            ("missing", { try FileManager.default.removeItem(at: self.url($0 + "/d/b.txt")) }), ("mode", { chmod(self.url($0 + "/a.txt").path, 0o600) }),
            ("link", { try FileManager.default.removeItem(at: self.url($0 + "/l")); try FileManager.default.createSymbolicLink(atPath: self.url($0 + "/l").path, withDestinationPath: "d") }),
            ("empty", { try FileManager.default.createDirectory(at: self.url($0 + "/e"), withIntermediateDirectories: true) }),
        ] as [(String, (String) throws -> Void)] {
            XCTAssertNotEqual(try make(name, change), base, name)
        }
    }

    func testUnreadableHistoryIsKeptAside() throws {
        try write("support/history.json", "坏掉的记录")
        _ = cleaner().clean([try project()])
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(try String(contentsOf: url("support/history.json.unreadable"), encoding: .utf8), "坏掉的记录")
    }
}
