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

    // MARK: - Batch C: Spotlight Last Used, Multi-Version Grouping & Official Uninstaller

    func testLastUsedDateExtractionAndInjection() throws {
        let expected = Date(timeIntervalSince1970: 1_798_000_000)
        try install("apps/Tool.app", "com.acme.tool")
        var scanOptions = options
        scanOptions.runningAppsOverride = []
        let toolPath = url("apps/Tool.app").path
        let result = try XCTUnwrap(AppsScanner(
            options: scanOptions,
            support: url("support"),
            fullDiskAccess: true,
            lastUsedLookup: { path in path == toolPath ? expected : nil }
        ).run())
        XCTAssertEqual(try app(result, "com.acme.tool").lastUsed, expected)
        XCTAssertNil(AppsScanner.spotlightLastUsedDate(atPath: url("apps/Nonexistent.app").path))
    }

    func testMultiVersionGroupingPositiveNegativeAndLastUsedFirstRanking() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let yesterday = now.addingTimeInterval(-86_400)
        let twoMonthsAgo = now.addingTimeInterval(-60 * 86_400)

        func makeApp(_ name: String, _ id: String, version: String, lastUsed: Date?, size: Int64 = 1_000_000_000) -> InstalledApp {
            let path = "/Applications/\(name)/\(name).app"
            return InstalledApp(
                path: path,
                name: name,
                bundleID: id,
                version: version,
                lastUsed: lastUsed,
                body: Item(id: 0, path: path, kind: .folderItem, label: name, size: size)
            )
        }

        // Older Photoshop 2026 used yesterday MUST outrank unopened newer Photoshop 2027.
        let ps2026 = makeApp("Adobe Photoshop 2026", "com.adobe.Photoshop", version: "27.1", lastUsed: yesterday, size: 4_200_000_000)
        let ps2027 = makeApp("Adobe Photoshop 2027", "com.adobe.Photoshop", version: "28.0", lastUsed: nil, size: 4_600_000_000)
        let ai2026 = makeApp("Adobe Illustrator 2026", "com.adobe.illustrator", version: "30.0", lastUsed: twoMonthsAgo, size: 3_100_000_000)
        let blender42 = makeApp("Blender 4.2", "org.blenderfoundation.blender", version: "4.2", lastUsed: yesterday)
        let blender43 = makeApp("Blender 4.3", "org.blenderfoundation.blender", version: "4.3", lastUsed: twoMonthsAgo)
        let xcode16 = makeApp("Xcode 16", "com.apple.dt.Xcode", version: "16.4", lastUsed: twoMonthsAgo)
        let xcode26 = makeApp("Xcode 26", "com.apple.dt.Xcode", version: "26.0", lastUsed: yesterday)
        let chrome = makeApp("Google Chrome", "com.google.Chrome", version: "130", lastUsed: yesterday)
        let canary = makeApp("Google Chrome Canary", "com.google.Chrome.canary", version: "132", lastUsed: yesterday)
        let cinema4D = makeApp("Cinema 4D", "net.maxon.cinema4d", version: "2026", lastUsed: yesterday)
        let studioA = makeApp("Studio 1", "com.alpha.studio", version: "1.0", lastUsed: yesterday)
        let studioB = makeApp("Studio 2", "com.beta.studio", version: "2.0", lastUsed: twoMonthsAgo)

        let all = [ps2027, ps2026, ai2026, blender43, blender42, xcode16, xcode26, chrome, canary, cinema4D, studioA, studioB]
        let families = AppsScanner.multiVersionFamilies(in: all)

        XCTAssertEqual(Set(families.map(\.displayName)), ["Adobe Photoshop", "Blender", "Xcode"])

        let photoshop = families.first { $0.displayName == "Adobe Photoshop" }!
        XCTAssertEqual(photoshop.apps.map(\.name), ["Adobe Photoshop 2026", "Adobe Photoshop 2027"])
        XCTAssertEqual(photoshop.mostRecentlyUsedPath, ps2026.path)

        let blender = families.first { $0.displayName == "Blender" }!
        XCTAssertEqual(blender.apps.map(\.name), ["Blender 4.2", "Blender 4.3"])
        XCTAssertEqual(blender.mostRecentlyUsedPath, blender42.path)

        let xcode = families.first { $0.displayName == "Xcode" }!
        XCTAssertEqual(xcode.apps.map(\.name), ["Xcode 26", "Xcode 16"])
        XCTAssertEqual(xcode.mostRecentlyUsedPath, xcode26.path)

        // Negative non-collision checks
        XCTAssertEqual(AppsScanner.normalizedProductFamily(name: "Adobe Photoshop 2026").key, "adobe photoshop")
        XCTAssertEqual(AppsScanner.normalizedProductFamily(name: "Adobe Illustrator 2026").key, "adobe illustrator")
        XCTAssertEqual(AppsScanner.normalizedProductFamily(name: "Cinema 4D").key, "cinema 4d")
        XCTAssertEqual(AppsScanner.normalizedProductFamily(name: "Google Chrome Canary").key, "google chrome canary")
    }

    func testOfficialUninstallerDetectionAndLegacyCodableDecoding() throws {
        try install("apps/Adobe Photoshop 2027/Adobe Photoshop 2027.app", "com.adobe.Photoshop")
        try install("apps/Adobe Photoshop 2027/Uninstall Adobe Photoshop 2027.app", "com.adobe.uninstall")
        try install("apps/Audio Suite/SynthApp.app", "com.acme.synth")
        try install("apps/Audio Suite/Uninstaller.app", "com.acme.synth.uninstaller")
        try install("apps/Utilities/HelperTool.app", "com.acme.helper")
        try install("apps/Utilities/Uninstall Unrelated.app", "com.acme.unrelated.uninstaller")
        try install("apps/Utilities/Uninstaller.app", "com.acme.utilities.uninstaller")
        try install("apps/Uninstall OtherTool.app", "com.acme.other.uninstaller")
        try install("apps/PlainApp.app", "com.acme.plain")

        var scanOptions = options
        scanOptions.runningAppsOverride = []
        let result = try XCTUnwrap(AppsScanner(options: scanOptions, support: url("support"), fullDiskAccess: true).run())

        let photoshop = try app(result, "com.adobe.Photoshop")
        XCTAssertEqual(photoshop.officialUninstaller?.kind, .adobeCreativeCloud)
        XCTAssertEqual(photoshop.officialUninstaller?.managerName, "Adobe Creative Cloud")
        XCTAssertTrue(photoshop.officialUninstaller?.uninstallerPath?.hasSuffix("Uninstall Adobe Photoshop 2027.app") == true)

        let synth = try app(result, "com.acme.synth")
        XCTAssertEqual(synth.officialUninstaller?.kind, .bundledUninstaller)
        XCTAssertTrue(synth.officialUninstaller?.uninstallerPath?.hasSuffix("Uninstaller.app") == true)

        let helper = try app(result, "com.acme.helper")
        XCTAssertNil(helper.officialUninstaller, "Unrelated or generic uninstallers in shared Utilities folder must not attach")

        let plain = try app(result, "com.acme.plain")
        XCTAssertNil(plain.officialUninstaller, "Unrelated root uninstaller must not attach to ordinary apps")

        // Backward-compatible decoding without `lastUsed` or `officialUninstaller`.
        let legacyJSON = """
        {
          "path": "/Applications/Legacy.app",
          "name": "Legacy",
          "bundleID": "com.acme.legacy",
          "body": { "id": 0, "path": "/Applications/Legacy.app", "kind": "folderItem", "label": "Legacy", "freed": 0, "size": 1024, "files": 1, "inode": 1, "repositories": [], "reasons": [] },
          "caches": [],
          "data": [],
          "shared": [],
          "guessed": [],
          "systemParts": [],
          "needsAdmin": false
        }
        """
        let decoded = try JSONDecoder().decode(InstalledApp.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(decoded.lastUsed)
        XCTAssertNil(decoded.officialUninstaller)
    }
}
