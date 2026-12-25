@testable import CleanCore
import Foundation
import XCTest

final class UninstallTests: Fixture {
    private var bin: URL { url("bin") }

    private func fill(_ path: String, _ bytes: Int = 50_000) throws {
        try FileManager.default.createDirectory(at: url(path).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x7A, count: bytes).write(to: url(path))
        try age(url(path))
    }

    private func install(_ path: String, _ id: String) throws {
        try fill(path + "/Contents/MacOS/main")
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": id], format: .xml, options: 0).write(to: url(path + "/Contents/Info.plist"))
    }

    private func quiet(_ running: [RunningAppInfo] = []) -> ScanOptions {
        var options = options
        options.runningAppsOverride = running
        return options
    }

    private func app(_ id: String = "com.acme.tool") throws -> InstalledApp {
        let result = try XCTUnwrap(AppsScanner(options: quiet(), support: url("support"), fullDiskAccess: true).run())
        return try XCTUnwrap(result.apps.first { $0.bundleID == id }, id)
    }

    private func cleaner(_ options: ScanOptions? = nil, refusing: String? = nil) -> Cleaner {
        let bin = bin
        return Cleaner(options: options ?? quiet(), support: url("support")) { file in
            if file.lastPathComponent == refusing { throw CleanFailure(message: "no") }
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            let target = bin.appendingPathComponent(UUID().uuidString + "-" + file.lastPathComponent)
            try FileManager.default.moveItem(at: file, to: target)
            return target
        }
    }

