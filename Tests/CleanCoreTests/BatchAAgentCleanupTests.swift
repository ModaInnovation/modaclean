@testable import CleanCore
import Darwin
import Foundation
import XCTest

final class BatchAAgentCleanupTests: Fixture {
    private var bin: URL { root.appendingPathComponent("bin") }
    private var support: URL { root.appendingPathComponent("support") }
    private let fixedNow = Date(timeIntervalSince1970: 1_798_900_000) // 2027-01-02 UTC

    private func makeCleaner(runningApps: [RunningAppInfo]? = []) -> Cleaner {
        let bin = bin
        var opts = options
        opts.runningAppsOverride = runningApps
        return Cleaner(options: opts, support: support) { url in
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            let target = bin.appendingPathComponent("\(UUID().uuidString)-\(url.lastPathComponent)")
            try FileManager.default.moveItem(at: url, to: target)
            return target
        }
    }

    private func writeDated(_ rel: String, _ data: Data = Data(repeating: 0x42, count: 16_384), hoursAgo: Double) throws {
        let file = url(rel)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file)
        let date = Date(timeIntervalSinceNow: -hoursAgo * 3600)
        try setMtimeRecursive(file, to: date)
    }

    private func setMtimeRecursive(_ target: URL, to date: Date) throws {
        let sec = Int(date.timeIntervalSince1970)
        var times = [timespec(tv_sec: sec, tv_nsec: 0), timespec(tv_sec: sec, tv_nsec: 0)]
        utimensat(AT_FDCWD, target.path, &times, AT_SYMLINK_NOFOLLOW)
        guard let enumerator = FileManager.default.enumerator(at: target, includingPropertiesForKeys: nil) else { return }
        for case let child as URL in enumerator {
            utimensat(AT_FDCWD, child.path, &times, AT_SYMLINK_NOFOLLOW)
        }
    }

    private func setMtime(_ rel: String, hoursAgo: Double) throws {
        let date = Date(timeIntervalSinceNow: -hoursAgo * 3600)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url(rel).path)
    }

    private func currentYearString() -> String {
        String(Calendar.current.component(.year, from: Date()))
    }

    private func pastYearString() -> String {
        String(Calendar.current.component(.year, from: Date()) - 1)
    }

    // MARK: - SafetyPolicy Controlled Subpath Whitelist

    func testSafetyPolicyKeepsApplicationSupportBlockedAndValidatesControlledSubpaths() throws {
        let appSupport = url("home/Library/Application Support").path
        XCTAssertTrue(SafetyPolicy.protectedHomeRelativePaths.contains("Library/Application Support"))
        XCTAssertTrue(SafetyPolicy.isDeniedPath(appSupport, home: home.path, support: support.path))
        XCTAssertTrue(SafetyPolicy.isDeniedPath(appSupport + "/SomeApp/data", home: home.path, support: support.path))
        XCTAssertTrue(SafetyPolicy.isForbiddenCustomFolder(appSupport, home: home.path, support: support.path))

        let arbitrary = url("home/Library/Application Support/SomeApp/cache")
        try FileManager.default.createDirectory(at: arbitrary, withIntermediateDirectories: true)
        XCTAssertEqual(
            SafetyPolicy.validateControlledSubpath(arbitrary.path, home: home.path, support: support.path),
            .failure(.notWhitelisted)
        )

        // All approved directory & file targets pass validation.
        let pastYear = pastYearString()
        let approvedDirs: [(String, SafetyPolicy.ControlledSubpathTarget)] = [
            ("home/Library/Application Support/orca/agy-sessions/s1/brain/c1/scratch", .orcaScratch),
            ("home/Library/Logs/com.openai.codex/\(pastYear)", .codexPastYearLog),
            ("home/Library/Caches/com.openai.codex/org.sparkle-project.Sparkle", .codexSparkleCache),
            ("home/.codex/packages/app-server-daemon/releases/0.10.0", .codexDaemonRelease),
            ("home/.codex/archived_sessions", .codexArchivedSessions),
            ("home/Library/Application Support/LarkShell/update/update.noindex", .larkShellUpdateNoindex),
            ("home/Library/Application Support/LarkShell/update/update_downloading", .larkShellUpdateDownloading),
            ("home/Library/Application Support/LarkInternational/update/update.noindex", .larkInternationalUpdateNoindex),
            ("home/Library/Application Support/LarkInternational/update/update_downloading", .larkInternationalUpdateDownloading),
            ("home/Library/Application Support/com.docker.install/in_progress", .dockerInstallInProgress),
        ]
        for (rel, target) in approvedDirs {
            try FileManager.default.createDirectory(at: url(rel), withIntermediateDirectories: true)
            let result = SafetyPolicy.validateControlledSubpath(url(rel).path, home: home.path, support: support.path)
            XCTAssertEqual(try? result.get().target, target, rel)
            // Underlying isDeniedPath remains true for Application Support subpaths.
            if rel.contains("Library/Application Support") {
                XCTAssertTrue(SafetyPolicy.isDeniedPath(url(rel).path, home: home.path, support: support.path), rel)
            }
        }

        let taskLog = url("home/Library/Application Support/orca/agy-sessions/s1/brain/c1/.system_generated/tasks/run.log")
        let stepOut = url("home/Library/Application Support/orca/agy-sessions/s1/brain/c1/.system_generated/steps/42/output.txt")
        try writeDated("home/Library/Application Support/orca/agy-sessions/s1/brain/c1/.system_generated/tasks/run.log", hoursAgo: 72)
        try writeDated("home/Library/Application Support/orca/agy-sessions/s1/brain/c1/.system_generated/steps/42/output.txt", hoursAgo: 72)
        XCTAssertEqual(try? SafetyPolicy.validateControlledSubpath(taskLog.path, home: home.path, support: support.path).get().target, .orcaTaskLog)
        XCTAssertEqual(try? SafetyPolicy.validateControlledSubpath(stepOut.path, home: home.path, support: support.path).get().target, .orcaStepOutput)

        // `/tmp/...` vs `/private/tmp/...` normalization remains safe without stripping `/private`.
        XCTAssertTrue(taskLog.path.hasPrefix("/private/tmp/"))
        let unprefixed = String(taskLog.path.dropFirst("/private".count))
        XCTAssertEqual(try? SafetyPolicy.validateControlledSubpath(unprefixed, home: home.path, support: support.path).get().target, .orcaTaskLog)

        // Cross-device rejection via comparator hook.
        XCTAssertEqual(
            SafetyPolicy.validateControlledSubpath(
                taskLog.path,
                home: home.path,
                support: support.path,
                deviceComparator: { _, _ in false }
            ),
            .failure(.crossDevice)
        )

        // Parent update/, darwin-updater, update.task, and com.docker.install parent are never whitelisted.
        for forbidden in [
            "home/Library/Application Support/LarkShell/update",
            "home/Library/Application Support/LarkShell/update/darwin-updater",
            "home/Library/Application Support/LarkShell/update/update.task",
            "home/Library/Application Support/LarkInternational/update",
            "home/Library/Application Support/com.docker.install",
            "home/Library/Logs/com.openai.codex/\(currentYearString())",
            "home/Library/Logs/com.openai.codex",
            "home/.codex/sessions",
        ] {
            XCTAssertNil(SafetyPolicy.matchingControlledRule(for: url(forbidden).path, home: home.path, support: support.path), forbidden)
        }
    }

    func testSafetyPolicyRejectsSymlinkAncestorAndLeafSymlink() throws {
        let external = root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: external, withIntermediateDirectories: true)

        // Ancestor symlink inside Application Support.
        let orcaRoot = url("home/Library/Application Support/orca")
        try FileManager.default.createDirectory(at: orcaRoot, withIntermediateDirectories: true)
        let symlinkedSessions = orcaRoot.appendingPathComponent("agy-sessions")
        try FileManager.default.createSymbolicLink(at: symlinkedSessions, withDestinationURL: external)
        let throughAncestor = symlinkedSessions.appendingPathComponent("s1/brain/c1/scratch").path
        XCTAssertEqual(
            SafetyPolicy.validateControlledSubpath(throughAncestor, home: home.path, support: support.path),
            .failure(.symlinkEscape)
        )

        // Leaf symlink at approved path.
        let dockerParent = url("home/Library/Application Support/com.docker.install")
        try FileManager.default.createDirectory(at: dockerParent, withIntermediateDirectories: true)
        let leafLink = dockerParent.appendingPathComponent("in_progress")
        try FileManager.default.createSymbolicLink(at: leafLink, withDestinationURL: external)
        XCTAssertEqual(
            SafetyPolicy.validateControlledSubpath(leafLink.path, home: home.path, support: support.path),
            .failure(.symlinkEscape)
        )
    }

    // MARK: - Extension Hard-Deny & Archived Sessions Boundary

    func testHardExtensionDenyInScannerCleanerAndArchivedSessionsBoundary() throws {
        // Case-insensitive helper assertions.
        for ext in [".db", ".DB", ".sqlite", ".SQLITE", ".sqlite-wal", ".SQLITE-SHM"] {
            XCTAssertTrue(SafetyPolicy.hasDeniedAgentExtension("state\(ext)", allowArchivedJSONL: false), ext)
            XCTAssertTrue(SafetyPolicy.hasDeniedAgentExtension("state\(ext)", allowArchivedJSONL: true), ext)
        }
        XCTAssertTrue(SafetyPolicy.hasDeniedAgentExtension("chat.JSONL", allowArchivedJSONL: false))
        XCTAssertFalse(SafetyPolicy.hasDeniedAgentExtension("chat.JSONL", allowArchivedJSONL: true))

        // Scratch dir containing a `.db` or `.jsonl` must be skipped by scanner.
        try writeDated("home/Library/Application Support/orca/agy-sessions/s1/brain/bad-db/scratch/state.SQLITE", hoursAgo: 72)
        try writeDated("home/Library/Application Support/orca/agy-sessions/s1/brain/bad-jsonl/scratch/trace.jsonl", hoursAgo: 72)
        try writeDated("home/Library/Application Support/orca/agy-sessions/s1/brain/clean/scratch/temp.txt", hoursAgo: 72)
        try setMtime("home/Library/Application Support/orca/agy-sessions/s1/brain/bad-db/scratch", hoursAgo: 72)
        try setMtime("home/Library/Application Support/orca/agy-sessions/s1/brain/bad-jsonl/scratch", hoursAgo: 72)
        try setMtime("home/Library/Application Support/orca/agy-sessions/s1/brain/clean/scratch", hoursAgo: 72)

        // Archived sessions with only .jsonl is surfaced as opt-in `.review` (Trash-only).
        try writeDated("home/.codex/archived_sessions/old-session.jsonl", hoursAgo: 96)
        try setMtime("home/.codex/archived_sessions", hoursAgo: 96)

        var opts = options
        opts.runningAppsOverride = []
        let scanner = AgentJunkScanner(options: opts, support: support, oversizedLogBytes: 1_000, sqliteAdvisoryBytes: 1_000_000)
        let result = try XCTUnwrap(scanner.run())

        XCTAssertFalse(result.items.contains { $0.path.contains("bad-db") })
        XCTAssertFalse(result.items.contains { $0.path.contains("bad-jsonl") })
        let cleanScratch = try XCTUnwrap(result.items.first { $0.path.contains("/clean/scratch") })
        XCTAssertEqual(cleanScratch.verdict, .safe)
        XCTAssertFalse(cleanScratch.isDisposable)

        let archived = try XCTUnwrap(result.items.first { $0.path.hasSuffix("/.codex/archived_sessions") })
        XCTAssertEqual(archived.verdict, .review)
        XCTAssertEqual(archived.reasons, [.codexArchivedSessions])
        XCTAssertFalse(archived.isDisposable)

        // Planting a `.db` inside clean scratch after scan causes Cleaner to refuse `.notAllowed`.
        try writeDated("home/Library/Application Support/orca/agy-sessions/s1/brain/clean/scratch/injected.db", hoursAgo: 96)
        XCTAssertEqual(makeCleaner().clean([cleanScratch]), [.skipped(.notAllowed)])
        XCTAssertTrue(FileManager.default.fileExists(atPath: cleanScratch.path))

        // Forging `.safe` verdict on archived_sessions is refused.
        var forgedArchived = archived
        forgedArchived.verdict = .safe
        XCTAssertEqual(makeCleaner().clean([forgedArchived]), [.skipped(.notAllowed)])

        // Cleaning valid `.review` archived_sessions moves it to Trash (reversible via restore).
        guard case .done(let record)? = makeCleaner().clean([archived]).first else { return XCTFail("expected archived_sessions trash") }
        XCTAssertEqual(record.method, .trashed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: archived.path))
        try makeCleaner().restore(record)
        XCTAssertTrue(FileManager.default.fileExists(atPath: archived.path + "/old-session.jsonl"))

        // Planting `.sqlite-wal` inside archived_sessions causes Cleaner to refuse `.notAllowed`.
        let freshArchived = try XCTUnwrap(AgentJunkScanner(options: opts, support: support).run()?.items.first { $0.path.hasSuffix("/.codex/archived_sessions") })
        try writeDated("home/.codex/archived_sessions/leaked.sqlite-wal", hoursAgo: 96)
        XCTAssertEqual(makeCleaner().clean([freshArchived]), [.skipped(.notAllowed)])
    }

    // MARK: - Recursive Max mtime Guard

    func testRecursiveMaxMtimeProtectsOldParentWithFreshNestedChild() throws {
        let scratchRel = "home/Library/Application Support/orca/agy-sessions/s1/brain/c1/scratch"
        try writeDated("\(scratchRel)/nested/deep/recent.txt", hoursAgo: 1)
        try writeDated("\(scratchRel)/old.txt", hoursAgo: 120)
        // Force parent directory timestamp to be 30 days old while nested child is 1 hour old.
        try setMtime("\(scratchRel)/nested/deep", hoursAgo: 720)
        try setMtime("\(scratchRel)/nested", hoursAgo: 720)
        try setMtime(scratchRel, hoursAgo: 720)

        var opts = options
        opts.runningAppsOverride = []
        let first = try XCTUnwrap(AgentJunkScanner(options: opts, support: support).run())
        let item = try XCTUnwrap(first.items.first { $0.path.hasSuffix("/scratch") })
        XCTAssertEqual(item.verdict, .inUse)
        XCTAssertEqual(makeCleaner().clean([item]), [.skipped(.notAllowed)])

        // Age all descendants past 48h -> `.safe` and cleanable to Trash.
        try setMtimeRecursive(url(scratchRel), to: Date(timeIntervalSinceNow: -72 * 3600))
        let second = try XCTUnwrap(AgentJunkScanner(options: opts, support: support).run())
        let safeItem = try XCTUnwrap(second.items.first { $0.path.hasSuffix("/scratch") })
        XCTAssertEqual(safeItem.verdict, .safe)
        guard case .done(let rec)? = makeCleaner().clean([safeItem]).first else { return XCTFail("expected trash") }
        XCTAssertEqual(rec.method, .trashed)
    }

    // MARK: - Lark Dual-Client & Docker Installer Updater Residuals

    func testLarkDualClientHardProtectionAndClientIsolation() throws {
        try writeDated("home/Library/Application Support/LarkShell/update/update.noindex/pkg.bin", hoursAgo: 72)
        try writeDated("home/Library/Application Support/LarkShell/update/update_downloading/part.bin", hoursAgo: 72)
        try writeDated("home/Library/Application Support/LarkShell/update/darwin-updater", hoursAgo: 72)
        try writeDated("home/Library/Application Support/LarkShell/update/update.task", hoursAgo: 72)
        try writeDated("home/Library/Application Support/LarkInternational/update/update.noindex/pkg.bin", hoursAgo: 72)
        try writeDated("home/Library/Application Support/LarkInternational/update/update_downloading/part.bin", hoursAgo: 72)
        for rel in [
            "home/Library/Application Support/LarkShell/update/update.noindex",
            "home/Library/Application Support/LarkShell/update/update_downloading",
            "home/Library/Application Support/LarkInternational/update/update.noindex",
            "home/Library/Application Support/LarkInternational/update/update_downloading",
        ] {
            try setMtime(rel, hoursAgo: 72)
        }

        // Running com.electron.lark blocks LarkShell only; LarkInternational remains `.safe`.
        var opts = options
        opts.runningAppsOverride = [RunningAppInfo(name: "Feishu", bundleIdentifier: "com.electron.lark")]
        let junk = try XCTUnwrap(MacJunkScanner(options: opts, support: support).run()).result
        let larkShellNoindex = try XCTUnwrap(junk.items.first { $0.path.hasSuffix("LarkShell/update/update.noindex") })
        let larkIntlNoindex = try XCTUnwrap(junk.items.first { $0.path.hasSuffix("LarkInternational/update/update.noindex") })
        XCTAssertEqual(larkShellNoindex.verdict, .inUse)
        XCTAssertEqual(larkIntlNoindex.verdict, .safe)
        XCTAssertFalse(junk.items.contains { $0.path.hasSuffix("/update") || $0.path.contains("darwin-updater") || $0.path.contains("update.task") })

        // Running com.larksuite.larkApp blocks LarkInternational only; LarkShell becomes `.safe`.
        opts.runningAppsOverride = [RunningAppInfo(name: "Lark", bundleIdentifier: "com.larksuite.larkApp")]
        let junk2 = try XCTUnwrap(MacJunkScanner(options: opts, support: support).run()).result
        XCTAssertEqual(junk2.items.first { $0.path.hasSuffix("LarkShell/update/update.noindex") }?.verdict, .safe)
        XCTAssertEqual(junk2.items.first { $0.path.hasSuffix("LarkInternational/update/update.noindex") }?.verdict, .inUse)

        // Forged parent `update/`, `darwin-updater`, and `update.task` are always refused.
        let c = makeCleaner(runningApps: [])
        for rel in [
            "home/Library/Application Support/LarkShell/update",
            "home/Library/Application Support/LarkShell/update/darwin-updater",
            "home/Library/Application Support/LarkShell/update/update.task",
        ] {
            let p = url(rel).path
            var forged = Item(id: 0, path: p, kind: .updaterResidual, label: "forged", verdict: .safe, reasons: [.updaterResidual])
            forged.inode = Identity(p)?.inode ?? 0
            XCTAssertEqual(c.clean([forged]), [.skipped(.notAllowed)], rel)
            XCTAssertTrue(FileManager.default.fileExists(atPath: p))
        }

        // Planting darwin-updater inside update.noindex makes Cleaner refuse it.
        let target = try XCTUnwrap(junk2.items.first { $0.path.hasSuffix("LarkShell/update/update.noindex") })
        try writeDated("home/Library/Application Support/LarkShell/update/update.noindex/darwin-updater", hoursAgo: 96)
        XCTAssertEqual(c.clean([target]), [.skipped(.notAllowed)])
    }

    func testDockerInstallerInProgressAgeAndRunningGuard() throws {
        let rel = "home/Library/Application Support/com.docker.install/in_progress"
        try writeDated("\(rel)/nested/payload.dmg", hoursAgo: 12)
        try setMtime("\(rel)/nested", hoursAgo: 72)
        try setMtime(rel, hoursAgo: 72)

        // Nested child < 24h -> `.inUse` even with old parent dir.
        var opts = options
        opts.runningAppsOverride = []
        let freshScan = try XCTUnwrap(MacJunkScanner(options: opts, support: support).run()).result
        let freshItem = try XCTUnwrap(freshScan.items.first { $0.path.hasSuffix("com.docker.install/in_progress") })
        XCTAssertEqual(freshItem.verdict, .inUse)

        // Age > 24h + running Docker installer -> `.inUse`.
        try setMtimeRecursive(url(rel), to: Date(timeIntervalSinceNow: -30 * 3600))
        opts.runningAppsOverride = [RunningAppInfo(name: "Docker Desktop Installer", bundleIdentifier: "com.docker.install")]
        let busyScan = try XCTUnwrap(MacJunkScanner(options: opts, support: support).run()).result
        XCTAssertEqual(busyScan.items.first { $0.path.hasSuffix("com.docker.install/in_progress") }?.verdict, .inUse)

        // Idle com.docker.docker daemon does NOT block `in_progress`.
        opts.runningAppsOverride = [RunningAppInfo(name: "Docker Desktop", bundleIdentifier: "com.docker.docker")]
        let readyScan = try XCTUnwrap(MacJunkScanner(options: opts, support: support).run()).result
        let readyItem = try XCTUnwrap(readyScan.items.first { $0.path.hasSuffix("com.docker.install/in_progress") })
        XCTAssertEqual(readyItem.verdict, .safe)

        guard case .done(let rec)? = makeCleaner(runningApps: opts.runningAppsOverride).clean([readyItem]).first else {
            return XCTFail("expected docker in_progress trash")
        }
        XCTAssertEqual(rec.method, .trashed)
    }

    // MARK: - AgentJunkScanner Coverage

    func testOrcaOversizedLogsAndCodexSplitDaemonAndReadOnlySQLite() throws {
        // Verify public production default thresholds.
        XCTAssertEqual(AgentJunkScanner.defaultMinimumAge, 48 * 3600)
        XCTAssertEqual(AgentJunkScanner.defaultOversizedLogBytes, 50_000_000)
        XCTAssertEqual(AgentJunkScanner.defaultSQLiteAdvisoryBytes, 500_000_000)

        let big = Data(repeating: 0x41, count: 65_536)
        let small = Data(repeating: 0x42, count: 4_096)
        try writeDated("home/Library/Application Support/orca/agy-sessions/s1/brain/c1/.system_generated/tasks/big.log", big, hoursAgo: 72)
        try writeDated("home/Library/Application Support/orca/agy-sessions/s1/brain/c1/.system_generated/tasks/small.log", small, hoursAgo: 72)
        try writeDated("home/Library/Application Support/orca/agy-sessions/s1/brain/c1/tasks/direct.log", big, hoursAgo: 72)
        try writeDated("home/Library/Application Support/orca/agy-sessions/s1/brain/c1/.system_generated/steps/7/output.txt", big, hoursAgo: 72)
        try writeDated("home/Library/Application Support/orca/agy-sessions/s1/brain/c1/steps/8/output.txt", big, hoursAgo: 72)
        try writeDated("home/Library/Application Support/orca/agy-sessions/s1/brain/c1/.system_generated/tasks/transcript.jsonl", big, hoursAgo: 72)

        // Codex logs: past-year vs current-year + Sparkle cache.
        let pastYear = pastYearString()
        let currentYear = currentYearString()
        try writeDated("home/Library/Logs/com.openai.codex/\(pastYear)/old.log", big, hoursAgo: 72)
        try writeDated("home/Library/Logs/com.openai.codex/\(currentYear)/now.log", big, hoursAgo: 72)
        try setMtime("home/Library/Logs/com.openai.codex/\(pastYear)", hoursAgo: 72)
        try setMtime("home/Library/Logs/com.openai.codex/\(currentYear)", hoursAgo: 72)
        try writeDated("home/Library/Caches/com.openai.codex/org.sparkle-project.Sparkle/update.zip", big, hoursAgo: 72)
        try setMtime("home/Library/Caches/com.openai.codex/org.sparkle-project.Sparkle", hoursAgo: 72)
        try writeDated("home/Library/Caches/com.openai.codex/other/data.bin", big, hoursAgo: 72)

        // Codex daemon releases: semver ordering keeps 0.10.0 over 0.9.9 and 0.2.0.
        try writeDated("home/.codex/packages/app-server-daemon/releases/0.10.0/bin", big, hoursAgo: 120)
        try writeDated("home/.codex/packages/app-server-daemon/releases/0.9.9/bin", big, hoursAgo: 72)
        try writeDated("home/.codex/packages/app-server-daemon/releases/0.2.0/bin", big, hoursAgo: 72)
        try setMtime("home/.codex/packages/app-server-daemon/releases/0.10.0", hoursAgo: 120)
        try setMtime("home/.codex/packages/app-server-daemon/releases/0.9.9", hoursAgo: 72)
        try setMtime("home/.codex/packages/app-server-daemon/releases/0.2.0", hoursAgo: 72)

        // Read-only SQLite advisory (sqlite + wal + shm).
        try writeDated("home/.codex/thread_history_1.sqlite", big, hoursAgo: 200)
        try writeDated("home/.codex/thread_history_1.sqlite-wal", small, hoursAgo: 200)
        try writeDated("home/.codex/thread_history_1.sqlite-shm", small, hoursAgo: 200)

        var opts = options
        opts.runningAppsOverride = [RunningAppInfo(name: "Codex", bundleIdentifier: "com.openai.codex")]
        opts.largeMinBytes = 10_000

        // Run AgentJunkScanner with reduced test thresholds for fast fixture sizes.
        let agentResult = try XCTUnwrap(
            AgentJunkScanner(options: opts, support: support, oversizedLogBytes: 32_768, sqliteAdvisoryBytes: 60_000).run()
        )
        XCTAssertTrue(agentResult.items.contains { $0.path.hasSuffix("tasks/big.log") })
        XCTAssertFalse(agentResult.items.contains { $0.path.hasSuffix("tasks/small.log") })
        XCTAssertTrue(agentResult.items.contains { $0.path.hasSuffix("tasks/direct.log") })
        XCTAssertTrue(agentResult.items.contains { $0.path.hasSuffix("steps/7/output.txt") })
        XCTAssertTrue(agentResult.items.contains { $0.path.hasSuffix("steps/8/output.txt") })
        XCTAssertFalse(agentResult.items.contains { $0.path.hasSuffix("transcript.jsonl") })

        // Past-year Codex log is `.safe` even while Codex is running!
        let pastLogItem = try XCTUnwrap(agentResult.items.first { $0.path.hasSuffix("/\(pastYear)") })
        XCTAssertEqual(pastLogItem.verdict, .safe)

        // Daemon releases keep newest (0.10.0), emit 0.9.9 and 0.2.0 as `.safe`.
        XCTAssertFalse(agentResult.items.contains { $0.path.hasSuffix("/0.10.0") })
        XCTAssertTrue(agentResult.items.contains { $0.path.hasSuffix("/0.9.9") && $0.verdict == .safe })
        XCTAssertTrue(agentResult.items.contains { $0.path.hasSuffix("/0.2.0") && $0.verdict == .safe })

        // Read-only advisory sums sqlite + wal + shm, freed == 0, verdict == .keep, refused by Cleaner even if forged.
        let advisory = try XCTUnwrap(agentResult.items.first { $0.label == "thread_history_1.sqlite" })
        XCTAssertTrue(advisory.isReadOnlyAdvisory)
        XCTAssertEqual(advisory.verdict, .keep)
        XCTAssertEqual(advisory.freed, 0)
        XCTAssertEqual(advisory.files, 3)
        XCTAssertGreaterThanOrEqual(advisory.size, 65_536)
        var forgedAdvisory = advisory
        forgedAdvisory.verdict = .safe
        XCTAssertEqual(makeCleaner().clean([forgedAdvisory]), [.skipped(.notAllowed)])

        // LargeFileScanner must never leak thread_history_*.sqlite, .jsonl, archived_sessions, or daemon releases under ~/.codex.
        try writeDated("home/.codex/archived_sessions/old-payload.bin", big, hoursAgo: 200)
        let large = try XCTUnwrap(LargeFileScanner(options: opts, support: support).run())
        XCTAssertFalse(large.items.contains { $0.path.contains("/.codex/") && $0.label.hasSuffix(".sqlite") })
        XCTAssertFalse(large.items.contains { $0.path.contains("/.codex/packages/app-server-daemon/releases/") })
        XCTAssertFalse(large.items.contains { $0.path.contains("/.codex/archived_sessions/") })

        // MacJunkScanner deduplicates Codex Sparkle cache & past-year logs cleanly.
        let macJunk = try XCTUnwrap(MacJunkScanner(options: opts, support: support).run()).result
        let macPaths = macJunk.items.map(\.path)
        XCTAssertEqual(macPaths.count, Set(macPaths).count, "MacJunkScanner emitted duplicate paths")
        XCTAssertEqual(macJunk.items.filter { $0.path.hasSuffix("/org.sparkle-project.Sparkle") }.count, 1)
        XCTAssertEqual(macJunk.items.filter { $0.path.hasSuffix("/org.sparkle-project.Sparkle") }.first?.kind, .agentJunk)
        XCTAssertEqual(macJunk.items.filter { $0.path.hasSuffix("/Logs/com.openai.codex/\(pastYear)") }.count, 1)
        XCTAssertEqual(macJunk.items.first { $0.path.hasSuffix("/Logs/com.openai.codex/\(currentYear)") }?.verdict, .inUse)
        XCTAssertEqual(macJunk.items.first { $0.path.hasSuffix("/Caches/com.openai.codex/other") }?.verdict, .inUse)
        XCTAssertFalse(macJunk.items.contains { $0.path.hasSuffix("/Logs/com.openai.codex") })
        XCTAssertFalse(macJunk.items.contains { $0.path.hasSuffix("/Caches/com.openai.codex") })

        // Removing the newest daemon release before cleaning blocks deleting the last remaining release (TOCTOU).
        let oldRelease = try XCTUnwrap(agentResult.items.first { $0.path.hasSuffix("/0.9.9") })
        try FileManager.default.removeItem(at: url("home/.codex/packages/app-server-daemon/releases/0.10.0"))
        try FileManager.default.removeItem(at: url("home/.codex/packages/app-server-daemon/releases/0.2.0"))
        XCTAssertEqual(makeCleaner().clean([oldRelease]), [.skipped(.changed)])
    }

    func testInternalFrameworkSymlinksInsideUpdaterSparkleAndScratchAreScannedAndTrashed() throws {
        let fm = FileManager.default
        let payload = Data(repeating: 0x5A, count: 16_384)

        // 1. LarkShell/update/update.noindex with standard macOS .framework relative symlinks.
        let larkRoot = "home/Library/Application Support/LarkShell/update/update.noindex"
        let larkFw = url("\(larkRoot)/Demo.app/Contents/Frameworks/Electron Framework.framework")
        try writeDated("\(larkRoot)/Demo.app/Contents/Frameworks/Electron Framework.framework/Versions/A/Resources/info.bin", payload, hoursAgo: 72)
        try fm.createSymbolicLink(atPath: larkFw.appendingPathComponent("Versions/Current").path, withDestinationPath: "A")
        try fm.createSymbolicLink(atPath: larkFw.appendingPathComponent("Resources").path, withDestinationPath: "Versions/Current/Resources")
        try setMtimeRecursive(url(larkRoot), to: Date(timeIntervalSinceNow: -72 * 3600))

        // 2. Codex org.sparkle-project.Sparkle with standard .framework relative symlinks + dangling internal symlink.
        let sparkleRoot = "home/Library/Caches/com.openai.codex/org.sparkle-project.Sparkle"
        let sparkleFw = url("\(sparkleRoot)/Codex.app/Contents/Frameworks/Sparkle.framework")
        try writeDated("\(sparkleRoot)/Codex.app/Contents/Frameworks/Sparkle.framework/Versions/A/Resources/Sparkle.bin", payload, hoursAgo: 72)
        try fm.createSymbolicLink(atPath: sparkleFw.appendingPathComponent("Versions/Current").path, withDestinationPath: "A")
        try fm.createSymbolicLink(atPath: sparkleFw.appendingPathComponent("Resources").path, withDestinationPath: "Versions/Current/Resources")
        try fm.createSymbolicLink(atPath: sparkleFw.appendingPathComponent("BrokenRef").path, withDestinationPath: "Versions/Missing/Ref")
        try setMtimeRecursive(url(sparkleRoot), to: Date(timeIntervalSinceNow: -72 * 3600))

        // 3. Orca scratch directory with benign node_modules/.bin symlink.
        let scratchRoot = "home/Library/Application Support/orca/agy-sessions/s1/brain/c1/scratch"
        try writeDated("\(scratchRoot)/node_modules/tool/bin.js", payload, hoursAgo: 72)
        try fm.createDirectory(at: url("\(scratchRoot)/node_modules/.bin"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: url("\(scratchRoot)/node_modules/.bin/tool").path, withDestinationPath: "../tool/bin.js")
        try setMtimeRecursive(url(scratchRoot), to: Date(timeIntervalSinceNow: -72 * 3600))

        // 4. Ancestor/target-root symlink remains strictly blocked.
        let external = root.appendingPathComponent("outside-fw")
        try fm.createDirectory(at: external, withIntermediateDirectories: true)
        let intlUpdate = url("home/Library/Application Support/LarkInternational/update")
        try fm.createDirectory(at: intlUpdate, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: intlUpdate.appendingPathComponent("update.noindex"), withDestinationURL: external)

        var opts = options
        opts.runningAppsOverride = []
        let macJunk = try XCTUnwrap(MacJunkScanner(options: opts, support: support).run()).result
        let larkItem = try XCTUnwrap(macJunk.items.first { $0.path == url(larkRoot).path })
        let sparkleItem = try XCTUnwrap(macJunk.items.first { $0.path == url(sparkleRoot).path })
        let scratchItem = try XCTUnwrap(macJunk.items.first { $0.path == url(scratchRoot).path })
        XCTAssertEqual(larkItem.verdict, .safe)
        XCTAssertEqual(sparkleItem.verdict, .safe)
        XCTAssertEqual(scratchItem.verdict, .safe)
        XCTAssertFalse(macJunk.items.contains { $0.path.hasSuffix("LarkInternational/update/update.noindex") })

        let c = makeCleaner(runningApps: [])
        for item in [larkItem, sparkleItem, scratchItem] {
            guard case .done(let rec)? = c.clean([item]).first else {
                return XCTFail("expected Trash move for \(item.path)")
            }
            XCTAssertEqual(rec.method, .trashed)
            XCTAssertFalse(fm.fileExists(atPath: item.path))
        }
    }

    func testCodexSingleDaemonReleaseEmitsNothing() throws {
        try writeDated("home/.codex/packages/app-server-daemon/releases/1.0.0/bin", hoursAgo: 120)
        try setMtime("home/.codex/packages/app-server-daemon/releases/1.0.0", hoursAgo: 120)
        var opts = options
        opts.runningAppsOverride = []
        let result = try XCTUnwrap(AgentJunkScanner(options: opts, support: support).run())
        XCTAssertFalse(result.items.contains { $0.path.contains("/releases/") })
    }

    // MARK: - Places.swift Developer Cache Additions

    func testNewDevCachesAndPlaywrightWildcardDeduplication() throws {
        let payload = Data(repeating: 0xAB, count: 16_384)
        try writeDated("home/Library/Caches/golangci-lint/cache.bin", payload, hoursAgo: 72)
        try writeDated("home/Library/Caches/node-gyp/22.0.0/node.lib", payload, hoursAgo: 72)
        try writeDated("home/.cache/go-mod/example.com/pkg.zip", payload, hoursAgo: 72)
        try writeDated("home/Library/Caches/ms-playwright/chromium/bin", payload, hoursAgo: 72)
        try writeDated("home/Library/Caches/ms-playwright-go/driver/bin", payload, hoursAgo: 72)
        try writeDated("home/.cache/ms-playwright-custom/browser/bin", payload, hoursAgo: 72)

        let devResult = try scan()
        let paths = devResult.items.map(\.path)
        XCTAssertEqual(paths.count, Set(paths).count, "Duplicate dev cache entries emitted")

        for rel in [
            "home/Library/Caches/golangci-lint",
            "home/Library/Caches/node-gyp",
        ] {
            let item = try XCTUnwrap(devResult.items.first { $0.path == url(rel).path }, rel)
            XCTAssertEqual(item.kind, .cache)
            XCTAssertEqual(item.verdict, .safe)
        }
        for rel in [
            "home/.cache/go-mod",
            "home/Library/Caches/ms-playwright",
            "home/Library/Caches/ms-playwright-go",
            "home/.cache/ms-playwright-custom",
        ] {
            let item = try XCTUnwrap(devResult.items.first { $0.path == url(rel).path }, rel)
            XCTAssertEqual(item.kind, .cache)
            XCTAssertEqual(item.verdict, .review)
            XCTAssertTrue(item.reasons.contains(.costly), rel)
        }

        // Verify Cleaner authorizes the wildcard Playwright cache and `.cache/go-mod`.
        let pwGo = try XCTUnwrap(devResult.items.first { $0.path == url("home/Library/Caches/ms-playwright-go").path })
        guard case .done(let pwRec)? = makeCleaner().clean([pwGo]).first else { return XCTFail("expected ms-playwright-go trash") }
        XCTAssertEqual(pwRec.method, .trashed)
        let goMod = try XCTUnwrap(devResult.items.first { $0.path == url("home/.cache/go-mod").path })
        guard case .done(let goRec)? = makeCleaner().clean([goMod]).first else { return XCTFail("expected .cache/go-mod trash") }
        XCTAssertEqual(goRec.method, .trashed)
    }
}
