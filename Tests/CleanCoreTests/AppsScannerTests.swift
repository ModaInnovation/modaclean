@testable import CleanCore
import Foundation
import XCTest

final class AppsScannerTests: Fixture {
    private func fill(_ path: String, _ bytes: Int) throws {
        try FileManager.default.createDirectory(at: url(path).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x7A, count: bytes).write(to: url(path))
        try age(url(path))
    }

    private func install(_ path: String, _ id: String, bytes: Int = 200_000) throws {
        let info = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": id, "CFBundleShortVersionString": "1.2"], format: .xml, options: 0)
        try fill(path + "/Contents/MacOS/main", bytes)
        try info.write(to: url(path + "/Contents/Info.plist"))
    }

    private func measure(access: Bool = true, running: [RunningAppInfo] = []) throws -> AppsResult {
        var options = options
        options.runningAppsOverride = running
        return try XCTUnwrap(AppsScanner(options: options, support: url("support"), fullDiskAccess: access).run())
    }

    private func app(_ result: AppsResult, _ id: String) throws -> InstalledApp { try XCTUnwrap(result.apps.first { $0.bundleID == id }, id) }

    // MARK: - Matching

    func testMatching() {
        let ids = ["com.electron.lark", "com.google.Chrome", "com.lightpillar.Mosaic-setapp", "ru.keepcoder.Telegram", "com.docker.docker", "com.microsoft.VSCode"]
        let names = ["Lark", "Google Chrome", "Mosaic", "Telegram", "Docker", "Code"]
        let matcher = AppMatcher(zip(ids, names).map { .init(bundleID: $0, names: [$1]) })
        func owner(_ entry: String) -> String? { matcher.owners(of: entry).first.map { ids[$0] } }

        // Bundle ID, helpers, and file suffixes
        XCTAssertEqual(owner("com.google.Chrome"), "com.google.Chrome")
        XCTAssertEqual(owner("com.google.chrome.helper"), "com.google.Chrome")
        XCTAssertEqual(owner("com.electron.lark.plist"), "com.electron.lark")
        XCTAssertEqual(owner("com.electron.lark.ShipIt"), "com.electron.lark")
        XCTAssertEqual(owner("6N38VWS5BX.ru.keepcoder.Telegram"), "ru.keepcoder.Telegram")
        // Setapp editions keep the original folder names.
        XCTAssertEqual(owner("com.lightpillar.Mosaic"), "com.lightpillar.Mosaic-setapp")
        XCTAssertEqual(owner("79RR9LPM2N.group.com.lightpillar.mosaic"), "com.lightpillar.Mosaic-setapp")
        // Known folder names, and the app’s own name
        XCTAssertEqual(owner("LarkShell"), "com.electron.lark")
        XCTAssertEqual(owner("Google/Chrome"), "com.google.Chrome")
        XCTAssertEqual(owner("Docker Desktop"), "com.docker.docker")
        XCTAssertEqual(owner("Code"), "com.microsoft.VSCode")
        XCTAssertEqual(owner("mosaic-updater"), "com.lightpillar.Mosaic-setapp")

        // Close, but someone else’s
        for entry in ["com.google.Chrome.canary", "Google/Chrome Canary", "Google/GoogleUpdater", "com.google.ChromeRemoteDesktop", "Telegram Desktop", "Codex", "com", "com.google", "LarkInternational", "com.electron"] {
            XCTAssertNil(owner(entry), entry)
        }
    }

    func testFirefoxEditionsShareTheirProfiles() {
        let both = AppMatcher([.init(bundleID: "org.mozilla.firefox", names: ["Firefox"]), .init(bundleID: "org.mozilla.firefoxdeveloperedition", names: ["Firefox Developer Edition"])])
        XCTAssertEqual(both.owners(of: "Firefox"), [0, 1])
        XCTAssertEqual(AppMatcher([.init(bundleID: "org.mozilla.nightly", names: ["Firefox Nightly"])]).owners(of: "Firefox"), [0])
        XCTAssertEqual(AppMatcher([.init(bundleID: "com.acme.tool", names: ["Tool"])]).owners(of: "Firefox"), [])
    }

    func testLongestBundleIDWins() {
        let matcher = AppMatcher([.init(bundleID: "com.acme.tool", names: ["Tool"]), .init(bundleID: "com.acme.tool.pro", names: ["Tool Pro"])])
        XCTAssertEqual(matcher.owners(of: "com.acme.tool.pro.helper"), [1])
        XCTAssertEqual(matcher.owners(of: "com.acme.tool.helper"), [0])
    }

    // MARK: - Scanning

