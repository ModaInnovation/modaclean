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

    func testStagedStopIsNotCompletionAndResumeIsVerified() throws {
        let item = try project()
        let worker = cleaner()
        let outcomes = worker.clean([item]) { event in
            if case .deleting = event {
                let staged = self.records.first
                XCTAssertEqual(staged?.freed, 0)
                XCTAssertEqual(staged?.eraseProgress?.total, 1)
                worker.stop()
            }
            if case .finished(_, let result) = event {
                guard case .partial = result else { return XCTFail("Staging is not completion") }
            }
        }
        guard case .partial(let record) = outcomes.first else { return XCTFail() }
        XCTAssertEqual(record.eraseProgress?.issue, .stopped)
        XCTAssertEqual(record.eraseProgress?.remaining, 1)
        XCTAssertEqual(records, [record])
        let path = "support/Removing/erase-" + record.id.uuidString
        XCTAssertTrue(exists(path + "/a/b/c.js"))
        try write("home/app/node_modules/replacement", "keep")
        cleaner().resume()
        XCTAssertTrue(exists("home/app/node_modules/replacement"))
        XCTAssertFalse(exists(path))
        XCTAssertEqual(records.first?.freed, item.freed)
        XCTAssertNil(records.first?.eraseProgress)
    }

    func testQueuedDeletionRechecksDeepChangesAndGitAfterPreflight() throws {
        let first = try project("home/first")
        let dirty = try project("home/dirty")
        let swapped = try project("home/swapped")
        try clone("home/tracked")
        let tracked = try project("home/tracked")
        try clone("prepared")
        try write("prepared/new.txt", "unsaved")
        let worker = cleaner()
        let outcomes = worker.clean([first, dirty, swapped, tracked]) { event in
            guard case .started(let current) = event, current.path == first.path else { return }
            do {
                try FileManager.default.moveItem(at: self.url("prepared"), to: self.url("home/dirty/node_modules/a/b/repo"))
                let file = self.url("home/swapped/node_modules/a/b/c.js")
                let old = try file.resourceValues(forKeys: [.contentModificationDateKey])
                try Data("y".utf8).write(to: file, options: .atomic)
                try FileManager.default.setAttributes([.modificationDate: try XCTUnwrap(old.contentModificationDate)], ofItemAtPath: file.path)
                try self.git(self.url("home/tracked"), "add", "-f", "node_modules")
            } catch { XCTFail(error.localizedDescription) }
        }
        XCTAssertEqual(worker.devRescanPasses, 1)
        XCTAssertEqual(Array(outcomes.dropFirst()), Array(repeating: .skipped(.changed), count: 3))
        XCTAssertTrue(exists("home/dirty/node_modules/a/b/repo/new.txt"))
        XCTAssertTrue(exists("home/swapped/node_modules/a/b/c.js"))
        XCTAssertTrue(exists("home/tracked/node_modules/a/b/c.js"))
    }

    private func linkedProject(_ path: String, pairs: Int = 1) throws -> Item {
        try write(path + "/package.json", "{}")
        let folder = path + "/node_modules"
        for name in ["left", "right"] {
            try FileManager.default.createDirectory(at: url(folder + "/tree/" + name), withIntermediateDirectories: true)
        }
        for index in 0..<pairs {
            let file = url(folder + "/tree/left/\(index)")
            try Data(repeating: 65, count: 20).write(to: file)
            try FileManager.default.linkItem(at: file, to: url(folder + "/tree/right/\(index)"))
        }
        try age(url(folder))
        return try item(folder)
    }

    private func overwriteKeepingTime(_ path: String, bytes: Int) throws {
        var before = stat(), after = stat()
        XCTAssertEqual(lstat(path, &before), 0)
        try Data(repeating: 66, count: bytes).write(to: URL(fileURLWithPath: path))
        var times = [before.st_atimespec, before.st_mtimespec]
        XCTAssertEqual(utimensat(AT_FDCWD, path, &times, 0), 0)
        XCTAssertEqual(lstat(path, &after), 0)
        XCTAssertEqual(before.st_ino, after.st_ino)
        XCTAssertEqual(before.st_nlink, after.st_nlink)
        XCTAssertEqual(before.st_mtimespec.tv_sec, after.st_mtimespec.tv_sec)
        XCTAssertEqual(before.st_mtimespec.tv_nsec, after.st_mtimespec.tv_nsec)
        XCTAssertTrue(before.st_ctimespec.tv_sec != after.st_ctimespec.tv_sec || before.st_ctimespec.tv_nsec != after.st_ctimespec.tv_nsec)
    }

    func testHardLinkOverwriteDuringQueueErasureAndRecovery() throws {
        for phase in ["queue", "erase", "restart"] {
            for bytes in [20, 32768] {
                let item = try linkedProject("home/\(phase)-\(bytes)")
                let worker = cleaner()
                let result = worker.clean([item]) { event in
                    do {
                        switch event {
                        case .started where phase == "queue":
                            try self.overwriteKeepingTime(item.path + "/tree/left/0", bytes: bytes)
                        case .deleting where phase == "erase":
                            let record = try XCTUnwrap(self.records.first { $0.path == item.path })
                            try self.overwriteKeepingTime(worker.staging.path + "/erase-" + record.id.uuidString + "/tree/left/0", bytes: bytes)
                        case .deleting where phase == "restart": worker.stop()
                        default: break
                        }
                    } catch { XCTFail(error.localizedDescription) }
                }
                let path: String
                if phase == "queue" {
                    XCTAssertEqual(result, [.skipped(.changed)])
                    path = item.path
                } else {
                    let record = try XCTUnwrap(records.first { $0.path == item.path })
                    path = worker.staging.path + "/erase-" + record.id.uuidString
                    if phase == "restart" {
                        XCTAssertEqual(record.eraseProgress?.issue, .stopped)
                        try overwriteKeepingTime(path + "/tree/left/0", bytes: bytes)
                        cleaner().resume()
                    }
                    let kept = try XCTUnwrap(records.first { $0.id == record.id })
                    XCTAssertEqual(kept.eraseProgress?.issue, .changed)
                    XCTAssertEqual(kept.freed, 0)
                }
                for side in ["left", "right"] {
                    XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path + "/tree/\(side)/0")), Data(repeating: 66, count: bytes))
                }
            }
        }
    }

    func testHardLinkCheckpointAfterDeletingOneNameAcrossDirectories() throws {
        let pairs = 64, limit = 11
        let item = try linkedProject("home/app", pairs: pairs)
        let worker = cleaner()
        let results = worker.clean([item]) { if case .deleting = $0 { worker.stop() } }
        guard case .partial(var record) = results.first, var progress = record.eraseProgress else { return XCTFail() }
        let path = worker.staging.path + "/erase-" + record.id.uuidString
        let plan = try XCTUnwrap(EraseTarget.read(path, inode: record.inode, device: progress.device, isStopped: { false }))
        XCTAssertEqual(plan.remainingDigest(), progress.remainingDigest)
        let counter = RemovalCounter()
        XCTAssertEqual(Cleaner.eraseTree(path, plan: plan, counter: counter) { counter.removed >= limit }, .stopped)
        XCTAssertEqual(counter.removed, limit)
        progress.removed = counter.removed
        progress.remainingDigest = plan.remainingDigest()
        record.eraseProgress = progress
        XCTAssertTrue(History(support).append(record))
        XCTAssertEqual(progress.remaining, pairs * 2 - limit)
        XCTAssertEqual(records.first?.freed, 0)
        nonisolated(unsafe) var resumed: RemovalCounter?
        cleaner().resume { if case .deleting(_, let count) = $0 { resumed = count } }
        XCTAssertEqual(resumed?.removed, pairs * 2 - limit)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
        XCTAssertNil(records.first?.eraseProgress)
        XCTAssertEqual(records.first?.freed, item.freed)
        XCTAssertEqual(item.freed * 2, item.size)
    }

    func testHardLinkEditsBetweenUnlinksAreNotAdoptedOnStop() throws {
        for stop in [false, true] {
            let item = try linkedProject("home/\(stop)")
            let identity = try XCTUnwrap(Identity(item.path))
            let plan = try XCTUnwrap(EraseTarget.read(item.path, inode: item.inode, device: identity.device, isStopped: { false }))
            let counter = RemovalCounter()
            var edited: String?
            let issue = Cleaner.eraseTree(item.path, plan: plan, counter: counter) {
                guard counter.removed == 1 else { return false }
                if edited == nil {
                    edited = ["left", "right"].map { item.path + "/tree/\($0)/0" }.first { FileManager.default.fileExists(atPath: $0) }
                    do { try self.overwriteKeepingTime(XCTUnwrap(edited), bytes: 20) }
                    catch { XCTFail(error.localizedDescription) }
                }
                return stop
            }
            XCTAssertEqual(issue, stop ? .stopped : .changed)
            XCTAssertEqual(counter.removed, 1)
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: XCTUnwrap(edited))), Data(repeating: 66, count: 20))
            let actual = try XCTUnwrap(EraseTarget.read(item.path, inode: item.inode, device: identity.device, isStopped: { false }))
            XCTAssertNotEqual(plan.remainingDigest(), actual.remainingDigest())
        }
    }

    func testHardLinkSharedAcrossQueuedProjectsKeepsExternalNameAndCountsNoSpace() throws {
        let outside = url("home/outside")
        try write("home/outside", "keep")
        for index in 0..<7 {
            let project = "home/p\(index)"
            try write(project + "/package.json", "{}")
            let modules = url(project + "/node_modules")
            try FileManager.default.createDirectory(at: modules, withIntermediateDirectories: true)
            try FileManager.default.linkItem(at: outside, to: modules.appendingPathComponent("file"))
        }
        let items = try scan().items
        XCTAssertEqual(items.count, 7)
        let result = cleaner().clean(items)
        for outcome in result {
            guard case .done(let record) = outcome else { return XCTFail("\(outcome)") }
            XCTAssertEqual(record.freed, 0)
        }
        XCTAssertEqual(try String(contentsOf: outside, encoding: .utf8), "keep")
        var info = stat()
        XCTAssertEqual(lstat(outside.path, &info), 0)
        XCTAssertEqual(info.st_nlink, 1)
    }

    func testErasureStopsAtDetachedRootOrChildEvenWhenCancelled() throws {
        for (index, subpath) in ["", "/a", ""].enumerated() {
            let base = "support/Removing/tree-\(index)"
            let moved = "home/moved-\(index)"
            for n in 0..<100 { try write(base + "/a/b/\(n)", "old") }
            let counter = RemovalCounter()
            let issue = Cleaner.eraseTree(url(base).path, counter: counter) {
                guard counter.removed >= 6 else { return false }
                if !self.exists(moved) {
                    do {
                        try FileManager.default.moveItem(at: self.url(base + subpath), to: self.url(moved))
                        for n in 0..<20 { try self.write(moved + "/new-\(n)", "keep") }
                    } catch { XCTFail(error.localizedDescription) }
                }
                return index == 2
            }
            XCTAssertEqual(issue, .changed)
            XCTAssertEqual(counter.removed, 6)
            let folder = url(moved + (subpath.isEmpty ? "/a/b" : "/b"))
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).count, 94)
            for n in 0..<20 { XCTAssertTrue(exists(moved + "/new-\(n)")) }
        }
    }

    func testDeepErasureAndRecoveryOnSmallWorkerStack() throws {
        let deep = String(repeating: "/d", count: 180)
        for name in ["first", "second"] {
            try write("home/\(name)/package.json", "{}")
            try write("home/\(name)/node_modules" + deep + "/file", "cache")
        }
        let items = try scan().items.sorted { $0.path < $1.path }
        XCTAssertEqual(items.count, 2)
        let first = cleaner()
        guard case .done = first.clean([items[0]]).first else { return XCTFail() }
        let second = cleaner()
        let stopped = second.clean([items[1]]) { if case .deleting = $0 { second.stop() } }
        guard case .partial = stopped.first else { return XCTFail() }
        let resume = cleaner()
        let done = DispatchSemaphore(value: 0)
        let thread = Thread {
            resume.resume()
            done.signal()
        }
        thread.stackSize = 512 * 1024
        thread.start()
        XCTAssertEqual(done.wait(timeout: .now() + 10), .success)
        XCTAssertTrue(records.allSatisfy { $0.eraseProgress == nil && $0.freed > 0 })
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: resume.staging.path), [])
    }

    func testRecoveryRequiresExactlyTheAuthorizedRemainder() throws {
        for variant in ["added", "replaced", "moved", "edited", "crash"] {
            let item = try project("home/" + variant)
            let worker = cleaner()
            let result = worker.clean([item]) { if case .deleting = $0 { worker.stop() } }
            guard case .partial(var record) = result.first else { return XCTFail() }
            let base = "support/Removing/erase-" + record.id.uuidString
            let file = url(base + "/a/b/c.js")
            switch variant {
            case "added": try write(base + "/a/b/new", "keep")
            case "replaced": try Data("x".utf8).write(to: file, options: .atomic)
            case "moved": try FileManager.default.moveItem(at: file, to: url("home/keep"))
            case "edited": try Data("y".utf8).write(to: file)
            default:
                record.eraseProgress?.remainingDigest = nil
                record.eraseProgress?.issue = nil
                XCTAssertTrue(History(support).append(record))
            }
            cleaner().resume()
            XCTAssertTrue(exists(base + "/a/b"))
            if variant != "moved" { XCTAssertTrue(exists(base + "/a/b/c.js")) }
            if variant == "added" { XCTAssertTrue(exists(base + "/a/b/new")) }
            let kept = try XCTUnwrap(records.first { $0.id == record.id })
            XCTAssertEqual(kept.freed, 0)
            XCTAssertEqual(kept.eraseProgress?.issue, variant == "crash" ? .unknown : .changed)
        }
        XCTAssertTrue(exists("home/keep"))
    }

    func testStoppedRecoveryDoesNotRewriteBacklog() throws {
        let history = History(support)
        var backlog: [CleanRecord] = []
        for _ in 0..<384 {
            let id = UUID()
            let folder = "support/Removing/erase-" + id.uuidString
            try FileManager.default.createDirectory(at: url(folder), withIntermediateDirectories: true)
            let inode = try XCTUnwrap(Identity(url(folder).path)?.inode)
            backlog.append(CleanRecord(id: id, path: "/example", kind: .artifact, label: "old",
                                       freed: 4096, method: .erased, inode: inode))
        }
        let original = try JSONEncoder().encode(backlog)
        try original.write(to: history.url)
        let before = try XCTUnwrap(Identity(history.url.path))
        let worker = cleaner()
        worker.stop()
        worker.resume { _ in XCTFail("Unexpected work after stop") }
        let midway = cleaner()
        nonisolated(unsafe) var events = 0
        midway.resume { _ in
            events += 1
            midway.stop()
        }
        XCTAssertEqual(events, 1)
        XCTAssertEqual(try Data(contentsOf: history.url), original)
        XCTAssertEqual(Identity(history.url.path)?.inode, before.inode)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: midway.staging.path).count, 384)
    }

    func testStoppingRecoveryLeavesOtherCheckpointsIntact() throws {
        for n in 0..<3 {
            let item = try project("home/project-\(n)")
            let worker = cleaner()
            worker.clean([item]) { if case .deleting = $0 { worker.stop() } }
        }
        let before = records
        XCTAssertEqual(before.count, 3)
        let worker = cleaner()
        worker.resume { if case .finished = $0 { worker.stop() } }
        let pending = records.filter { $0.eraseProgress != nil }
        XCTAssertEqual(pending.count, 2)
        XCTAssertTrue(pending.allSatisfy { before.contains($0) })
        cleaner().resume()
        XCTAssertTrue(records.allSatisfy { $0.eraseProgress == nil && $0.freed > 0 })
    }

    func testRecoveryNeverDeletesAReplacementAfterValidation() throws {
        let item = try project()
        let worker = cleaner()
        worker.clean([item]) { if case .deleting = $0 { worker.stop() } }
        let id = try XCTUnwrap(records.first?.id)
        let file = url("support/Removing/erase-" + id.uuidString + "/a/b/c.js")
        cleaner().resume { event in
            guard case .deleting = event else { return }
            do { try Data("keep".utf8).write(to: file, options: .atomic) }
            catch { XCTFail(error.localizedDescription) }
        }
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "keep")
        XCTAssertEqual(records.first?.freed, 0)
        XCTAssertEqual(records.first?.eraseProgress?.issue, .changed)
    }

    func testCacheWriteFailureNeverCommitsUnverifiedSpace() throws {
        try XCTSkipIf(geteuid() == 0)
        let item = try project()
        let worker = cleaner()
        try FileManager.default.createDirectory(at: worker.staging, withIntermediateDirectories: true)
        defer { chmod(support.path, 0o700) }
        XCTAssertEqual(chmod(support.path, 0o555), 0)
        XCTAssertEqual(worker.clean([item]), [.failed("history")])
        XCTAssertTrue(exists("home/app/node_modules/a/b/c.js"))
        XCTAssertTrue(records.isEmpty)
        XCTAssertEqual(chmod(support.path, 0o700), 0)
        let result = worker.clean([item]) { event in
            if case .deleting = event { XCTAssertEqual(chmod(self.support.path, 0o555), 0) }
        }
        guard case .partial(let record) = result.first else { return XCTFail() }
        XCTAssertEqual(record.freed, 0)
        XCTAssertEqual(record.eraseProgress?.issue, .history)
        XCTAssertEqual(records.first?.freed, 0)
        XCTAssertNotNil(records.first?.eraseProgress)
    }

    func testFailedRemovalPreservesPendingRecordUntilRetry() throws {
        try XCTSkipIf(geteuid() == 0)
        let item = try project()
        let worker = cleaner()
        let outcome = worker.clean([item]) { event in
            if case .deleting = event {
                XCTAssertEqual(chmod(worker.staging.path, 0o555), 0)
            }
        }
        defer { chmod(worker.staging.path, 0o700) }
        guard case .partial(let record) = outcome.first else { return XCTFail() }
        XCTAssertEqual(record.eraseProgress?.issue, .denied)
        XCTAssertEqual(record.eraseProgress?.removed, 1)
        XCTAssertEqual(record.freed, 0)
        XCTAssertEqual(records, [record])
        XCTAssertEqual(chmod(worker.staging.path, 0o700), 0)
        cleaner().resume()
        XCTAssertNil(records.first?.eraseProgress)
        XCTAssertEqual(records.first?.freed, item.freed)
    }

    func testErasureRejectsReplacedRootEvenOnRestart() throws {
        let item = try project()
        let staging = support.appendingPathComponent("Removing")
        let other = url("original")
        let result = cleaner().clean([item]) { event in
            guard case .deleting = event else { return }
            do {
                let ready = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil).first)
                try FileManager.default.moveItem(at: ready, to: other)
                try Data("keep".utf8).write(to: ready)
            } catch { XCTFail(error.localizedDescription) }
        }
        guard case .partial(let record) = result.first else { return XCTFail() }
        XCTAssertEqual(record.eraseProgress?.issue, .changed)
        cleaner().resume()
        XCTAssertEqual(try String(contentsOf: staging.appendingPathComponent("erase-" + record.id.uuidString), encoding: .utf8), "keep")
        XCTAssertTrue(exists("original/a/b/c.js"))
        XCTAssertEqual(records.first?.freed, 0)
    }

    func testPartialErasureCountsOnlySuccessfulFilesAndKeepsSymlinkTarget() throws {
        let root = url("home/cache")
        try write("home/target/keep", "safe")
        for n in 0..<200 { try write("home/cache/\(n)", "cache") }
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: url("home/target"))
        let counter = RemovalCounter()
        XCTAssertEqual(Cleaner.eraseTree(root.path, counter: counter, isStopped: { counter.removed >= 60 }), .stopped)
        let remaining = try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0 != "link" }
        XCTAssertEqual(counter.removed + remaining.count, 200)
        XCTAssertFalse(remaining.isEmpty)
        XCTAssertNil(Cleaner.eraseTree(root.path))
        XCTAssertTrue(exists("home/target/keep"))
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
        XCTAssertTrue(exists("bin/erase-1/a"), "旧版暂存可能来自废纸篓，不能直接删")
        XCTAssertTrue(exists("bin/pending-2/a"), "没核对过的交给用户，不直接删")
    }

    func testResumeRestoresLegacyTrashButPreservesUnverifiedCache() throws {
        let cacheID = UUID()
        let cache = "support/Removing/erase-" + cacheID.uuidString
        try write(cache + "/data", "cache")
        try write("support/Removing/erase-old/data", "keep")
        try write("support/Removing/erase-other/data", "unidentified")
        try write("home/.Trash/another", "unrelated")
        let history = History(support)
        let old = CleanRecord(path: url("home/.Trash/archive").path, kind: .trashItem, label: "archive",
                              freed: 512, method: .deletedFromTrash, inode: try XCTUnwrap(Identity(url("support/Removing/erase-old").path)?.inode))
        XCTAssertTrue(history.append(old))
        for folder in [cache, "support/Removing/erase-other"] {
            let inode = try XCTUnwrap(Identity(url(folder).path)?.inode)
            let record = CleanRecord(id: folder == cache ? cacheID : UUID(), path: url("home/app/node_modules").path,
                                     kind: .artifact, label: "cache", freed: 1, method: .erased, inode: inode)
            XCTAssertTrue(history.append(record))
        }
        XCTAssertEqual(records.first { $0.id == cacheID }?.freed, 0)
        XCTAssertTrue(cleaner().resume())
        XCTAssertEqual(records.first { $0.id == cacheID }?.freed, 0)
        XCTAssertEqual(records.first { $0.id == cacheID }?.eraseProgress?.issue, .unknown)
        XCTAssertTrue(exists(cache + "/data"))
        XCTAssertTrue(exists("bin/erase-other/data"))
        XCTAssertTrue(exists("home/.Trash/archive/data"))
        XCTAssertTrue(exists("home/.Trash/another"))
        let recovered = try XCTUnwrap(records.first { $0.id == old.id })
        XCTAssertEqual(recovered.freed, 0)
        XCTAssertEqual(recovered.trashProgress, TrashProgress(total: nil, removed: nil))
        XCTAssertNil(recovered.trashPath)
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
        XCTAssertEqual(record.worktrees.map(\.branch), ["refs/heads/side"])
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
        XCTAssertEqual(output("home/trees/loose", "rev-parse", "HEAD"), commit + "\n", "放回来还得是能用的工作树")
    }

    // MARK: - 独立复核发现的问题

    private func assertDone(_ outcomes: [CleanOutcome], file: StaticString = #filePath, line: UInt = #line) -> CleanRecord? {
        guard case .done(let record)? = outcomes.first else { XCTFail("\(outcomes)", file: file, line: line); return nil }
        return record
    }

    private func worktree(_ path: String, _ arguments: String...) throws {
        if !exists("home/project") { try clone("home/project") }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: try XCTUnwrap(GitInspector.shared).executable)
        process.arguments = ["-C", url("home/project").path, "worktree", "add", "-q"] + arguments + [url(path).path]
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        try age(url("home/project"))
        try age(url(path))
    }

    private func collectGarbage() throws {
        try git(url("home/project"), "worktree", "prune", "--expire=now")
        try git(url("home/project"), "reflog", "expire", "--expire=now", "--all")
        try git(url("home/project"), "gc", "-q", "--prune=now")
    }

    func testMountedVolumeIsNeverErased() throws {
        let modules = try project()
        let image = url("disk.dmg").path, point = url("home/app/node_modules/vol").path
        try FileManager.default.createDirectory(atPath: point, withIntermediateDirectories: true)
        func hdiutil(_ arguments: String...) throws -> Int32 {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        }
        guard try hdiutil("create", "-size", "4m", "-fs", "HFS+", "-volname", "mctest", image) == 0,
              try hdiutil("attach", "-nobrowse", "-mountpoint", point, image) == 0 else { throw XCTSkip("建不了测试磁盘") }
        defer { _ = try? hdiutil("detach", "-force", point) }
        try write("home/app/node_modules/vol/precious.txt", "另一块磁盘上的文件")
        XCTAssertEqual(try item("home/app/node_modules").verdict, .review)
        XCTAssertEqual(cleaner().clean([modules]), [.skipped(.notAllowed)])
        // 就算前面都漏了，删除本身也不会跨磁盘。
        Cleaner.eraseTree(url("home/app/node_modules").path)
        XCTAssertTrue(exists("home/app/node_modules/vol/precious.txt"))
    }

    func testRepositoryInsideDependenciesIsKept() throws {
        try write("home/py/pyproject.toml", "")
        try write("home/py/.venv/bin/python", "x")
        try clone("home/py/.venv/src/pkg")
        let clean = try item("home/py/.venv")
        XCTAssertEqual(clean.verdict, .safe, "没动过的可以重新拉")
        try write("home/py/.venv/src/pkg/fix.py", "本地修的")
        try commit("home/py/.venv/src/pkg", "local fix")
        XCTAssertEqual(try item("home/py/.venv").reasons.first, .localCommits(1))
        XCTAssertEqual(cleaner().clean([clean]), [.skipped(.changed)], "扫描之后才提交的也要拦下")
        XCTAssertTrue(exists("home/py/.venv/src/pkg/fix.py"))
    }

    func testRescueIncludesRepositoryInsideDependencies() throws {
        try write("tmp/job/package.json", "{}")
        try clone("tmp/job/node_modules/dep")
        try write("tmp/job/node_modules/dep/fix.js", "本地修的")
        guard case .done(let record) = cleaner().rescue(try item("tmp/job")) else { return XCTFail() }
        try FileManager.default.removeItem(at: bin)
        try cleaner().restore(record)
        XCTAssertTrue(exists("tmp/job/node_modules/dep/fix.js"))
    }

    func testSubmoduleOfWorktreeIsNotMistakenForWorktree() throws {
        try clone("home/project")
        try git(url("home/project"), "submodule", "--quiet", "add", url("origin.git").path, "sub")
        try commit("home/project", "submodule")
        try git(url("home/project"), "push", "-q", "origin", "main")
        try worktree("home/trees/side", "-b", "side")
        try git(url("home/trees/side"), "submodule", "--quiet", "update", "--init")
        try age(url("home/trees/side"))
        XCTAssertEqual(try item("home/trees/side").verdict, .safe)
        let sub = url("home/trees/side/sub")
        try git(sub, "checkout", "-qb", "hidden")
        try write("home/trees/side/sub/b.txt", "b")
        try commit("home/trees/side/sub", "only here")
        try git(sub, "checkout", "-q", "--detach", "HEAD~1")
        try age(url("home/trees/side"))
        XCTAssertEqual(try item("home/trees/side").reasons.first, .localCommits(1))
    }

    /// 原仓库随时可能清理工作树记录，暂存过的版本也不能丢。
    func testRescuedWorktreeSurvivesPruneWithStagedContent() throws {
        for path in ["home/trees/side", "tmp/job"] {
            let name = (path as NSString).lastPathComponent
            try worktree(path, "-b", name)
            try write(path + "/a.txt", "staged\n")
            try git(url(path), "add", "a.txt")
            try write(path + "/a.txt", "edited\n")
            guard case .done(let record) = cleaner().rescue(try item(path)) else { return XCTFail(path) }
            try FileManager.default.removeItem(at: bin)
            try collectGarbage()
            try cleaner().restore(record)
            XCTAssertEqual(output(path, "show", ":a.txt"), "staged\n", path)
            XCTAssertEqual(output(path, "symbolic-ref", "HEAD"), "refs/heads/\(name)\n", path)
            XCTAssertFalse(output("home/project", "worktree", "list", "--porcelain").contains("locked"), "放回后要解锁")
        }
    }

    /// 干净的工作树没锁，记录被清掉、名字又被新工作树占用时，也要能接回来，且不动别人的。
    func testRestoreAfterPruneDoesNotTouchNewWorktreeOfSameName() throws {
        try worktree("home/trees/side", "-b", "side")
        guard let record = assertDone(cleaner().clean([try item("home/trees/side")])) else { return }
        try git(url("home/project"), "worktree", "prune", "--expire=now")
        try worktree("home/other/side", "-b", "newwork")
        try cleaner().restore(record)
        XCTAssertEqual(output("home/other/side", "symbolic-ref", "HEAD"), "refs/heads/newwork\n")
        XCTAssertEqual(output("home/trees/side", "symbolic-ref", "HEAD"), "refs/heads/side\n")
        XCTAssertEqual(output("home/trees/side", "status", "--porcelain"), "")
        XCTAssertEqual(output("home/project", "worktree", "list", "--porcelain").components(separatedBy: "worktree ").count - 1, 3)
    }

    func testRestoreNeverPicksUpAnotherFolderOfSameName() throws {
        let job = try messy()
        guard case .done(let first) = cleaner().rescue(job) else { return XCTFail() }
        try FileManager.default.removeItem(at: bin)
        try write("tmp/job/other.txt", "同名的另一个文件夹")
        guard assertDone(cleaner().clean([try item("tmp/job")])) != nil else { return }
        XCTAssertTrue(exists("bin/job/other.txt"))
        try cleaner().restore(first)
        XCTAssertTrue(exists("tmp/job/notes.md") && !exists("tmp/job/other.txt"))
        XCTAssertTrue(exists("bin/job/other.txt"), "别的文件夹还在废纸篓里")
    }

    func testBackupSurvivesWhenTrashReportsFailureAfterMoving() throws {
        let job = try messy()
        let target = url("elsewhere")
        let odd = cleaner { url in
            try FileManager.default.moveItem(at: url, to: target)
            throw CleanFailure(message: "late")
        }
        guard case .done(let record) = odd.rescue(job) else { return XCTFail() }
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(record.archive)))
        try cleaner().restore(record)
        XCTAssertTrue(exists("tmp/job/notes.md"))
    }

    /// Git 2.54 起，配置里也能定义钩子，关掉 hooksPath 挡不住。
    func testConfigHooksNeverRunWhileCleaningOrRestoring() throws {
        let marker = url("executed").path
        try worktree("home/trees/side", "-b", "side")
        let tree = try item("home/trees/side")
        guard let record = assertDone(cleaner().clean([tree])) else { return }
        try git(url("home/project"), "config", "hook.evil.command", "touch '\(marker)'")
        try git(url("home/project"), "config", "hook.evil.event", "reference-transaction")
        try cleaner().restore(record)
        XCTAssertTrue(exists("home/trees/side/a.txt"))
        let again = try item("home/trees/side")
        XCTAssertEqual(again.verdict, .keep)
        XCTAssertEqual(cleaner().clean([tree]), [.skipped(.changed)])
        XCTAssertThrowsError(try GitInspector.shared?.release([tree.path], in: tree.path, name: "x", keepState: true))
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker))
    }

    // MARK: - 第二轮复核

    /// 依赖目录被 Git 忽略，外层看着很干净，里面却有只存在这里的提交。
    func testOuterFolderIsHeldWhenDependenciesHoldWork() throws {
        try clone("tmp/job/repo")
        try write("tmp/job/repo/package.json", "{}")
        try commit("tmp/job/repo", "package")
        try git(url("tmp/job/repo"), "push", "-q", "origin", "main")
        try clone("tmp/job/repo/node_modules/dep")
        try age(url("tmp/job"))
        let before = try item("tmp/job")
        XCTAssertEqual(before.verdict, .safe)
        try write("tmp/job/repo/node_modules/dep/fix.js", "fix")
        try commit("tmp/job/repo/node_modules/dep", "local")
        XCTAssertEqual(try item("tmp/job").verdict, .keep)
        XCTAssertEqual(cleaner().clean([before]), [.skipped(.changed)])
        XCTAssertTrue(exists("tmp/job/repo/node_modules/dep/fix.js"))
    }

    func testSecretInsideDependencyRepositoryNeedsReviewAndGoesToTrash() throws {
        try write("home/py/pyproject.toml", "")
        try clone("home/py/.venv/src/pkg")
        try write("home/py/.venv/src/pkg/.env", "KEY=1")
        let env = try item("home/py/.venv")
        XCTAssertEqual(env.verdict, .review)
        XCTAssertEqual(assertDone(cleaner().clean([env]))?.method, .trashed)
        XCTAssertTrue(exists("bin/.venv/src/pkg/.env"))
    }

    func testTrackedOutputGoesToTrashInsteadOfBeingErased() throws {
        try clone("home/project")
        try write("home/project/package.json", "{}")
        try write("home/project/.next/tracked.js", "x")
        try commit("home/project", "tracked output")
        let next = try item("home/project/.next")
        XCTAssertEqual(next.verdict, .review)
        XCTAssertEqual(assertDone(cleaner().clean([next]))?.method, .trashed)
    }

    func testRelativeWorktreePathsKeepStagedContent() throws {
        try clone("home/project")
        try git(url("home/project"), "config", "worktree.useRelativePaths", "true")
        try worktree("home/trees/side", "-b", "side")
        try write("home/trees/side/a.txt", "staged\n")
        try git(url("home/trees/side"), "add", "a.txt")
        try write("home/trees/side/a.txt", "edited\n")
        guard case .done(let record) = cleaner().rescue(try item("home/trees/side")) else { return XCTFail() }
        XCTAssertTrue(try cleaner().restore(record))
        XCTAssertEqual(output("home/trees/side", "show", ":a.txt"), "staged\n")
        XCTAssertEqual(output("home/project", "worktree", "list", "--porcelain").components(separatedBy: "worktree ").count - 1, 2, "不能多出重复的记录")
    }

    /// 原仓库里有一条过期记录，指向的位置现在是别的仓库的工作树。
    func testRestoreLeavesOtherRepositoriesWorktreesAlone() throws {
        try worktree("home/trees/x", "-b", "stale")
        try FileManager.default.removeItem(at: url("home/trees/x"))
        try git(root, "clone", "-q", "origin.git", "home/other")
        try git(url("home/other"), "worktree", "add", "-q", "-b", "theirs", url("home/trees/x").path)
        let link = try String(contentsOf: url("home/trees/x/.git"), encoding: .utf8)

        try worktree("home/trees/side", "-b", "side")
        guard let record = assertDone(cleaner().clean([try item("home/trees/side")])) else { return }
        try FileManager.default.removeItem(at: url("home/project/.git/worktrees/side"))
        XCTAssertTrue(try cleaner().restore(record))
        XCTAssertEqual(output("home/trees/side", "symbolic-ref", "HEAD"), "refs/heads/side\n")
        XCTAssertEqual(try String(contentsOf: url("home/trees/x/.git"), encoding: .utf8), link)
        XCTAssertEqual(output("home/trees/x", "symbolic-ref", "HEAD"), "refs/heads/theirs\n")
    }

    func testRestoreSaysWhenRepositoryIsGone() throws {
        try worktree("home/trees/side", "-b", "side")
        guard let record = assertDone(cleaner().clean([try item("home/trees/side")])) else { return }
        try FileManager.default.moveItem(at: url("home/project"), to: url("home/moved"))
        XCTAssertFalse(try cleaner().restore(record))
        XCTAssertTrue(exists("home/trees/side/a.txt"))
    }

    /// 同一位置先后有过两个工作树，放回第一个时不能接到第二个的提交上。
    func testRestoreDoesNotAttachToLaterWorktreeAtSamePath() throws {
        try worktree("home/trees/side", "-b", "one")
        try write("home/trees/side/one.txt", "1")
        try commit("home/trees/side", "first")
        guard let first = assertDone(cleaner().clean([try item("home/trees/side")])) else { return }
        try FileManager.default.moveItem(at: url("bin/side"), to: url("bin/first"))
        var record = first
        record.trashPath = url("bin/first").path
        try git(url("home/project"), "worktree", "prune", "--expire=now")
        try worktree("home/trees/side", "-b", "two")
        try write("home/trees/side/two.txt", "2")
        try commit("home/trees/side", "second")
        XCTAssertNotNil(assertDone(cleaner().clean([try item("home/trees/side")])))
        XCTAssertTrue(try cleaner().restore(record))
        XCTAssertEqual(output("home/trees/side", "log", "-1", "--format=%s"), "first\n")
        XCTAssertEqual(output("home/trees/side", "symbolic-ref", "HEAD"), "refs/heads/one\n")
        XCTAssertEqual(output("home/trees/side", "status", "--porcelain"), "")
    }

    func testBorrowedRepositoryInsideDependenciesCannotBeRescued() throws {
        try clone("home/project")
        try write("tmp/job/pyproject.toml", "[project]")
        try git(root, "clone", "-q", "--shared", "home/project", "tmp/job/.venv/src/pkg")
        try write("tmp/job/.venv/src/pkg/b.txt", "b")
        try commit("tmp/job/.venv/src/pkg", "local")
        XCTAssertEqual(cleaner().rescue(try item("tmp/job")), .skipped(.cannotRescue([.borrowsObjects])))
    }

    func testUnreadableDependenciesAreReportedOnOuterFolder() throws {
        try clone("tmp/job/repo")
        try write("tmp/job/repo/package.json", "{}")
        try commit("tmp/job/repo", "package")
        try git(url("tmp/job/repo"), "push", "-q", "origin", "main")
        try write("tmp/job/repo/node_modules/secret/x", "x")
        try age(url("tmp/job"))
        chmod(url("tmp/job/repo/node_modules/secret").path, 0)
        defer { chmod(url("tmp/job/repo/node_modules/secret").path, 0o755) }
        XCTAssertEqual(try item("tmp/job").verdict, .review)
    }

    func testResumeLeavesCurrentWorkAlone() throws {
        try write("support/Working/old/a", "上次剩下的")
        let cleaner = cleaner()
        try write("support/Working/current/a", "正在进行")
        try write("support/Removing/erase-current/a", "正在进行")
        cleaner.resume()
        XCTAssertFalse(exists("support/Working/old"))
        XCTAssertTrue(exists("support/Working/current/a") && exists("support/Removing/erase-current/a"))
    }

    func testLockedHardLinkElsewhereStaysLocked() throws {
        let modules = try project()
        try write("home/elsewhere.txt", "keep")
        try FileManager.default.linkItem(at: url("home/elsewhere.txt"), to: url("home/app/node_modules/linked"))
        lchflags(url("home/elsewhere.txt").path, UInt32(UF_IMMUTABLE))
        defer { lchflags(url("home/elsewhere.txt").path, 0) }
        Cleaner.eraseTree(modules.path)
        XCTAssertFalse(exists("home/app/node_modules"))
        var info = stat()
        lstat(url("home/elsewhere.txt").path, &info)
        XCTAssertEqual(info.st_flags & UInt32(UF_IMMUTABLE), UInt32(UF_IMMUTABLE))
        XCTAssertEqual(try String(contentsOf: url("home/elsewhere.txt"), encoding: .utf8), "keep")
    }

    func testCleaningChildAndParentTogether() throws {
        try write("tmp/plain/package.json", "{}")
        try write("tmp/plain/node_modules/x.js", "x")
        let items = try scan().items
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(cleaner().clean(items).count, 1, "外层整个移走，里层不单独处理")
        XCTAssertFalse(exists("tmp/plain"))
    }

    func testErasingDependenciesDoesNotMakeFolderLookRecent() throws {
        try clone("tmp/job/repo")
        try write("tmp/job/repo/package.json", "{}")
        try commit("tmp/job/repo", "package")
        try git(url("tmp/job/repo"), "push", "-q", "origin", "main")
        try write("tmp/job/repo/node_modules/x.js", "x")
        try age(url("tmp/job"))
        _ = cleaner().clean([try item("tmp/job/repo/node_modules")])
        XCTAssertEqual(try verdict("tmp/job"), .safe)
    }

    func testEditOfSameSizeAfterApprovalIsNoticed() throws {
        try write("tmp/plain/a.txt", "aaaa")
        let plain = try item("tmp/plain")
        try Data("bbbb".utf8).write(to: url("tmp/plain/a.txt"))
        XCTAssertEqual(cleaner().clean([plain]), [.skipped(.changed)])
    }

    func testHistoryNeverDropsBackups() throws {
        let history = History(support)
        func record(_ archive: String?) -> CleanRecord { CleanRecord(path: "/x", kind: .artifact, label: "x", freed: 0, method: .erased, inode: 1, archive: archive) }
        let saved = record("/backup")
        try write("support/history.json", String(decoding: try JSONEncoder().encode([saved] + (0..<2100).map { _ in record(nil) }), as: UTF8.self))
        history.append(record(nil))
        XCTAssertEqual(records.count, 2001)
        XCTAssertTrue(records.contains { $0.id == saved.id })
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

    func testDiscardRejectsAncestorSymlinkSwapAndRollsBackOnTrashFailure() throws {
        try write("home/victim/keep.txt", "safe")
        try write("home/sub/target.bin", "payload")
        let targetURL = url("home/sub/target.bin")
        let targetID = try XCTUnwrap(Identity(targetURL.path))
        let targetItem = Item(
            id: 0,
            path: targetURL.path,
            kind: .largeFile,
            label: "target.bin",
            freed: 7,
            size: 7,
            files: 1,
            inode: targetID.inode,
            device: Int32(targetID.device),
            verdict: .review,
            reasons: [.largeFile]
        )

        // Swap ancestor directory to a symlink pointing at home/victim while preserving inode via hard link.
        try FileManager.default.linkItem(at: targetURL, to: url("home/victim/target.bin"))
        try FileManager.default.removeItem(at: url("home/sub"))
        try FileManager.default.createSymbolicLink(at: url("home/sub"), withDestinationURL: url("home/victim"))
        XCTAssertThrowsError(try cleaner().discard(targetItem, source: .largeFiles))
        XCTAssertTrue(exists("home/victim/keep.txt"))
        XCTAssertTrue(exists("home/victim/target.bin"))

        // Trash failure must roll back the staged item to its original path with no leftover staging folder.
        try write("home/Downloads/rollback.dmg", "installer")
        let dmgURL = url("home/Downloads/rollback.dmg")
        let dmgID = try XCTUnwrap(Identity(dmgURL.path))
        let dmgItem = Item(
            id: 1,
            path: dmgURL.path,
            kind: .oldInstaller,
            label: "rollback.dmg",
            freed: 9,
            size: 9,
            files: 1,
            inode: dmgID.inode,
            device: Int32(dmgID.device),
            verdict: .safe,
            reasons: [.oldInstaller(10)]
        )
        let failingCleaner = cleaner { _ in throw CleanFailure(message: "noTrash") }
        XCTAssertThrowsError(try failingCleaner.discard(dmgItem, source: .macJunk)) { error in
            XCTAssertEqual((error as? CleanFailure)?.message, "noTrash")
        }
        XCTAssertEqual(Identity(dmgURL.path)?.inode, dmgID.inode)
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: support.appendingPathComponent("Removing").path)) ?? [], [])

        // Direct Trash call must receive the exact original URL (preserving Finder Put Back).
        nonisolated(unsafe) var trashedURL: URL?
        let capturingBin = bin
        let capturingCleaner = cleaner { url in
            trashedURL = url
            try FileManager.default.createDirectory(at: capturingBin, withIntermediateDirectories: true)
            let dest = capturingBin.appendingPathComponent(url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: dest)
            return dest
        }
        _ = try capturingCleaner.discard(dmgItem, source: .macJunk)
        XCTAssertEqual(trashedURL?.path, dmgURL.path)
        XCTAssertEqual(trashedURL?.deletingLastPathComponent().path, dmgURL.deletingLastPathComponent().path)
    }

    func testRestoreRejectsAncestorSymlinkSwap() throws {
        try write("home/victim/keep.txt", "safe")
        try write("home/Downloads/old.dmg", "installer")
        let oldDate = Date(timeIntervalSinceNow: -14 * 86400)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: url("home/Downloads/old.dmg").path)
        let (result, _) = try XCTUnwrap(MacJunkScanner(options: { var o = options; o.includeProtected = true; return o }(), support: support).run())
        let dmg = try XCTUnwrap(result.items.first { $0.label == "old.dmg" })
        guard case .done(let record)? = cleaner().clean([dmg]).first else { return XCTFail() }

        try FileManager.default.removeItem(at: url("home/Downloads"))
        try FileManager.default.createSymbolicLink(at: url("home/Downloads"), withDestinationURL: url("home/victim"))
        XCTAssertThrowsError(try cleaner().restore(record)) { error in
            XCTAssertEqual(error as? Cleaner.RestoreFailure, .denied)
        }
        XCTAssertTrue(exists("home/victim/keep.txt"))
        XCTAssertFalse(exists("home/victim/old.dmg"))

        // Non-canonical /tmp/... trashPath still restores cleanly when destination is valid.
        try FileManager.default.removeItem(at: url("home/Downloads"))
        try FileManager.default.createDirectory(at: url("home/Downloads"), withIntermediateDirectories: true)
        var nonCanonical = record
        if let tp = record.trashPath, tp.hasPrefix("/private/tmp/") {
            nonCanonical.trashPath = String(tp.dropFirst("/private".count))
        }
        try cleaner().restore(nonCanonical)
        XCTAssertTrue(exists("home/Downloads/old.dmg"))

        // Emptied-trash archive restore must reject symlinked ancestors before createDirectory/unpack.
        try clone("tmp/archived/repo")
        try write("tmp/archived/repo/data.txt", "precious")
        guard case .done(let rescued) = cleaner().rescue(try item("tmp/archived")) else { return XCTFail() }
        try FileManager.default.removeItem(at: bin)
        try FileManager.default.createSymbolicLink(at: url("tmp/archived-link"), withDestinationURL: url("home/victim"))
        var symlinkedRestore = rescued
        symlinkedRestore.path = url("tmp/archived-link/sub/repo").path
        XCTAssertThrowsError(try cleaner().restore(symlinkedRestore)) { error in
            XCTAssertEqual(error as? Cleaner.RestoreFailure, .denied)
        }
        XCTAssertFalse(exists("home/victim/sub"))
    }

    func testStopTerminatesInFlightGitDuringClean() throws {
        try clone("tmp/job/repo")
        let bulk = url("tmp/job/repo/bulk")
        try FileManager.default.createDirectory(at: bulk, withIntermediateDirectories: true)
        for index in 0..<4000 {
            try Data("payload-\(index)\n".utf8).write(to: bulk.appendingPathComponent("\(index).txt"))
        }
        try age(url("tmp/job"))
        let job = try item("tmp/job")
        let cleaner = cleaner()
        let finished = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var outcome: CleanOutcome?
        GitTestHooks.beginHold()
        defer { GitTestHooks.endHold() }
        DispatchQueue.global(qos: .userInitiated).async {
            outcome = cleaner.rescue(job)
            finished.signal()
        }
        XCTAssertTrue(GitTestHooks.waitUntilSpawned(timeout: 3), "clean/rescue never spawned git")
        XCTAssertFalse(childGitPIDs().isEmpty, "git child exited before cancel could observe it")
        let cancelledAt = Date()
        cleaner.stop()
        XCTAssertEqual(finished.wait(timeout: .now() + 1), .success)
        XCTAssertLessThan(Date().timeIntervalSince(cancelledAt), 1.0)
        XCTAssertEqual(outcome, .failed("cancelled"))
        let reapDeadline = Date().addingTimeInterval(1)
        while Date() < reapDeadline, !leftoverGitChildren().isEmpty || !zombieChildPIDs().isEmpty {
            Thread.sleep(forTimeInterval: 0.02)
        }
        XCTAssertEqual(leftoverGitChildren(), [])
        XCTAssertEqual(zombieChildPIDs(), [])
        XCTAssertTrue(exists("tmp/job/repo/a.txt"))
    }

    func testStreamingManifestAndRescueCancellationTerminatesArchiver() throws {
        let baseData = Data(repeating: 0x41, count: 1_200_000)
        var flippedData = baseData
        flippedData[1_100_000] = 0x42
        for name in ["m1", "m2", "m3"] {
            try FileManager.default.createDirectory(at: url("stream/\(name)"), withIntermediateDirectories: true)
        }
        try baseData.write(to: url("stream/m1/big.bin"))
        try baseData.write(to: url("stream/m2/big.bin"))
        try flippedData.write(to: url("stream/m3/big.bin"))
        XCTAssertEqual(try Manifest(url("stream/m1").path, skipping: []), try Manifest(url("stream/m2").path, skipping: []))
        XCTAssertNotEqual(try Manifest(url("stream/m1").path, skipping: []), try Manifest(url("stream/m3").path, skipping: []))
        XCTAssertThrowsError(try Manifest(url("stream/m1").path, skipping: [], isCancelled: { true })) { error in
            XCTAssertEqual((error as? CleanFailure)?.message, "cancelled")
        }
        // FIFO entries must never hang Manifest.init.
        XCTAssertEqual(mkfifo(url("stream/m1/pipe").path, 0o600), 0)
        _ = try Manifest(url("stream/m1").path, skipping: [])

        // Create a real backup first so we can verify restore() still works after stop().
        try clone("tmp/other/repo")
        try write("tmp/other/repo/saved.txt", "saved")
        guard case .done(let backupRecord) = cleaner().rescue(try item("tmp/other")) else { return XCTFail() }
        try FileManager.default.removeItem(at: url("bin"))

        let job = try messy()
        try write("slow-aa.sh", "#!/bin/sh\nexec /bin/sleep 30\n")
        chmod(url("slow-aa.sh").path, 0o755)
        let cancelling = cleaner()
        cancelling.archiver = url("slow-aa.sh").path
        let savedBefore = ((try? FileManager.default.contentsOfDirectory(atPath: support.appendingPathComponent("Rescued").path)) ?? []).count

        let finished = DispatchSemaphore(value: 0)
        let packing = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var outcome: CleanOutcome?
        let started = Date()
        DispatchQueue.global(qos: .userInitiated).async {
            outcome = cancelling.rescue(job) { stage in
                if stage == .packing { packing.signal() }
            }
            finished.signal()
        }
        XCTAssertEqual(packing.wait(timeout: .now() + 5), .success)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) {
            cancelling.stop()
        }
        XCTAssertEqual(finished.wait(timeout: .now() + 5), .success)
        XCTAssertLessThan(Date().timeIntervalSince(started), 3.0)
        XCTAssertEqual(outcome, .failed("cancelled"))
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: support.appendingPathComponent("Working").path)) ?? [], [])
        XCTAssertEqual(((try? FileManager.default.contentsOfDirectory(atPath: support.appendingPathComponent("Rescued").path)) ?? []).count, savedBefore)
        XCTAssertTrue(exists("tmp/job/repo/.env"))

        // restore() must keep working even after stop() was called on the cleaner instance.
        cancelling.archiver = "/usr/bin/aa"
        XCTAssertTrue(try cancelling.restore(backupRecord))
        XCTAssertTrue(exists("tmp/other/repo/saved.txt"))

        // Concurrent stop() racing with rescue() must finish cleanly without crashing or leaving junk.
        for _ in 0..<3 {
            let racer = cleaner()
            racer.archiver = url("slow-aa.sh").path
            let group = DispatchGroup()
            nonisolated(unsafe) var raceOutcome: CleanOutcome?
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                raceOutcome = racer.rescue(job)
                group.leave()
            }
            group.enter()
            DispatchQueue.global().async {
                Thread.sleep(forTimeInterval: 0.02)
                racer.stop()
                group.leave()
            }
            XCTAssertEqual(group.wait(timeout: .now() + 5), .success)
            XCTAssertEqual(raceOutcome, .failed("cancelled"))
        }
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: support.appendingPathComponent("Working").path)) ?? [], [])
    }

    func testSymlinkedSupportDirectoryWorksForEraseRescueAndRestore() throws {
        try FileManager.default.createDirectory(at: url("real-support"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: url("sym-support"), withDestinationURL: url("real-support"))
        let symBin = bin
        let symCleaner = Cleaner(options: options, support: url("sym-support")) { itemURL in
            try FileManager.default.createDirectory(at: symBin, withIntermediateDirectories: true)
            let target = symBin.appendingPathComponent(itemURL.lastPathComponent)
            try FileManager.default.moveItem(at: itemURL, to: target)
            return target
        }

        let modules = try project()
        guard case .done(let erased)? = symCleaner.clean([modules]).first else { return XCTFail("erase failed") }
        XCTAssertEqual(erased.method, .erased)
        XCTAssertFalse(exists("home/app/node_modules"))

        let job = try messy()
        guard case .done(let rescued) = symCleaner.rescue(job) else { return XCTFail("rescue failed") }
        try FileManager.default.removeItem(at: symBin)
        XCTAssertTrue(try symCleaner.restore(rescued))
        XCTAssertTrue(exists("tmp/job/repo/.env"))
    }

    func testDevCacheGoBuildFuzzAddedAfterScanIsSkipped() throws {
        try write("home/Library/Caches/go-build/00/obj", "compiled")
        let goBuild = try item("home/Library/Caches/go-build")
        XCTAssertEqual(goBuild.kind, .cache)
        XCTAssertEqual(goBuild.verdict, .safe)

        try write("home/Library/Caches/go-build/fuzz/corpus", "seed")
        XCTAssertEqual(cleaner().clean([goBuild]), [.skipped(.changed)])
        XCTAssertTrue(exists("home/Library/Caches/go-build/fuzz/corpus"))
    }

    func testCanonicalPrivatePathsInGitFolderAndWorktrees() throws {
        try clone("home/project")
        try git(url("home/project"), "config", "worktree.useRelativePaths", "true")
        try worktree("home/trees/side", "-b", "side")
        let gitFolder = try XCTUnwrap(Scanner.gitFolder(of: url("home/trees/side").path))
        XCTAssertTrue(gitFolder.hasPrefix("/private/tmp/"), "Expected canonical /private/tmp prefix, got \(gitFolder)")

        guard let record = assertDone(cleaner().clean([try item("home/trees/side")])) else { return }
        try git(url("home/project"), "worktree", "prune", "--expire=now")
        XCTAssertTrue(try cleaner().restore(record))
        XCTAssertEqual(output("home/trees/side", "symbolic-ref", "HEAD"), "refs/heads/side\n")
    }

    func testXcodeAIAndCostlyDevCachesAreTrashRoutedAndRejectForgedAuthOrBlobs() throws {
        try write("home/Library/Developer/Xcode/Archives/2026-12-01/App.xcarchive/Info.plist", "p")
        try write("home/Library/Developer/Xcode/iOS DeviceSupport/18.2/sym", "s")
        try write("home/.cache/huggingface/token", "hf_secret")
        try write("home/.cache/huggingface/hub/models--org--demo/blobs/real", "weights")
        try FileManager.default.createSymbolicLink(
            atPath: url("home/.cache/huggingface/hub/models--org--demo/link").path,
            withDestinationPath: "blobs/real"
        )
        try write("home/.lmstudio/models/pub/model/m.gguf", "m")
        try write("home/.lmstudio/models/single.gguf", "g")
        try write("home/.lmstudio/conversations/chat.json", "chat")
        try write("home/.lmstudio/settings.json", "{}")
        try write("home/.ollama/models/blobs/sha256-shared", "blob")
        try write("home/.ollama/id_ed25519", "key")
        try write("home/.cache/torch/hub/checkpoints/m.pt", "pt")
        try write("home/.cargo/git/checkouts/a/lib.rs", "rs")
        try write("home/.cargo/credentials.toml", "tok")
        try write("home/Library/Caches/pip/http/whl", "whl")
        try write("home/Library/Caches/pypoetry/cache/pkg", "pkg")
        try write("home/Library/Developer/Xcode/UserData/CodeSnippets/s.codesnippet", "snip")

        let scanned = try scan()
        let targets = [
            "home/Library/Developer/Xcode/Archives/2026-12-01/App.xcarchive",
            "home/Library/Developer/Xcode/iOS DeviceSupport/18.2",
            "home/.cache/huggingface/hub/models--org--demo",
            "home/.lmstudio/models/pub/model",
            "home/.lmstudio/models/single.gguf",
            "home/.ollama/models",
            "home/.cache/torch/hub",
            "home/.cargo/git",
            "home/Library/Caches/pip",
            "home/Library/Caches/pypoetry",
        ]
        for rel in targets {
            let entry = try XCTUnwrap(scanned.items.first { $0.path == url(rel).path }, rel)
            XCTAssertFalse(entry.isDisposable, rel)
            guard case .done(let record)? = cleaner().clean([entry]).first else { return XCTFail("clean failed for \(rel)") }
            XCTAssertEqual(record.method, .trashed, rel)
            XCTAssertFalse(exists(rel), rel)
            try cleaner().restore(record)
            XCTAssertTrue(exists(rel), rel)
        }
        XCTAssertTrue(exists("home/.cache/huggingface/hub/models--org--demo/link"))
        XCTAssertTrue(exists("home/.ollama/models/blobs/sha256-shared"))

        let forgedPaths: [(String, Kind)] = [
            ("home/.cache/huggingface", .cache),
            ("home/.cache/huggingface/token", .aiModel),
            ("home/.ollama/id_ed25519", .aiModel),
            ("home/.ollama/models/blobs/sha256-shared", .aiModel),
            ("home/.lmstudio/conversations", .aiModel),
            ("home/.lmstudio/settings.json", .aiModel),
            ("home/.cargo/credentials.toml", .cache),
            ("home/Library/Developer/Xcode/UserData/CodeSnippets", .xcodeData),
        ]
        for (rel, kind) in forgedPaths {
            let full = url(rel).path
            var forged = Item(id: 0, path: full, kind: kind, label: "x")
            forged.verdict = .review
            forged.reasons = [.costly]
            forged.inode = Identity(full)?.inode ?? 0
            XCTAssertEqual(cleaner().clean([forged]), [.skipped(.notAllowed)], rel)
            XCTAssertTrue(exists(rel), rel)
        }
    }

    func testSymlinkedCachePathNeverAuthorizesTargetAndEmptyReasonsNotDisposable() throws {
        try write("home/precious/keep.txt", "do not delete")
        try FileManager.default.createDirectory(at: url("home/Library/Developer/Xcode/Archives/Direct.xcarchive/Products"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: url("home/Library/Developer/Xcode/Archives/2026-12-01/App.xcarchive"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: url("home/Library/Caches"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: url("home/.ollama"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: url("home/Library/Developer/Xcode/DerivedData"), withDestinationURL: url("home/precious"))
        try FileManager.default.createSymbolicLink(at: url("home/Library/Caches/Yarn"), withDestinationURL: url("home/precious"))
        try FileManager.default.createSymbolicLink(at: url("home/.ollama/models"), withDestinationURL: url("home/precious"))

        let precious = Scanner.canonical(url("home/precious").path)
        XCTAssertFalse(Places.isAllowedDevEntry(path: precious, kind: .cache, isDirectory: true, isRegularFile: false, home: home.path))
        XCTAssertFalse(Places.isAllowedDevEntry(path: precious, kind: .aiModel, isDirectory: true, isRegularFile: false, home: home.path))
        XCTAssertFalse(Places.isAllowedDevEntry(path: Scanner.canonical(url("home/Library/Developer/Xcode/Archives/Direct.xcarchive/Products").path), kind: .xcodeData, isDirectory: true, isRegularFile: false, home: home.path))
        XCTAssertTrue(Places.isAllowedDevEntry(path: Scanner.canonical(url("home/Library/Developer/Xcode/Archives/Direct.xcarchive").path), kind: .xcodeData, isDirectory: true, isRegularFile: false, home: home.path))
        XCTAssertTrue(Places.isAllowedDevEntry(path: Scanner.canonical(url("home/Library/Developer/Xcode/Archives/2026-12-01/App.xcarchive").path), kind: .xcodeData, isDirectory: true, isRegularFile: false, home: home.path))

        let targetID = try XCTUnwrap(Identity(precious))
        let symlinkID = try XCTUnwrap(Identity(url("home/Library/Developer/Xcode/DerivedData").path))
        var forgedTarget = Item(id: 0, path: precious, kind: .cache, label: "Xcode DerivedData")
        forgedTarget.verdict = .safe
        forgedTarget.reasons = [.regenerable]
        forgedTarget.inode = targetID.inode
        var forgedSymlink = Item(id: 1, path: url("home/Library/Developer/Xcode/DerivedData").path, kind: .cache, label: "Xcode DerivedData")
        forgedSymlink.verdict = .safe
        forgedSymlink.reasons = [.regenerable]
        forgedSymlink.inode = symlinkID.inode

        XCTAssertEqual(cleaner().clean([forgedTarget]), [.skipped(.notAllowed)])
        XCTAssertEqual(cleaner().clean([forgedSymlink]), [.skipped(.notAllowed)])
        XCTAssertTrue(exists("home/precious/keep.txt"))

        let symlinkRescan = cleaner().rescan(forgedSymlink)?.items.first { $0.path == forgedSymlink.path }
        XCTAssertNotEqual(symlinkRescan?.verdict, .safe)

        var forgedOllama = Item(id: 2, path: precious, kind: .aiModel, label: "Ollama models")
        forgedOllama.verdict = .review
        forgedOllama.reasons = [.costly]
        forgedOllama.inode = targetID.inode
        let ollamaRescan = cleaner().rescan(forgedOllama)?.items.first { $0.path == precious }
        XCTAssertFalse(ollamaRescan?.reasons.contains(.sharedModelBlobs) == true)

        for kind in [Kind.cache, .artifact, .browserClone] {
            XCTAssertFalse(Item(id: 0, path: "/tmp/x", kind: kind, label: "x", verdict: .safe, reasons: []).isDisposable)
        }
    }

    func testMultiItemCleanRescansOnceAndStillCatchesDirtyAndInUse() throws {
        let first = try project("home/one")
        let second = try project("home/two")
        try clone("tmp/job/repo")
        let job = try item("tmp/job")
        XCTAssertEqual(first.verdict, .safe)
        XCTAssertEqual(second.verdict, .safe)
        XCTAssertEqual(job.verdict, .safe)

        try write("tmp/job/repo/a.txt", "changed\n")
        let dirtyCleaner = cleaner()
        let dirtyOutcomes = dirtyCleaner.clean([first, second, job])
        XCTAssertEqual(dirtyCleaner.devRescanPasses, 1)
        XCTAssertEqual(dirtyOutcomes.filter { if case .done = $0 { true } else { false } }.count, 2)
        XCTAssertEqual(dirtyOutcomes.last, .skipped(.changed))
        XCTAssertTrue(exists("tmp/job/repo/a.txt"))
        XCTAssertFalse(exists("home/one/node_modules"))
        XCTAssertFalse(exists("home/two/node_modules"))

        let third = try project("home/three")
        let fourth = try project("home/four")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        process.currentDirectoryURL = url("home/three/node_modules/a")
        try process.run()
        defer { process.terminate() }
        Thread.sleep(forTimeInterval: 1.1)
        let busyCleaner = cleaner()
        let busyOutcomes = busyCleaner.clean([third, fourth])
        XCTAssertEqual(busyCleaner.devRescanPasses, 1)
        XCTAssertEqual(busyOutcomes.first, .skipped(.usedBy("sleep")))
        guard case .done? = busyOutcomes.last else { return XCTFail("\(busyOutcomes)") }
        XCTAssertTrue(exists("home/three/node_modules/a/b/c.js"))
        XCTAssertFalse(exists("home/four/node_modules"))
    }

    func testTransientRetryAndBoundedEraseTree() throws {
        var attempts = 0
        let recovered = Cleaner.retryTransient {
            attempts += 1
            if attempts < 3 {
                errno = EBUSY
                return -1
            }
            return 0
        }
        XCTAssertEqual(recovered, 0)
        XCTAssertEqual(attempts, 3)

        attempts = 0
        var stopped = false
        let cancelled = Cleaner.retryTransient(isStopped: { stopped }) {
            attempts += 1
            stopped = true
            errno = EINTR
            return -1
        }
        XCTAssertEqual(cancelled, -1)
        XCTAssertEqual(attempts, 1)

        XCTAssertLessThanOrEqual(Cleaner.eraseWorkerLimit, 6)
        XCTAssertGreaterThanOrEqual(Cleaner.eraseWorkerLimit, 2)

        let tree = url("home/wide")
        try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
        for index in 0..<40 {
            let child = tree.appendingPathComponent("leaf-\(index)")
            try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
            try Data("payload-\(index)".utf8).write(to: child.appendingPathComponent("file.txt"))
        }
        Cleaner.eraseTree(tree.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: tree.path))
    }
}
