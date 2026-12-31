@testable import CleanCore
import Darwin
import Foundation
import XCTest

final class TrashAppMonitorTests: Fixture {
    private var trashDir: URL { home.appendingPathComponent(".Trash") }
    private var binDir: URL { url("bin") }

    override func setUpWithError() throws {
        try super.setUpWithError()
        try FileManager.default.createDirectory(at: trashDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        chmod(trashDir.path, 0o700)
        try super.tearDownWithError()
    }

    private func fill(_ path: String, _ bytes: Int = 32_768) throws {
        let target = url(path)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x5A, count: bytes).write(to: target)
        try age(target)
    }

    private func writeApp(_ path: String, bundleID: String, displayName: String? = nil, version: String = "1.0") throws {
        try fill(path + "/Contents/MacOS/main", 8192)
        var plist: [String: Any] = [
            "CFBundleIdentifier": bundleID,
            "CFBundleShortVersionString": version,
        ]
        if let displayName {
            plist["CFBundleDisplayName"] = displayName
            plist["CFBundleName"] = displayName
        }
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: url(path + "/Contents/Info.plist"))
    }

    private func quietOptions(running: [RunningAppInfo] = []) -> ScanOptions {
        var opts = options
        opts.runningAppsOverride = running
        return opts
    }

    private func makeCleaner(opts: ScanOptions? = nil) -> Cleaner {
        let bin = binDir
        return Cleaner(options: opts ?? quietOptions(), support: url("support")) { file in
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            let dest = bin.appendingPathComponent(UUID().uuidString + "-" + file.lastPathComponent)
            try FileManager.default.moveItem(at: file, to: dest)
            return dest
        }
    }

    func testDetectsNewTrashedAppAndPreselectsOnlyExclusiveMatches() throws {
        try fill("home/Library/Application Support/com.acme.sample/state.db")
        try fill("home/Library/Caches/com.acme.sample/cache.bin")
        try fill("home/Library/Preferences/com.acme.sample.plist", 2048)
        try fill("home/Library/Containers/com.acme.sample/Data/file.dat")
        try fill("home/Library/Application Support/SampleApp/notes.db") // Name-only heuristic match!

        let detected = expectation(description: "Detected trashed app")
        final class Box: @unchecked Sendable {
            private let lock = NSLock()
            var value: TrashedAppResiduals?
            func set(_ v: TrashedAppResiduals) { lock.withLock { value = v } }
            func get() -> TrashedAppResiduals? { lock.withLock { value } }
        }
        let box = Box()

        let monitor = TrashAppMonitor(
            options: quietOptions(),
            support: url("support"),
            debounceInterval: 0.1,
            fullDiskAccess: true,
            onDetected: { residuals in
                box.set(residuals)
                detected.fulfill()
            }
        )
        XCTAssertEqual(monitor.start(), .watching)
        defer { monitor.stop() }

        // Simulate Finder adding a timestamp suffix when moving to Trash.
        try writeApp("home/.Trash/SampleApp 18.22.01.app", bundleID: "com.acme.sample", displayName: "SampleApp", version: "2.3")
        wait(for: [detected], timeout: 3.0)

        let residuals = try XCTUnwrap(box.get())
        XCTAssertEqual(residuals.appName, "SampleApp")
        XCTAssertEqual(residuals.bundleID, "com.acme.sample")
        XCTAssertEqual(residuals.version, "2.3")
        XCTAssertEqual(residuals.items.count, 5)

        let guessedNames = Set(residuals.guessed.map { ($0 as NSString).lastPathComponent })
        XCTAssertEqual(guessedNames, ["SampleApp"])

        let preselectedNames = Set(residuals.preselectedPaths.map { ($0 as NSString).lastPathComponent })
        XCTAssertEqual(preselectedNames, ["com.acme.sample", "com.acme.sample.plist"])
        XCTAssertFalse(preselectedNames.contains("SampleApp"), "Name-only matches must never be pre-selected")
    }

    func testIgnoresNonAppItemsAndPreexistingTrashApps() throws {
        // Pre-existing app in Trash before monitor starts must never prompt.
        try writeApp("home/.Trash/AlreadyThere.app", bundleID: "com.acme.old", displayName: "AlreadyThere")
        try fill("home/Library/Application Support/com.acme.old/data.bin")

        let unexpected = expectation(description: "No detection expected")
        unexpected.isInverted = true

        let monitor = TrashAppMonitor(
            options: quietOptions(),
            support: url("support"),
            debounceInterval: 0.08,
            fullDiskAccess: true,
            onDetected: { _ in unexpected.fulfill() }
        )
        XCTAssertEqual(monitor.start(), .watching)
        defer { monitor.stop() }

        // Drop non-.app items.
        try fill("home/.Trash/archive.zip", 1024)
        try fill("home/.Trash/MyFolder/file.txt", 1024)

        wait(for: [unexpected], timeout: 0.5)
    }

    func testDebouncesRapidTrashWrites() throws {
        try fill("home/Library/Application Support/com.acme.burst/data.bin")

        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            var events: [String] = []
            func append(_ id: String) { lock.withLock { events.append(id) } }
            func all() -> [String] { lock.withLock { events } }
        }
        let counter = Counter()
        let detected = expectation(description: "Detected once after debounce")

        let monitor = TrashAppMonitor(
            options: quietOptions(),
            support: url("support"),
            debounceInterval: 0.25,
            fullDiskAccess: true,
            onDetected: { res in
                counter.append(res.bundleID)
                detected.fulfill()
            }
        )
        XCTAssertEqual(monitor.start(), .watching)
        defer { monitor.stop() }

        let start = Date()
        try writeApp("home/.Trash/Burst.app", bundleID: "com.acme.burst", displayName: "Burst")
        Thread.sleep(forTimeInterval: 0.08)
        try fill("home/.Trash/noise-1.txt", 128)
        Thread.sleep(forTimeInterval: 0.08)
        try fill("home/.Trash/noise-2.txt", 128)

        wait(for: [detected], timeout: 3.0)
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(start), 0.35, "Detection must wait until debounce window settles")
        Thread.sleep(forTimeInterval: 0.25)
        XCTAssertEqual(counter.all(), ["com.acme.burst"])
    }

    func testSkipsRunningAppAndHelper() throws {
        try writeApp("home/.Trash/RunningApp.app", bundleID: "com.acme.running", displayName: "RunningApp")
        try fill("home/Library/Application Support/com.acme.running/data.bin")

        let runningMain = quietOptions(running: [RunningAppInfo(name: "RunningApp", bundleIdentifier: "com.acme.running")])
        XCTAssertNil(TrashResidualFinder.findResiduals(forTrashedAppAt: url("home/.Trash/RunningApp.app").path, options: runningMain, support: url("support"), fullDiskAccess: true))

        let runningHelper = quietOptions(running: [RunningAppInfo(name: "Helper", bundleIdentifier: "com.acme.running.helper")])
        XCTAssertNil(TrashResidualFinder.findResiduals(forTrashedAppAt: url("home/.Trash/RunningApp.app").path, options: runningHelper, support: url("support"), fullDiskAccess: true))

        let stopped = quietOptions(running: [])
        XCTAssertNotNil(TrashResidualFinder.findResiduals(forTrashedAppAt: url("home/.Trash/RunningApp.app").path, options: stopped, support: url("support"), fullDiskAccess: true))
    }

    func testSkipsSelfUninstalledAppViaSuppressionAndHistory() throws {
        try fill("home/Library/Application Support/com.acme.self/data.bin")
        try fill("home/Library/Application Support/com.acme.hist/data.bin")

        let unexpected = expectation(description: "Suppressed apps must not prompt")
        unexpected.isInverted = true

        let monitor = TrashAppMonitor(
            options: quietOptions(),
            support: url("support"),
            debounceInterval: 0.08,
            selfUninstallTTL: 60,
            fullDiskAccess: true,
            onDetected: { _ in unexpected.fulfill() }
        )
        XCTAssertEqual(monitor.start(), .watching)
        defer { monitor.stop() }

        // 1. In-memory suppression by bundle ID (even before the app finishes moving to Trash).
        monitor.suppressSelfUninstall(inode: nil, bundleID: "com.acme.self")
        try writeApp("home/.Trash/SelfApp.app", bundleID: "com.acme.self", displayName: "SelfApp")

        // 2. History-based suppression (mimicking a recent Uninstall record in history.json).
        try writeApp("home/.Trash/HistApp.app", bundleID: "com.acme.hist", displayName: "HistApp")
        let histID = try XCTUnwrap(Identity(url("home/.Trash/HistApp.app").path))
        var record = CleanRecord(
            date: Date(),
            path: url("apps/HistApp.app").path,
            kind: .app,
            label: "HistApp",
            freed: 1000,
            method: .trashed,
            trashPath: url("home/.Trash/HistApp.app").path,
            inode: histID.inode,
            source: .apps
        )
        record.batch = UUID()
        XCTAssertTrue(History(url("support")).append(record))

        wait(for: [unexpected], timeout: 0.5)
    }

    func testMissingFullDiskAccessFallbackAndRecovery() throws {
        // Explicit FDA = false must transition immediately to .accessDenied without starting a watcher.
        let denied = TrashAppMonitor(
            options: quietOptions(),
            support: url("support"),
            fullDiskAccess: false,
            onDetected: { _ in XCTFail("Should not fire without FDA") }
        )
        XCTAssertEqual(denied.start(), .accessDenied)
        XCTAssertEqual(denied.state, .accessDenied)

        // chmod 0 on sandbox ~/.Trash simulates TCC denial cleanly.
        XCTAssertEqual(chmod(trashDir.path, 0), 0)
        final class States: @unchecked Sendable {
            private let lock = NSLock()
            var values: [TrashMonitorState] = []
            func append(_ s: TrashMonitorState) { lock.withLock { values.append(s) } }
            func all() -> [TrashMonitorState] { lock.withLock { values } }
        }
        let states = States()
        let monitor = TrashAppMonitor(
            options: quietOptions(),
            support: url("support"),
            debounceInterval: 0.08,
            fullDiskAccess: true,
            onDetected: { _ in },
            onStateChange: { states.append($0) }
        )
        XCTAssertEqual(monitor.start(), .accessDenied)
        XCTAssertEqual(states.all(), [.accessDenied])

        // Recovery after permission is restored.
        XCTAssertEqual(chmod(trashDir.path, 0o700), 0)
        XCTAssertEqual(monitor.start(), .watching)
        XCTAssertEqual(monitor.state, .watching)
        monitor.stop()
        XCTAssertEqual(monitor.state, .stopped)

        // Finding residuals without FDA skips guarded Containers/Group Containers and records uncountedCount.
        try writeApp("home/.Trash/Guarded.app", bundleID: "com.acme.guarded", displayName: "Guarded")
        try fill("home/Library/Application Support/com.acme.guarded/ok.db")
        try fill("home/Library/Containers/com.acme.guarded/Data/secret.db")
        let partial = try XCTUnwrap(TrashResidualFinder.findResiduals(
            forTrashedAppAt: url("home/.Trash/Guarded.app").path,
            options: quietOptions(),
            support: url("support"),
            fullDiskAccess: false
        ))
        XCTAssertEqual(partial.items.map(\.label), ["com.acme.guarded"])
        XCTAssertEqual(partial.uncountedCount, 1)
    }

    func testSkipsSystemAppsComAppleEntriesFirefoxSharedProfilesAndSharedOwners() throws {
        // System app (com.apple.*) is never flagged.
        try writeApp("home/.Trash/AppleTool.app", bundleID: "com.apple.ExampleTool", displayName: "AppleTool")
        try fill("home/Library/Application Support/com.apple.ExampleTool/db")
        XCTAssertNil(TrashResidualFinder.findResiduals(forTrashedAppAt: url("home/.Trash/AppleTool.app").path, options: quietOptions(), support: url("support"), fullDiskAccess: true))

        // modaClean itself is never flagged.
        try writeApp("home/.Trash/modaClean.app", bundleID: "com.modainnovation.modaclean", displayName: "modaClean")
        try fill("home/Library/Caches/com.modainnovation.modaclean/blob")
        XCTAssertNil(TrashResidualFinder.findResiduals(forTrashedAppAt: url("home/.Trash/modaClean.app").path, options: quietOptions(), support: url("support"), fullDiskAccess: true))

        // Firefox shared profile folder is skipped even if only one Firefox edition was trashed.
        try writeApp("home/.Trash/Firefox.app", bundleID: "org.mozilla.firefox", displayName: "Firefox")
        try fill("home/Library/Application Support/Firefox/Profiles/default/places.sqlite")
        try fill("home/Library/Caches/org.mozilla.firefox/cache.bin")
        let firefox = try XCTUnwrap(TrashResidualFinder.findResiduals(forTrashedAppAt: url("home/.Trash/Firefox.app").path, options: quietOptions(), support: url("support"), fullDiskAccess: true))
        XCTAssertEqual(firefox.items.map(\.label), ["org.mozilla.firefox"])
        XCTAssertGreaterThanOrEqual(firefox.skippedSharedCount, 1)

        // Shared ownership with another installed app is skipped, while unrelated app data is ignored.
        try writeApp("apps/Other.app", bundleID: "com.acme.other", displayName: "SharedName")
        try writeApp("home/.Trash/Trashed.app", bundleID: "com.acme.trashed", displayName: "SharedName")
        try fill("home/Library/Application Support/com.acme.other/only-other.db")
        try fill("home/Library/Application Support/SharedName/shared.db")
        try fill("home/Library/Application Support/com.acme.trashed/mine.db")
        try fill("home/Library/Preferences/com.apple.shared.plist", 512)
        let trashed = try XCTUnwrap(TrashResidualFinder.findResiduals(forTrashedAppAt: url("home/.Trash/Trashed.app").path, options: quietOptions(), support: url("support"), fullDiskAccess: true))
        XCTAssertEqual(trashed.items.map(\.label), ["com.acme.trashed"])
        XCTAssertEqual(trashed.skippedSharedCount, 1)
    }

    func testSkipsWhenAnotherCopyOfSameAppRemainsInstalled() throws {
        try writeApp("apps/MyTool.app", bundleID: "com.acme.mytool", displayName: "MyTool")
        try writeApp("home/.Trash/MyTool.app", bundleID: "com.acme.mytool", displayName: "MyTool")
        try fill("home/Library/Application Support/com.acme.mytool/data.bin")
        XCTAssertNil(TrashResidualFinder.findResiduals(forTrashedAppAt: url("home/.Trash/MyTool.app").path, options: quietOptions(), support: url("support"), fullDiskAccess: true))
    }

    func testRemoveTrashedAppResidualsAndPerItemRestore() throws {
        try writeApp("home/.Trash/Bye.app", bundleID: "com.acme.bye", displayName: "Bye")
        try fill("home/Library/Application Support/com.acme.bye/db")
        try fill("home/Library/Caches/com.acme.bye/blob")
        try fill("home/Library/Application Support/Firefox/Profiles/default/places.sqlite")
        try fill("home/Library/Preferences/com.apple.mail.plist", 1024)

        let residuals = try XCTUnwrap(TrashResidualFinder.findResiduals(
            forTrashedAppAt: url("home/.Trash/Bye.app").path,
            options: quietOptions(),
            support: url("support"),
            fullDiskAccess: true
        ))
        XCTAssertEqual(residuals.items.count, 2)

        // Forge unauthorized items alongside real ones.
        let firefoxPath = url("home/Library/Application Support/Firefox").path
        var forgedFirefox = Item(id: 90, path: firefoxPath, kind: .appData, label: "Firefox", inode: Identity(firefoxPath)?.inode ?? 0, verdict: .review)
        forgedFirefox.bundleID = "com.acme.bye"
        let applePath = url("home/Library/Preferences/com.apple.mail.plist").path
        var forgedApple = Item(id: 91, path: applePath, kind: .appData, label: "com.apple.mail.plist", inode: Identity(applePath)?.inode ?? 0, verdict: .review)
        forgedApple.bundleID = "com.acme.bye"

        let cleaner = makeCleaner()
        let outcomes = cleaner.removeTrashedAppResiduals(for: residuals, picked: residuals.items + [forgedFirefox, forgedApple])
        XCTAssertEqual(outcomes.count, 4)
        for outcome in outcomes.prefix(2) {
            guard case .done = outcome else { return XCTFail("Expected .done, got \(outcome)") }
        }
        XCTAssertEqual(outcomes[2], .skipped(.notAllowed))
        XCTAssertEqual(outcomes[3], .skipped(.notAllowed))

        // Originals moved; forged targets untouched.
        for item in residuals.items {
            XCTAssertFalse(FileManager.default.fileExists(atPath: item.path))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: firefoxPath))
        XCTAssertTrue(FileManager.default.fileExists(atPath: applePath))

        // History records match normal uninstall and restore individually.
        let records = History(url("support")).load()
        XCTAssertEqual(records.count, 2)
        XCTAssertTrue(records.allSatisfy { $0.source == .apps && $0.kind == .appData && $0.method == .trashed && $0.batch != nil })
        for record in records {
            try cleaner.restore(record)
            XCTAssertTrue(FileManager.default.fileExists(atPath: record.path), "Restored \(record.path)")
        }
        let reloaded = History(url("support")).load()
        XCTAssertTrue(reloaded.allSatisfy(\.restored))
    }
}