    private func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: url(path).path) }
    private func related(_ app: InstalledApp) -> [Item] { Array(app.uninstallItems.dropFirst()) }

    private func seed() throws {
        try install("apps/Tool.app", "com.acme.tool")
        try fill("home/Library/Application Support/com.acme.tool/db")
        try fill("home/Library/Containers/com.acme.tool/Data/db")
        try fill("home/Library/Caches/com.acme.tool/blob")
        try fill("home/Library/Preferences/com.acme.tool.plist")
        try fill("home/Library/Application Support/Tool/db")
    }

    func testMovesTheAppWithItsDataAndPutsEverythingBack() throws {
        try seed()
        try fill("home/Library/Application Support/Other/db")
        let tool = try app(), before = try FileManager.default.subpathsOfDirectory(atPath: root.path).filter { !$0.hasPrefix("support") }.sorted()
        XCTAssertEqual(tool.uninstallItems.count, 6)
        XCTAssertEqual(tool.guessed.map { ($0 as NSString).lastPathComponent }, ["Tool"], "a name match has to be confirmed by hand")

        let cleaner = cleaner(), picked = related(tool).filter { !tool.guessed.contains($0.path) }
        let outcomes = cleaner.uninstall(tool.uninstallItems[0], related: picked)
        XCTAssertEqual(outcomes.count, 5)
        XCTAssertTrue(outcomes.allSatisfy { if case .done = $0 { true } else { false } }, "\(outcomes)")
        XCTAssertFalse(exists("apps/Tool.app"))
        for item in picked { XCTAssertFalse(FileManager.default.fileExists(atPath: item.path), item.path) }
        XCTAssertTrue(exists("home/Library/Application Support/Tool/db"))
        XCTAssertTrue(exists("home/Library/Application Support/Other/db"))

        let records = History(url("support")).load()
        XCTAssertEqual(Set(records.compactMap(\.batch)).count, 1)
        XCTAssertTrue(records.allSatisfy { $0.source == .apps && $0.method == .trashed && $0.batch != nil })
        for record in records { try cleaner.restore(record) }
        XCTAssertEqual(try FileManager.default.subpathsOfDirectory(atPath: root.path).filter { !$0.hasPrefix("support") && !$0.hasPrefix("bin") }.sorted(), before)
    }

    func testNothingMovesWhenTheAppCannot() throws {
        try seed()
        let tool = try app()
        let running = quiet([RunningAppInfo(name: "Tool", bundleIdentifier: "com.acme.tool")])
        XCTAssertEqual(cleaner(running).uninstall(tool.uninstallItems[0], related: related(tool)), [.skipped(.running)])
        let helper = quiet([RunningAppInfo(name: "Agent", bundleIdentifier: "com.acme.tool.agent")])
        XCTAssertEqual(cleaner(helper).uninstall(tool.uninstallItems[0], related: related(tool)), [.skipped(.running)])
        XCTAssertEqual(cleaner(refusing: "Tool.app").uninstall(tool.uninstallItems[0], related: related(tool)), [.failed("no")])

        // Replaced by another app since the scan
        try FileManager.default.removeItem(at: url("apps/Tool.app"))
        try install("apps/Tool.app", "com.acme.new")
        XCTAssertEqual(cleaner().uninstall(tool.uninstallItems[0], related: related(tool)), [.skipped(.changed)])
        try FileManager.default.removeItem(at: url("apps/Tool.app"))
        XCTAssertEqual(cleaner().uninstall(tool.uninstallItems[0], related: related(tool)), [.skipped(.missing)])
        for item in related(tool) { XCTAssertTrue(FileManager.default.fileExists(atPath: item.path), item.path) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: bin.path))
    }

    func testAnotherReleaseChannelDoesNotCountAsRunning() throws {
        try seed()
        let beta = quiet([RunningAppInfo(name: "Tool Beta", bundleIdentifier: "com.acme.tool.beta")])
        guard case .done = cleaner(beta).uninstall(try app().uninstallItems[0], related: [])[0] else { return XCTFail() }
    }

    func testStoppingLeavesTheRestAndSaysSo() throws {
        try seed()
        let tool = try app(), early = cleaner()
        XCTAssertEqual(early.uninstall(tool.uninstallItems[0], related: related(tool)) { if case .started = $0 { early.stop() } }, [.failed("cancelled")])
        XCTAssertTrue(exists("apps/Tool.app"))

        let late = cleaner()
        let outcomes = late.uninstall(tool.uninstallItems[0], related: related(tool)) { if case .finished = $0 { late.stop() } }
        XCTAssertFalse(exists("apps/Tool.app"))
        XCTAssertEqual(outcomes.count, tool.uninstallItems.count)
        XCTAssertTrue(outcomes.dropFirst().allSatisfy { $0 == .failed("cancelled") })
        for item in related(tool) { XCTAssertTrue(FileManager.default.fileExists(atPath: item.path), item.path) }
    }

    func testRefusesAnythingTheAppDoesNotSolelyOwn() throws {
        try seed()
        try install("apps/Other.app", "com.acme.other")
        try fill("home/Library/Application Support/com.acme.other/db")
        try fill("home/Library/Application Support/Adobe/Tool/db")
        try fill("home/Library/Keychains/com.acme.tool/db")
        try fill("home/Documents/com.acme.tool/db")
        try FileManager.default.createDirectory(at: url("home/Library/Logs"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: url("home/Library/Logs/com.acme.tool"), withDestinationURL: url("home/Documents"))
        let tool = try app(), library = home.path + "/Library/"
        func forged(_ path: String, id: String = "com.acme.tool", kind: Kind = .appData) -> Item {
            var item = Item(id: 0, path: path, kind: kind, label: "x", inode: Identity(path)?.inode ?? 0, verdict: .review)
            item.bundleID = id
            return item
        }
        let bad = [
            forged(library + "Application Support/com.acme.other"),
            forged(library + "Application Support/com.acme.other", id: "com.acme.other"),
            forged(library + "Application Support/Adobe"),
            forged(library + "Application Support"),
            forged(library + "Keychains/com.acme.tool"),
            forged(library + "Logs/com.acme.tool"),
            forged(library + "Application Support/com.acme.tool/../com.acme.other"),
            forged(home.path + "/Documents/com.acme.tool"),
            forged(library + "Application Support/com.acme.tool", kind: .folderItem),
        ]
        let outcomes = cleaner().uninstall(tool.uninstallItems[0], related: bad)
        XCTAssertEqual(outcomes.count, bad.count + 1)
        for (item, outcome) in zip(bad, outcomes.dropFirst()) { XCTAssertEqual(outcome, .skipped(.notAllowed), item.path) }
        for path in ["Application Support/com.acme.other/db", "Application Support/Adobe/Tool/db", "Keychains/com.acme.tool/db", "Logs/com.acme.tool"] { XCTAssertTrue(exists("home/Library/" + path), path) }
        XCTAssertTrue(exists("home/Documents/com.acme.tool/db"))
    }

    func testSharedFilesStayWhenAnotherVersionIsInstalled() throws {
        try seed()
        let alone = try app()
        // A second copy shows up after the scan, so the data now has two owners.
        try install("apps/Tool 2/Tool 2.app", "com.acme.tool")
        let outcomes = cleaner().uninstall(alone.uninstallItems[0], related: related(alone).filter { !alone.guessed.contains($0.path) })
        XCTAssertTrue(outcomes.dropFirst().allSatisfy { $0 == .skipped(.notAllowed) }, "\(outcomes)")
        XCTAssertTrue(exists("home/Library/Application Support/com.acme.tool/db"))
        let left = try app()
        XCTAssertFalse(related(left).isEmpty, "now the only owner again")
    }

    func testProtectedAppsAndOrdinaryCleaning() throws {
        try install("apps/Safe.app", "com.apple.dt.Xcode")
        try install("apps/modaClean.app", "com.modainnovation.modaclean")
        try seed()
        for id in ["com.apple.dt.Xcode", "com.modainnovation.modaclean"] {
            let own = try app(id)
            XCTAssertFalse(own.canUninstall)
            XCTAssertEqual(cleaner().uninstall(own.uninstallItems[0], related: []), [.skipped(.notAllowed)])
        }
        // The regular cleaning path must refuse uninstall items, whatever they claim.
        let tool = try app()
        XCTAssertTrue(cleaner().clean(tool.uninstallItems).allSatisfy { $0 == .skipped(.notAllowed) })
        XCTAssertTrue(exists("apps/Tool.app"))
        XCTAssertTrue(exists("home/Library/Preferences/com.acme.tool.plist"))
    }

    func testSettingsRewrittenOnQuitStillGo() throws {
        try seed()
        let tool = try app()
        try FileManager.default.removeItem(at: url("home/Library/Preferences/com.acme.tool.plist"))
        try fill("home/Library/Preferences/com.acme.tool.plist", 90_000)
        cleaner().uninstall(tool.uninstallItems[0], related: related(tool))
        XCTAssertFalse(exists("home/Library/Preferences/com.acme.tool.plist"))
    }

    func testOldHistoryStillLoads() throws {
        let old = #"[{"id":"8E2C1C9E-1111-4222-8333-444455556666","date":0,"path":"/a","kind":"appCache","label":"a","freed":1,"method":"trashed","inode":1,"worktrees":[],"restored":false}]"#
        try FileManager.default.createDirectory(at: url("support"), withIntermediateDirectories: true)
        try Data(old.utf8).write(to: url("support/history.json"))
        XCTAssertEqual(History(url("support")).load().count, 1)
    }
}