    func testEachAppGetsItsOwnCachesAndData() throws {
        try install("apps/Tool.app", "com.acme.tool")
        try install("apps/Suite/Other.app", "com.acme.other")
        try fill("home/Library/Caches/com.acme.tool/blob", 300_000)
        try fill("home/Library/Application Support/Tool/db", 400_000)
        try fill("home/Library/Preferences/com.acme.tool.plist", 1_000)
        try fill("home/Library/Containers/com.acme.other/Data/blob", 500_000)
        try fill("home/Library/Application Support/Gone App/db", 12_000_000)
        try fill("home/Library/Application Support/com.apple.thing/db", 12_000_000)
        let before = try fingerprint()
        let result = try measure()
        XCTAssertEqual(try fingerprint(), before)

        let tool = try app(result, "com.acme.tool"), other = try app(result, "com.acme.other")
        XCTAssertEqual(tool.version, "1.2")
        XCTAssertEqual(tool.caches.map(\.label), ["com.acme.tool"])
        XCTAssertEqual(tool.caches.first?.verdict, .safe)
        XCTAssertEqual(Set(tool.data.map(\.label)), ["Tool", "com.acme.tool.plist"])
        XCTAssertTrue(tool.data.allSatisfy { $0.verdict == nil }, "data is never cleanable")
        XCTAssertEqual(tool.size, tool.body.size + tool.cacheSize + tool.dataSize)
        XCTAssertGreaterThanOrEqual(other.dataSize, 500_000)
        XCTAssertEqual(result.unclaimed.map(\.label), ["Gone App"])
        XCTAssertTrue(result.unclaimed.allSatisfy { $0.verdict == nil })
    }

    func testCleaningCachesLeavesTheAppAndItsData() throws {
        try install("apps/Tool.app", "com.acme.tool")
        try fill("home/Library/Caches/com.acme.tool/blob", 300_000)
        try fill("home/Library/Application Support/Tool/db", 400_000)
        let tool = try app(measure(), "com.acme.tool"), bin = url("bin")
        var options = options
        options.runningAppsOverride = []
        let cleaner = Cleaner(options: options, support: url("support")) { file in
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            let target = bin.appendingPathComponent(file.lastPathComponent)
            try FileManager.default.moveItem(at: file, to: target)
            return target
        }
        cleaner.clean([tool.body] + tool.data + tool.caches)
        XCTAssertFalse(FileManager.default.fileExists(atPath: tool.caches[0].path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: bin.appendingPathComponent("com.acme.tool").path))
        for item in [tool.body] + tool.data { XCTAssertTrue(FileManager.default.fileExists(atPath: item.path), item.path) }
    }

    func testRunningAppsKeepTheirCaches() throws {
        try install("apps/Tool.app", "com.acme.tool")
        try fill("home/Library/Caches/com.acme.tool/blob", 300_000)
        let tool = try app(measure(running: [RunningAppInfo(name: "Tool", bundleIdentifier: "com.acme.tool")]), "com.acme.tool")
        XCTAssertEqual(tool.caches.first?.verdict, .inUse)
    }

    func testContainersWithoutPermissionAreNotCounted() throws {
        try install("apps/Tool.app", "com.acme.tool")
        try fill("home/Library/Containers/com.acme.tool/Data/blob", 500_000)
        let limited = try app(measure(access: false), "com.acme.tool"), full = try app(measure(), "com.acme.tool")
        XCTAssertTrue(limited.incomplete)
        XCTAssertEqual(limited.dataSize, 0)
        XCTAssertFalse(full.incomplete)
        XCTAssertGreaterThanOrEqual(full.dataSize, 500_000)
    }

    func testFoldersSharedByTwoVersionsAreNotAddedToEither() throws {
        try install("apps/Photo 2026/Photo 2026.app", "com.acme.photo")
        try install("apps/Photo 2027/Photo 2027.app", "com.acme.photo")
        try fill("home/Library/Caches/com.acme.photo/blob", 300_000)
        let apps = try measure().apps
        XCTAssertEqual(apps.count, 2)
        for app in apps {
            XCTAssertEqual(app.caches.count, 1)
            XCTAssertEqual(app.shared, Set(app.caches.map(\.path)))
            XCTAssertEqual(app.cacheSize, 0)
        }
    }

    func testVendorFoldersAreCountedOnce() throws {
        try install("apps/Editor.app", "com.adobe.editor")
        try fill("home/Library/Caches/Adobe/Welcome/blob", 12_000_000)
        XCTAssertEqual(try measure().unclaimed.map(\.label), ["Adobe"])
    }

    func testRemoveAndCancel() throws {
        try install("apps/Tool.app", "com.acme.tool")
        try fill("home/Library/Caches/com.acme.tool/blob", 300_000)
        var result = try measure()
        result.remove([home.path + "/Library/Caches/com.acme.tool"])
        XCTAssertEqual(result.apps[0].size, result.apps[0].body.size)

        let scanner = AppsScanner(options: options, support: url("support"))
        scanner.cancel()
        XCTAssertNil(scanner.run())
    }
}
