@testable import CleanCore
import Foundation
import XCTest

final class BatchBZombieWorktreeTests: Fixture {
    private func setAge(_ target: URL, daysAgo: Double) throws {
        let stamp = Date(timeIntervalSinceNow: -daysAgo * 86_400)
        try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: target.path)
        guard let files = FileManager.default.enumerator(at: target, includingPropertiesForKeys: nil) else { return }
        for case let file as URL in files {
            try? FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: file.path)
        }
    }

    private func setHeadAge(_ worktreeURL: URL, daysAgo: Double) throws {
        let gitDir = try XCTUnwrap(Scanner.gitFolder(of: worktreeURL.path))
        let stamp = Date(timeIntervalSinceNow: -daysAgo * 86_400)
        try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: gitDir + "/HEAD")
    }

    private func makeGoneUpstreamWorktree(
        branch: String,
        treeRel: String,
        squashMerge: Bool = false,
        mergeIntoMain: Bool = true
    ) throws -> URL {
        try clone("home/demo-repo")
        let repo = url("home/demo-repo")
        let tree = url(treeRel)
        try git(repo, "worktree", "add", "-q", "-b", branch, tree.path)
        let content = "feature change for \(branch)\n"
        try write("\(treeRel)/feature.txt", content)
        try commit(treeRel, "feature commit \(branch)")
        try git(tree, "push", "-q", "-u", "origin", branch)

        if mergeIntoMain {
            if squashMerge {
                try write("seed/feature.txt", content)
                try commit("seed", "squash feature commit \(branch)")
                try git(url("seed"), "push", "-q", "origin", "main")
            } else {
                try git(url("seed"), "fetch", "-q", "origin", branch)
                try git(url("seed"), "merge", "--no-ff", "-q", "-m", "merge feature", "FETCH_HEAD")
                try git(url("seed"), "push", "-q", "origin", "main")
            }
        }

        // Delete remote branch to make upstream tracking report `[gone]`.
        try git(url("origin.git"), "branch", "-D", branch)
        try git(repo, "fetch", "--prune", "-q", "origin")
        try setAge(tree, daysAgo: 20)
        try setHeadAge(tree, daysAgo: 20)
        return tree
    }

    func testCleanWorktreeWithGoneUpstreamNormalAndSquashMergeIsZombie() throws {
        let tree = try makeGoneUpstreamWorktree(branch: "feat/webapp-merged", treeRel: "home/trees/webapp-merged-pr", squashMerge: false)
        let found = try item("home/trees/webapp-merged-pr")
        XCTAssertEqual(found.kind, .worktree)
        XCTAssertEqual(found.verdict, .safe)
        XCTAssertEqual(found.zombieWorktree, .upstreamGone)
        XCTAssertEqual(found.repositories.first?.upstreamGone, true)
        XCTAssertEqual(found.repositories.first?.hasUnpushedCommits, false)
        XCTAssertTrue(FileManager.default.fileExists(atPath: tree.path))
    }

    func testCleanWorktreeWithGoneUpstreamSquashMergeIsZombie() throws {
        _ = try makeGoneUpstreamWorktree(branch: "feat/webapp-squashed", treeRel: "home/trees/webapp-squashed-pr", squashMerge: true)
        let found = try item("home/trees/webapp-squashed-pr")
        XCTAssertEqual(found.kind, .worktree)
        XCTAssertEqual(found.verdict, .safe)
        XCTAssertEqual(found.zombieWorktree, .upstreamGone)
        XCTAssertEqual(found.repositories.first?.upstreamGone, true)
        XCTAssertEqual(found.repositories.first?.hasUnpushedCommits, false)
    }

    func testCleanWorktreeWithLiveUpstreamIsNotZombie() throws {
        try clone("home/demo-repo")
        try git(url("home/demo-repo"), "worktree", "add", "-q", "-b", "feat/live", url("home/trees/live-wt").path)
        try write("home/trees/live-wt/feature.txt", "live\n")
        try commit("home/trees/live-wt", "live commit")
        try git(url("home/trees/live-wt"), "push", "-q", "-u", "origin", "feat/live")
        try setAge(url("home/trees/live-wt"), daysAgo: 25)
        try setHeadAge(url("home/trees/live-wt"), daysAgo: 25)

        let found = try item("home/trees/live-wt")
        XCTAssertEqual(found.verdict, .safe)
        XCTAssertNil(found.zombieWorktree)
        XCTAssertEqual(found.repositories.first?.upstreamGone, false)
    }

    func testDetachedHeadStaleThresholdBoundaries() throws {
        try clone("home/demo-repo")
        let repo = url("home/demo-repo")
        let staleTree = url("home/trees/api-detached-exp")
        let freshTree = url("home/trees/api-detached-fresh")
        let headFreshTree = url("home/trees/api-detached-head-fresh")

        try git(repo, "worktree", "add", "-q", "--detach", staleTree.path)
        try setAge(staleTree, daysAgo: 20)
        try setHeadAge(staleTree, daysAgo: 20)

        try git(repo, "worktree", "add", "-q", "--detach", freshTree.path)
        try setAge(freshTree, daysAgo: 10)
        try setHeadAge(freshTree, daysAgo: 10)

        try git(repo, "worktree", "add", "-q", "--detach", headFreshTree.path)
        try setAge(headFreshTree, daysAgo: 20)
        try setHeadAge(headFreshTree, daysAgo: 5)

        let result = try scan()
        let staleItem = try XCTUnwrap(result.items.first { $0.path == staleTree.path })
        let freshItem = try XCTUnwrap(result.items.first { $0.path == freshTree.path })
        let headFreshItem = try XCTUnwrap(result.items.first { $0.path == headFreshTree.path })

        XCTAssertEqual(staleItem.verdict, .safe)
        XCTAssertEqual(staleItem.zombieWorktree, .staleDetachedHead(days: 20))
        XCTAssertEqual(staleItem.repositories.first?.detachedHead, true)

        XCTAssertEqual(freshItem.verdict, .safe)
        XCTAssertNil(freshItem.zombieWorktree)

        XCTAssertEqual(headFreshItem.verdict, .safe)
        XCTAssertNil(headFreshItem.zombieWorktree, "Recent HEAD mtime must prevent stale detached classification")

        // Exact 14 * 86_400 boundary check via Judge.
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        var linkedRepo = Repository(path: "/Users/demo/trees/boundary")
        linkedRepo.linked = true
        linkedRepo.remote = "github.com/demo/app"
        linkedRepo.detachedHead = true
        linkedRepo.headModified = now.addingTimeInterval(-14 * 86_400)
        linkedRepo.hasObservedStashes = false
        linkedRepo.hasUnpushedCommits = false
        let facts = Judge.Facts(kind: .worktree, repositories: [linkedRepo])
        XCTAssertNil(Judge.zombieWorktree(facts, modified: linkedRepo.headModified, now: now))

        linkedRepo.headModified = now.addingTimeInterval(-14 * 86_400 - 1)
        let overFacts = Judge.Facts(kind: .worktree, repositories: [linkedRepo])
        XCTAssertEqual(Judge.zombieWorktree(overFacts, modified: linkedRepo.headModified, now: now), .staleDetachedHead(days: 15))
    }

    func testDirtyUntrackedUnpushedStashHiddenLockedAndUnsafeConfigAreNeverZombie() throws {
        // Modified tracked file + [gone]
        let dirtyTree = try makeGoneUpstreamWorktree(branch: "feat/dirty", treeRel: "home/trees/dirty-wt")
        try write("home/trees/dirty-wt/a.txt", "modified\n")
        XCTAssertNil(try item("home/trees/dirty-wt").zombieWorktree)
        XCTAssertEqual(try verdict("home/trees/dirty-wt"), .keep)
        try FileManager.default.removeItem(at: dirtyTree)
        try git(url("home/demo-repo"), "worktree", "prune")
        try FileManager.default.removeItem(at: url("home/demo-repo"))

        // Untracked file + detached > 14d
        try clone("home/demo-repo")
        let untrackedTree = url("home/trees/untracked-wt")
        try git(url("home/demo-repo"), "worktree", "add", "-q", "--detach", untrackedTree.path)
        try write("home/trees/untracked-wt/notes.txt", "draft\n")
        try setAge(untrackedTree, daysAgo: 20)
        try setHeadAge(untrackedTree, daysAgo: 20)
        XCTAssertNil(try item("home/trees/untracked-wt").zombieWorktree)
        XCTAssertEqual(try verdict("home/trees/untracked-wt"), .keep)
        try FileManager.default.removeItem(at: url("home/demo-repo"))
        try FileManager.default.removeItem(at: untrackedTree)

        // Unpushed commit + [gone]
        let unpushedTree = try makeGoneUpstreamWorktree(branch: "feat/unpushed", treeRel: "home/trees/unpushed-wt", mergeIntoMain: false)
        let unpushedItem = try item("home/trees/unpushed-wt")
        XCTAssertNil(unpushedItem.zombieWorktree)
        XCTAssertEqual(unpushedItem.repositories.first?.hasUnpushedCommits, true)
        try FileManager.default.removeItem(at: unpushedTree)
        try FileManager.default.removeItem(at: url("home/demo-repo"))

        // Stash present + detached > 14d
        try clone("home/demo-repo")
        try write("home/demo-repo/a.txt", "stashed change\n")
        try git(url("home/demo-repo"), "stash", "-q")
        let stashTree = url("home/trees/stash-wt")
        try git(url("home/demo-repo"), "worktree", "add", "-q", "--detach", stashTree.path)
        try setAge(stashTree, daysAgo: 20)
        try setHeadAge(stashTree, daysAgo: 20)
        let stashItem = try item("home/trees/stash-wt")
        XCTAssertNil(stashItem.zombieWorktree)
        XCTAssertEqual(stashItem.repositories.first?.hasObservedStashes, true)
        try FileManager.default.removeItem(at: stashTree)
        try FileManager.default.removeItem(at: url("home/demo-repo"))

        // skip-worktree hidden change + detached > 14d
        try clone("home/demo-repo")
        let hiddenTree = url("home/trees/hidden-wt")
        try git(url("home/demo-repo"), "worktree", "add", "-q", "--detach", hiddenTree.path)
        try git(hiddenTree, "update-index", "--skip-worktree", "a.txt")
        try write("home/trees/hidden-wt/a.txt", "hidden local edit\n")
        try setAge(hiddenTree, daysAgo: 20)
        try setHeadAge(hiddenTree, daysAgo: 20)
        XCTAssertNil(try item("home/trees/hidden-wt").zombieWorktree)
        XCTAssertEqual(try verdict("home/trees/hidden-wt"), .keep)
        try FileManager.default.removeItem(at: hiddenTree)
        try FileManager.default.removeItem(at: url("home/demo-repo"))

        // Locked worktree + detached > 14d
        try clone("home/demo-repo")
        let lockedTree = url("home/trees/locked-wt")
        try git(url("home/demo-repo"), "worktree", "add", "-q", "--lock", "--detach", lockedTree.path)
        try setAge(lockedTree, daysAgo: 20)
        try setHeadAge(lockedTree, daysAgo: 20)
        let lockedItem = try item("home/trees/locked-wt")
        XCTAssertNil(lockedItem.zombieWorktree)
        XCTAssertTrue(lockedItem.reasons.contains(.locked))
        XCTAssertEqual(lockedItem.verdict, .review)
        try FileManager.default.removeItem(at: lockedTree)
        try FileManager.default.removeItem(at: url("home/demo-repo"))

        // Repo-local filter.* config blocks git execution safely
        try clone("home/demo-repo")
        let unsafeTree = url("home/trees/unsafe-wt")
        try git(url("home/demo-repo"), "worktree", "add", "-q", "--detach", unsafeTree.path)
        try git(url("home/demo-repo"), "config", "filter.demo.clean", "/usr/bin/false")
        try setAge(unsafeTree, daysAgo: 20)
        try setHeadAge(unsafeTree, daysAgo: 20)
        let unsafeItem = try item("home/trees/unsafe-wt")
        XCTAssertNil(unsafeItem.zombieWorktree)
        XCTAssertEqual(unsafeItem.verdict, .keep)
        XCTAssertTrue(unsafeItem.reasons.contains(.unchecked))
    }

    func testDirtyGoneWorktreeStillRescuesAndRestoresSafely() throws {
        let dirtyTree = try makeGoneUpstreamWorktree(branch: "feat/rescue-gone", treeRel: "home/trees/rescue-wt")
        try write("home/trees/rescue-wt/a.txt", "unsaved local work\n")
        let found = try item("home/trees/rescue-wt")
        XCTAssertEqual(found.verdict, .keep)
        XCTAssertNil(found.zombieWorktree)

        let support = url("support")
        let bin = url("bin")
        let cleaner = Cleaner(options: options, support: support) { file in
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            let dest = bin.appendingPathComponent(file.lastPathComponent)
            try FileManager.default.moveItem(at: file, to: dest)
            return dest
        }
        let outcome = cleaner.rescue(found)
        guard case .done(let record) = outcome else {
            return XCTFail("Expected rescue to succeed, got \(outcome)")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: dirtyTree.path))
        let reconnected = try cleaner.restore(record)
        XCTAssertTrue(reconnected)
        XCTAssertEqual(try String(contentsOf: dirtyTree.appendingPathComponent("a.txt"), encoding: .utf8), "unsaved local work\n")
    }

    func testLegacyItemAndRepositoryDecodeWithoutZombieFields() throws {
        let legacyRepoJSON = """
        {
          "path": "/Users/demo/trees/old",
          "linked": true,
          "remote": "github.com/demo/app",
          "modified": 0,
          "untracked": 0,
          "stashes": 0,
          "hidden": 0,
          "locked": false,
          "borrows": false,
          "localCommits": 0,
          "merged": false,
          "ignored": [],
          "worktrees": 0,
          "failed": false
        }
        """
        let decodedRepo = try JSONDecoder().decode(Repository.self, from: Data(legacyRepoJSON.utf8))
        XCTAssertNil(decodedRepo.upstreamGone)
        XCTAssertNil(decodedRepo.detachedHead)
        XCTAssertNil(decodedRepo.headModified)
        XCTAssertNil(decodedRepo.hasObservedStashes)
        XCTAssertNil(decodedRepo.hasUnpushedCommits)

        let legacyItemJSON = """
        {
          "id": 7,
          "path": "/Users/demo/trees/old",
          "kind": "worktree",
          "label": "old",
          "freed": 1000,
          "size": 1000,
          "files": 12,
          "inode": 42,
          "repositories": [],
          "verdict": "safe",
          "reasons": [{ "everythingPushed": {} }]
        }
        """
        let decodedItem = try JSONDecoder().decode(Item.self, from: Data(legacyItemJSON.utf8))
        XCTAssertNil(decodedItem.zombieWorktree)
        XCTAssertFalse(decodedItem.isZombieWorktree)
    }
}
