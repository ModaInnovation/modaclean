@testable import CleanCore
import Foundation
import XCTest

final class MacJunkTests: Fixture {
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

    private func writeDated(_ path: String, _ data: Data, daysAgo: Double = 10) throws {
        let file = url(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file)
        let date = Date(timeIntervalSinceNow: -daysAgo * 86400)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.deletingLastPathComponent().path)
    }

    private func scanJunk(protected: Bool = false, runningApps: [RunningAppInfo] = []) throws -> (result: ScanResult, trashUnreadable: Bool) {
        var opts = options
        opts.includeProtected = protected
        opts.runningAppsOverride = runningApps
        return try XCTUnwrap(MacJunkScanner(options: opts, support: support).run())
    }

    func testAppAndBrowserCachesAreDiscoveredDeduplicatedAndCleaned() throws {
        let payload = Data(repeating: 0xAB, count: 16_000)
        try writeDated("home/Library/Caches/com.example.tool/data.bin", payload)
        try writeDated("home/Library/Caches/Google/Chrome/Default/Cache/chunk", payload)
        try writeDated("home/Library/Caches/company.thebrowser.Browser/cache.bin", payload)
        try writeDated("home/Library/Caches/BraveSoftware/Brave-Browser/cache.bin", payload)
        try writeDated("home/Library/Caches/Microsoft Edge/cache.bin", payload)
        try writeDated("home/Library/Caches/Firefox/Profiles/abc.default/cache2/entry", payload)
        // Non-cache Firefox data MUST never appear.
        try writeDated("home/Library/Caches/Firefox/Profiles/abc.default/cookies.sqlite", payload)

        let (result, _) = try scanJunk()
        let appCache = try XCTUnwrap(result.items.first { $0.path.hasSuffix("/com.example.tool") })
        XCTAssertEqual(appCache.kind, .appCache)
        XCTAssertEqual(appCache.verdict, .safe)

        let browsers = result.items.filter { $0.kind == .browserCache }
        XCTAssertEqual(Set(browsers.map(\.label)), ["Google Chrome", "Arc", "Brave", "Microsoft Edge", "Firefox"])
        XCTAssertFalse(result.items.contains { $0.path.hasSuffix("/cookies.sqlite") })
        // Deduplication: container dirs Google / BraveSoftware / Firefox must not also appear as appCache.
        XCTAssertFalse(result.items.contains { $0.kind == .appCache && ["Google", "BraveSoftware", "Firefox"].contains($0.label) })
        // Exact unique paths.
        XCTAssertEqual(Set(result.items.map(\.path)).count, result.items.count)

        XCTAssertFalse(appCache.isDisposable)
        let outcomes = cleaner().clean([appCache])
        guard case .done(let record)? = outcomes.first else { return XCTFail("\(outcomes)") }
        XCTAssertEqual(record.source, .macJunk)
        XCTAssertEqual(record.method, .trashed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: appCache.path))
        try cleaner().restore(record)
        XCTAssertTrue(FileManager.default.fileExists(atPath: appCache.path))

        let chrome = try XCTUnwrap(browsers.first { $0.label == "Google Chrome" })
        XCTAssertTrue(chrome.isDisposable)
        var idleOpts = options
        idleOpts.runningAppsOverride = []
        let bin = bin
        let chromeOutcomes = Cleaner(options: idleOpts, support: support, trash: { url in
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            let target = bin.appendingPathComponent(url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: target)
            return target
        }).clean([chrome])
        guard case .done(let chromeRecord)? = chromeOutcomes.first else { return XCTFail("browser cache clean failed: \(chromeOutcomes)") }
        XCTAssertEqual(chromeRecord.method, .erased)
        XCTAssertFalse(FileManager.default.fileExists(atPath: chrome.path))
    }

    func testHardSafetyDenylistNeverScansOrAllowsForgedCleanup() throws {
        let payload = Data(repeating: 0xCD, count: 8_000)
        let deniedCaches = [
            "com.apple.bird",
            "com.apple.cloudd",
            "com.apple.nsurlsessiond",
            "com.apple.LaunchServices.dv",
            "CloudKit",
            "GeoServices",
            "PassKit",
            "com.apple.iconservices.store",
            "com.apple.accountsd",
            "com.apple.HomeKit.daemon",
            "com.apple.iCloudHelper",
            "com.apple.security.keychain",
            "com.apple.tcc.cache",
            "com.modainnovation.modaclean",
        ]
        for name in deniedCaches {
            try writeDated("home/Library/Caches/\(name)/data", payload)
        }
        try writeDated("home/Library/Application Support/SecretApp/db", payload)
        try writeDated("home/Library/Preferences/com.example.plist", payload)
        try writeDated("home/Library/Keychains/login.keychain-db", payload)
        try writeDated("home/Library/Application Support/modaClean/history.json", payload)

        let (result, _) = try scanJunk()
        XCTAssertTrue(result.items.isEmpty, "Denied items leaked: \(result.items.map(\.path))")

        // Forged cleanup attempts must also be blocked.
        let c = cleaner()
        for path in [
            "home/Library/Caches/com.apple.bird",
            "home/Library/Caches/com.apple.LaunchServices.dv",
            "home/Library/Application Support/SecretApp",
            "home/Library/Keychains",
            "home/Library/Preferences",
            "home/Library/Application Support/modaClean",
        ] {
            let full = url(path).path
            var forged = Item(id: 0, path: full, kind: .appCache, label: "x")
            forged.verdict = .safe
            forged.reasons = [.appCache]
            forged.inode = Identity(full)?.inode ?? 0
            XCTAssertEqual(c.clean([forged]), [.skipped(.notAllowed)], path)
            XCTAssertTrue(FileManager.default.fileExists(atPath: full))
        }
    }

    func testRunningAppClassifiesCachesAsInUseAndBlocksCleanup() throws {
        let payload = Data(repeating: 0xEF, count: 16_000)
        try writeDated("home/Library/Caches/com.spotify.client/data", payload)
        try writeDated("home/Library/Caches/Google/Chrome/data", payload)
        try writeDated("home/Library/Caches/MyCoolApp/data", payload)
        try writeDated("home/Library/Caches/mycoolapp-updater/data", payload)

        let running = [
            RunningAppInfo(name: "Spotify", bundleIdentifier: "com.spotify.client", executableName: "Spotify"),
            RunningAppInfo(name: "Google Chrome", bundleIdentifier: "com.google.Chrome", executableName: "Google Chrome"),
            RunningAppInfo(name: "MyCoolApp", bundleIdentifier: "org.example.cool", executableName: "MyCoolApp"),
        ]
        let (result, _) = try scanJunk(runningApps: running)
        XCTAssertEqual(result.items.count, 4)
        for item in result.items {
            XCTAssertEqual(item.verdict, .inUse, item.path)
            if case .appRunning? = item.reasons.first {} else { XCTFail("Expected appRunning on \(item.path): \(item.reasons)") }
        }

        // Pre-clean re-verification blocks cleaning if app starts after scan.
        let (idleResult, _) = try scanJunk(runningApps: [])
        let spotify = try XCTUnwrap(idleResult.items.first { $0.path.contains("com.spotify.client") })
        XCTAssertEqual(spotify.verdict, .safe)

        var opts = options
        opts.runningAppsOverride = running
        let activeCleaner = Cleaner(options: opts, support: support)
        XCTAssertEqual(activeCleaner.clean([spotify]), [.skipped(.usedBy("Spotify"))])
        XCTAssertTrue(FileManager.default.fileExists(atPath: spotify.path))
    }

    func testLogsSkipRecentAndLockedEntriesAndReverifyBeforeClean() throws {
        let payload = Data(repeating: 0x11, count: 8_000)
        try writeDated("home/Library/Logs/old.log", payload, daysAgo: 0.5)
        try writeDated("home/Library/Logs/fresh.log", payload, daysAgo: 0) // modified just now (< 5 min)
        try writeDated("home/Library/Logs/locked.log", payload, daysAgo: 2)
        lchflags(url("home/Library/Logs/locked.log").path, UInt32(UF_IMMUTABLE))
        defer { lchflags(url("home/Library/Logs/locked.log").path, 0) }
        try writeDated("home/Library/Logs/modaClean/app.log", payload, daysAgo: 2)

        let (result, _) = try scanJunk()
        let logs = result.items.filter { $0.kind == .appLog }
        XCTAssertEqual(logs.map(\.label), ["old.log"])
        XCTAssertEqual(logs.first?.verdict, .safe)

        // Touch the log right before cleaning -> skipped as changed.
        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: logs[0].path)
        XCTAssertEqual(cleaner().clean([logs[0]]), [.skipped(.changed)])
        XCTAssertTrue(FileManager.default.fileExists(atPath: logs[0].path))
    }

    func testOldInstallersRespectProtectedToggleAndMoveToTrash() throws {
        let payload = Data(repeating: 0x22, count: 16_000)
        try writeDated("home/Downloads/old-app.dmg", payload, daysAgo: 14)
        try writeDated("home/Downloads/new-app.pkg", payload, daysAgo: 2)

        let (skippedResult, _) = try scanJunk(protected: false)
        XCTAssertTrue(skippedResult.items.filter { $0.kind == .oldInstaller }.isEmpty)
        XCTAssertTrue(skippedResult.skippedFolders.contains { $0.hasSuffix("/Downloads") })

        let (fullResult, _) = try scanJunk(protected: true)
        let oldDmg = try XCTUnwrap(fullResult.items.first { $0.label == "old-app.dmg" })
        let newPkg = try XCTUnwrap(fullResult.items.first { $0.label == "new-app.pkg" })
        XCTAssertEqual(oldDmg.verdict, .safe)
        XCTAssertEqual(newPkg.verdict, .review)

        guard case .done(let record)? = cleaner().clean([oldDmg]).first else { return XCTFail() }
        XCTAssertEqual(record.method, .trashed)
        XCTAssertEqual(record.source, .macJunk)
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldDmg.path))

        try cleaner().restore(record)
        XCTAssertTrue(FileManager.default.fileExists(atPath: oldDmg.path))
    }

    func testTrashItemsAreReviewOnlyAndPermanentlyDeleted() throws {
        let payload = Data(repeating: 0x33, count: 16_000)
        try writeDated("home/.Trash/old-archive.zip", payload, daysAgo: 5)
        let (result, unreadable) = try scanJunk()
        XCTAssertFalse(unreadable)
        let trashItem = try XCTUnwrap(result.items.first { $0.kind == .trashItem })
        XCTAssertEqual(trashItem.verdict, .review)
        XCTAssertEqual(trashItem.reasons, [.inTrash])
        XCTAssertTrue(trashItem.isPermanentTrashDelete)

        guard case .done(let record)? = cleaner().clean([trashItem]).first else { return XCTFail() }
        XCTAssertEqual(record.method, .deletedFromTrash)
        XCTAssertEqual(record.source, .macJunk)
        XCTAssertFalse(FileManager.default.fileExists(atPath: trashItem.path))
        XCTAssertThrowsError(try cleaner().restore(record))
    }

    func testPartiallyReadTrashFolderCannotBeDeletedEvenFromAnOlderScan() throws {
        try XCTSkipIf(geteuid() == 0)
        let hidden = url("home/.Trash/archive/private")
        let payload = Data(repeating: 0x42, count: 512 * 1024)
        try writeDated("home/.Trash/archive/visible", Data(repeating: 0x41, count: 8192))
        try writeDated("home/.Trash/archive/private/data", payload)
        XCTAssertEqual(chmod(hidden.path, 0), 0)
        defer { chmod(hidden.path, 0o700) }

        let scan = try scanJunk()
        XCTAssertEqual(scan.result.trashReadIssue, .incomplete)
        let folder = try XCTUnwrap(scan.result.items.first { $0.kind == .trashItem })
        XCTAssertEqual(folder.verdict, .keep)
        XCTAssertTrue(folder.reasons.contains(.unreadable(1)))
        XCTAssertFalse(folder.isPermanentTrashDelete)
        XCTAssertEqual(cleaner().clean([folder]), [.skipped(.notAllowed)])

        // Older snapshots listed the visible file and omitted the failed directory read.
        var legacy = folder
        legacy.verdict = .review
        legacy.reasons = [.inTrash]
        XCTAssertEqual(cleaner().clean([legacy]), [.skipped(.changed)])
        XCTAssertEqual(Identity(hidden.path).map { $0.mode & 0o777 }, 0)
        XCTAssertTrue(records.isEmpty)
        XCTAssertEqual(chmod(hidden.path, 0o700), 0)
        XCTAssertEqual(try Data(contentsOf: hidden.appendingPathComponent("data")), payload)
    }

    func testTrashFolderBecomingUnreadableIsSkippedUntilACompleteRescan() throws {
        try XCTSkipIf(geteuid() == 0)
        let hidden = url("home/.Trash/archive/private")
        try FileManager.default.createDirectory(at: hidden, withIntermediateDirectories: true)
        try writeDated("home/.Trash/archive/visible", Data(repeating: 0x41, count: 8192), daysAgo: 0)
        let selected = try XCTUnwrap(scanJunk().result.items.first { $0.kind == .trashItem })
        XCTAssertEqual(selected.verdict, .review)

        // The visible file count and size still match, so only a complete traversal can catch this.
        let payload = Data(repeating: 0x42, count: 512 * 1024)
        let file = hidden.appendingPathComponent("data")
        let originalDate = try XCTUnwrap(Identity(hidden.path)?.modified)
        try payload.write(to: file)
        try FileManager.default.setAttributes([.modificationDate: originalDate], ofItemAtPath: hidden.path)
        XCTAssertEqual(chmod(hidden.path, 0), 0)
        defer { chmod(hidden.path, 0o700) }
        XCTAssertEqual(cleaner().clean([selected]), [.skipped(.changed)])
        XCTAssertEqual(Identity(hidden.path).map { $0.mode & 0o777 }, 0)
        XCTAssertTrue(records.isEmpty)
        XCTAssertEqual(chmod(hidden.path, 0o700), 0)
        XCTAssertEqual(try Data(contentsOf: file), payload)

        let rescanned = try XCTUnwrap(scanJunk().result.items.first { $0.kind == .trashItem })
        XCTAssertEqual(rescanned.files, 2)
        XCTAssertEqual(chmod(hidden.path, 0o555), 0)
        XCTAssertEqual(cleaner().clean([rescanned]), [.skipped(.changed)])
        XCTAssertEqual(Identity(hidden.path).map { $0.mode & 0o777 }, 0o555)
        XCTAssertEqual(try Data(contentsOf: file), payload)
        XCTAssertEqual(chmod(hidden.path, 0o700), 0)
        guard case .done(let record)? = cleaner().clean([rescanned]).first else { return XCTFail() }
        XCTAssertEqual(record.method, .deletedFromTrash)
        XCTAssertFalse(FileManager.default.fileExists(atPath: rescanned.path))
        XCTAssertEqual(records.count, 1)
    }

    func testSymlinkEscapesAreRejectedByScannerAndCleaner() throws {
        let payload = Data(repeating: 0x44, count: 8_000)
        try writeDated("home/important/file.txt", payload)
        try FileManager.default.createDirectory(at: url("home/Library/Caches"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: url("home/Library/Caches/escape"), withDestinationURL: url("home/important"))
        try FileManager.default.createDirectory(at: url("home/Library/Logs"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: url("home/Library/Logs/log-escape"), withDestinationURL: url("home/important/file.txt"))

        let (result, _) = try scanJunk()
        XCTAssertTrue(result.items.isEmpty)

        var forged = Item(id: 0, path: url("home/Library/Caches/escape").path, kind: .appCache, label: "escape")
        forged.verdict = .safe
        forged.reasons = [.appCache]
        forged.inode = Identity(forged.path)?.inode ?? 0
        XCTAssertEqual(cleaner().clean([forged]), [.skipped(.notAllowed)])
        XCTAssertTrue(FileManager.default.fileExists(atPath: url("home/important/file.txt").path))
    }

    func testInodeSwapIsCaughtBeforeCleaning() throws {
        let payload = Data(repeating: 0x55, count: 16_000)
        try writeDated("home/Library/Caches/com.example.swap/data", payload)
        let (result, _) = try scanJunk()
        let cache = try XCTUnwrap(result.items.first)

        try FileManager.default.moveItem(at: url("home/Library/Caches/com.example.swap"), to: url("home/Library/Caches/old-swap"))
        try writeDated("home/Library/Caches/com.example.swap/data", payload)
        XCTAssertEqual(cleaner().clean([cache]), [.skipped(.changed)])
    }

    func testAppleCachesDefaultDenyAndAppCacheContainerGuards() throws {
        let payload = Data(repeating: 0x66, count: 8_000)
        for name in [
            "com.apple.Software-Update-Settings.extension",
            "com.apple.python",
            "com.apple.Safari.SafeBrowsing",
            "com.apple.UnknownFutureDaemon",
        ] {
            try writeDated("home/Library/Caches/\(name)/data", payload)
        }
        try writeDated("home/Library/Caches/Firefox/Profiles/abc/cache2/data", payload)
        try writeDated("home/Library/Caches/Google/Chrome/data", payload)
        try writeDated("home/Library/Caches/BraveSoftware/Brave-Browser/data", payload)
        try writeDated("home/Library/Caches/com.apple.Safari/Cache.db", payload)

        let (result, _) = try scanJunk()
        XCTAssertFalse(result.items.contains { $0.kind == .appCache && $0.label.lowercased().hasPrefix("com.apple.") })
        XCTAssertTrue(SafetyPolicy.isDeniedCacheName("com.apple.UnknownFutureDaemon"))
        XCTAssertFalse(SafetyPolicy.isDeniedCacheName("com.apple.Safari"))

        let c = cleaner()
        for forgedPath in [
            "home/Library/Caches/Firefox",
            "home/Library/Caches/Firefox/Profiles/abc/cache2",
            "home/Library/Caches/Google",
            "home/Library/Caches/BraveSoftware",
            "home/Library/Caches/com.apple.Safari",
            "home/Library/Caches/com.apple.UnknownFutureDaemon",
        ] {
            let full = url(forgedPath).path
            var forged = Item(id: 0, path: full, kind: .appCache, label: "x")
            forged.verdict = .safe
            forged.reasons = [.appCache]
            forged.inode = Identity(full)?.inode ?? 0
            XCTAssertEqual(c.clean([forged]), [.skipped(.notAllowed)], forgedPath)
        }
    }

    func testActivityMatchingAvoidsShortTokenFalsePositivesAndProtectsLogDirs() throws {
        let payload = Data(repeating: 0x77, count: 8_000)
        try writeDated("home/Library/Caches/com/data", payload)
        try writeDated("home/Library/Caches/com.example.tool.helper/data", payload)
        try writeDated("home/Library/Caches/com.example.tool-cache/data", payload)
        try writeDated("home/Library/Logs/ExampleTool/app.log", payload, daysAgo: 2)

        let running = [
            RunningAppInfo(name: "ExampleTool", bundleIdentifier: "com.example.tool", executableName: "ExampleTool"),
        ]
        let (result, _) = try scanJunk(runningApps: running)
        XCTAssertEqual(result.items.first { $0.label == "com" }?.verdict, .safe, "Single token 'com' must not match 'com.example.tool'")
        XCTAssertEqual(result.items.first { $0.label == "com.example.tool.helper" }?.verdict, .inUse)
        XCTAssertEqual(result.items.first { $0.label == "com.example.tool-cache" }?.verdict, .inUse)
        XCTAssertEqual(result.items.first { $0.kind == .appLog && $0.label == "ExampleTool" }?.verdict, .inUse)

        // Pre-clean re-verification blocks log dir when app starts afterward.
        let (idleResult, _) = try scanJunk(runningApps: [])
        let logDir = try XCTUnwrap(idleResult.items.first { $0.kind == .appLog && $0.label == "ExampleTool" })
        var opts = options
        opts.runningAppsOverride = running
        XCTAssertEqual(Cleaner(options: opts, support: support).clean([logDir]), [.skipped(.usedBy("ExampleTool"))])
    }

    func testMissingEmptyAndInvalidTrashAreDistinctFromDeniedAccess() throws {
        let trash = url("home/.Trash")
        let missing = try scanJunk()
        XCTAssertFalse(missing.trashUnreadable)
        XCTAssertNil(missing.result.trashReadIssue)

        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: false)
        let empty = try scanJunk()
        XCTAssertFalse(empty.trashUnreadable)
        XCTAssertNil(empty.result.trashReadIssue)
        XCTAssertTrue(empty.result.items.isEmpty)

        try FileManager.default.removeItem(at: trash)
        try write("home/.Trash", "not a directory")
        let invalid = try scanJunk()
        XCTAssertTrue(invalid.trashUnreadable)
        XCTAssertEqual(invalid.result.trashReadIssue, .incomplete)
        XCTAssertTrue(invalid.result.items.isEmpty)
    }

    func testUnreadableTrashSetsFlagAndSafeCacheGainingUnreadableSubdirIsSkipped() throws {
        let trashDir = url("home/.Trash")
        try FileManager.default.createDirectory(at: trashDir, withIntermediateDirectories: true)
        chmod(trashDir.path, 0)
        defer { chmod(trashDir.path, 0o700) }
        let (denied, unreadable) = try scanJunk()
        if geteuid() != 0 {
            XCTAssertTrue(unreadable)
            XCTAssertEqual(denied.trashReadIssue, .accessDenied)
        }
        chmod(trashDir.path, 0o700)

        let payload = Data(repeating: 0x88, count: 16_000)
        try writeDated("home/Library/Caches/com.example.perm/sub/data", payload)
        let (result, _) = try scanJunk()
        let cache = try XCTUnwrap(result.items.first { $0.label == "com.example.perm" })
        XCTAssertEqual(cache.verdict, .safe)

        let sub = url("home/Library/Caches/com.example.perm/sub")
        chmod(sub.path, 0)
        defer { chmod(sub.path, 0o755) }
        if geteuid() != 0 {
            XCTAssertEqual(cleaner().clean([cache]), [.skipped(.changed)])
        }
    }

    func testDiscardTOCTOUGuardsAgainstSwapBeforeTrash() throws {
        let payload = Data(repeating: 0x99, count: 16_000)
        try writeDated("home/Downloads/old.dmg", payload, daysAgo: 20)
        let (result, _) = try scanJunk(protected: true)
        let dmg = try XCTUnwrap(result.items.first { $0.label == "old.dmg" })
        var swapped = dmg
        swapped.inode = dmg.inode + 9999
        XCTAssertThrowsError(try cleaner().discard(swapped, source: .macJunk)) { error in
            XCTAssertEqual((error as? CleanFailure)?.message, "changed")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: dmg.path))
    }

    func testPlacesCachesCostlyAndGoBuildFuzzDowngradedToReview() throws {
        let payload = Data(repeating: 0xAA, count: 16_000)
        try writeDated("home/Library/Caches/ms-playwright/chromium/bin", payload)
        try writeDated("home/Library/Caches/go-build/00/obj", payload)
        try writeDated("home/Library/Caches/go-build/fuzz/corpus", payload)

        let (result, _) = try scanJunk()
        let playwright = try XCTUnwrap(result.items.first { $0.label == "ms-playwright" })
        let goFuzz = try XCTUnwrap(result.items.first { $0.label == "go-build" })
        XCTAssertEqual(playwright.verdict, .review)
        XCTAssertTrue(playwright.reasons.contains(.costly))
        XCTAssertFalse(playwright.isDisposable)
        XCTAssertEqual(goFuzz.verdict, .review)
        XCTAssertTrue(goFuzz.reasons.contains(.costly))
        XCTAssertFalse(goFuzz.isDisposable)

        guard case .done(let pwRecord)? = cleaner().clean([playwright]).first else { return XCTFail("expected costly cache to trash") }
        XCTAssertEqual(pwRecord.method, .trashed)

        // go-build without fuzz starts safe; adding fuzz before clean must block cleanup as changed.
        try FileManager.default.removeItem(at: url("home/Library/Caches/go-build/fuzz"))
        let (safeResult, _) = try scanJunk()
        let goSafe = try XCTUnwrap(safeResult.items.first { $0.label == "go-build" })
        XCTAssertEqual(goSafe.verdict, .safe)
        try writeDated("home/Library/Caches/go-build/fuzz/x", payload)
        XCTAssertEqual(cleaner().clean([goSafe]), [.skipped(.changed)])
    }

    func testExpandedDeniedThirdPartyCachesAndTrashRoutingForLogs() throws {
        let payload = Data(repeating: 0xBC, count: 16_000)
        let denied = [
            "JetBrains",
            "com.jetbrains.intellij",
            "Google/DriveFS",
            "Homebrew",
            "pnpm",
            "pip",
            "pypoetry",
            "uv",
            "Dropbox",
            "OneDrive",
        ]
        for name in denied {
            XCTAssertTrue(SafetyPolicy.isDeniedCacheName(name), name)
            try writeDated("home/Library/Caches/\(name)/data", payload)
        }
        XCTAssertFalse(SafetyPolicy.isDeniedCacheName("Google/Chrome"))
        try writeDated("home/Library/Caches/Google/Chrome/data", payload)
        XCTAssertTrue(SafetyPolicy.isDeniedPath(url("home/Library/Caches/Google/DriveFS").path, home: home.path, support: support.path))
        XCTAssertTrue(SafetyPolicy.isDeniedPath(url("home/Library/Caches/JetBrains").path, home: home.path, support: support.path))

        try writeDated("home/Library/Logs/old-app.log", payload, daysAgo: 2)
        let (result, _) = try scanJunk()
        for name in denied {
            XCTAssertFalse(result.items.contains { $0.path.hasSuffix("/" + name) }, "denied cache leaked: \(name)")
        }
        XCTAssertTrue(result.items.contains { $0.kind == .browserCache && $0.label == "Google Chrome" })

        let c = cleaner()
        for name in ["Google/DriveFS", "JetBrains"] {
            let full = url("home/Library/Caches/\(name)").path
            var forged = Item(id: 0, path: full, kind: .appCache, label: name)
            forged.verdict = .safe
            forged.reasons = [.appCache]
            forged.inode = Identity(full)?.inode ?? 0
            XCTAssertEqual(c.clean([forged]), [.skipped(.notAllowed)], name)
            XCTAssertTrue(FileManager.default.fileExists(atPath: full))
        }

        let log = try XCTUnwrap(result.items.first { $0.kind == .appLog && $0.label == "old-app.log" })
        XCTAssertFalse(log.isDisposable)
        guard case .done(let logRecord)? = c.clean([log]).first else { return XCTFail("log clean failed") }
        XCTAssertEqual(logRecord.method, .trashed)
        try c.restore(logRecord)
        XCTAssertTrue(FileManager.default.fileExists(atPath: log.path))
    }

    func testPkgDirectoryInstallerFreshnessUsesNestedNewest() throws {
        let payload = Data(repeating: 0x3A, count: 16_000)
        try writeDated("home/Downloads/OldApp.pkg/Contents/payload", payload, daysAgo: 14)
        try writeDated("home/Downloads/EditedApp.pkg/Contents/payload", payload, daysAgo: 14)
        let oldDate = Date(timeIntervalSinceNow: -14 * 86400)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: url("home/Downloads/OldApp.pkg").path)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: url("home/Downloads/EditedApp.pkg").path)

        let (result, _) = try scanJunk(protected: true)
        let oldPkg = try XCTUnwrap(result.items.first { $0.label == "OldApp.pkg" })
        let editedPkg = try XCTUnwrap(result.items.first { $0.label == "EditedApp.pkg" })
        XCTAssertEqual(oldPkg.verdict, .safe)
        XCTAssertEqual(editedPkg.verdict, .safe)

        // Overwrite nested payload with same size while keeping top-level .pkg mtime unchanged.
        try Data(repeating: 0x3B, count: 16_000).write(to: url("home/Downloads/EditedApp.pkg/Contents/payload"))
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: url("home/Downloads/EditedApp.pkg").path)
        XCTAssertEqual(cleaner().clean([editedPkg]), [.skipped(.changed)])
        XCTAssertTrue(FileManager.default.fileExists(atPath: editedPkg.path))

        guard case .done(let record)? = cleaner().clean([oldPkg]).first else { return XCTFail("untouched pkg should clean") }
        XCTAssertEqual(record.method, .trashed)
    }
}
