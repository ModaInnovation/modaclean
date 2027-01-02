@testable import CleanCore
@testable import modaClean
import ModaAppCore
import ModaDesign
import ModaDiagnostics
import ModaPermissions
import SwiftUI
import XCTest

@MainActor
final class ModelTests: XCTestCase {
    private func item(_ id: Int, _ path: String, _ kind: Kind = .artifact, _ verdict: Verdict = .safe, freed: Int64 = 50_000_000, parent: Int? = nil) -> Item {
        var item = Item(id: id, path: path, kind: kind, label: (path as NSString).lastPathComponent, parent: parent)
        item.freed = freed
        item.size = freed
        item.verdict = verdict
        item.reasons = [verdict == .safe ? .regenerable : verdict == .keep ? .noRemote : verdict == .inUse ? .usedBy("zsh") : .notGit]
        return item
    }

    private func model(_ items: [Item], bundles: [SharedBundle] = []) -> CleanModel {
        let model = CleanModel(store: ScanStore(url: nil))
        model.show(ScanResult(items: items, bundles: bundles, stats: ScanStats(), skippedFolders: []), date: Date())
        return model
    }

    func testOnlySafeItemsStartSelectedAndHeldBackItemsCannotBe() {
        let items = [item(0, "/a"), item(1, "/b", .temporary, .review), item(2, "/c", .worktree, .keep), item(3, "/d", .worktree, .inUse)]
        let model = model(items)
        XCTAssertEqual(model.selection.map(\.path), ["/a"])
        model.set(items, true)
        XCTAssertEqual(Set(model.selection.map(\.path)), ["/a", "/b"])
        for held in items[2...] {
            model.toggle(held)
            XCTAssertFalse(model.isSelected(held))
        }
    }

    func testChoicesSurviveRescan() {
        let safe = item(0, "/a"), review = item(1, "/b", .temporary, .review)
        let model = model([safe, review])
        model.toggle(safe)
        model.toggle(review)
        model.show(ScanResult(items: [item(7, "/b", .temporary, .keep), item(8, "/a")], bundles: [], stats: ScanStats(), skippedFolders: []), date: Date())
        XCTAssertTrue(model.selection.isEmpty)
    }

    func testContentsOfCleanedFolderAreNotCountedTwice() {
        let model = model([item(0, "/t", .worktree, .safe, freed: 10), item(1, "/t/node_modules", freed: 100, parent: 0),
                           item(2, "/k", .worktree, .keep, freed: 10), item(3, "/k/node_modules", freed: 1000, parent: 2)])
        XCTAssertEqual(Set(model.all.map(\.path)), ["/t", "/k/node_modules"])
        XCTAssertEqual(model.selected.freed, 1110)
        XCTAssertEqual(model.selected.count, 2)
    }

    func testSharedSpaceOnlyCountsWhenAllCopiesAreSelected() {
        let one = item(0, "/a", freed: 0), two = item(1, "/b", freed: 0)
        let model = model([one, two], bundles: [SharedBundle(items: [0, 1], bytes: 500)])
        XCTAssertEqual(model.selected.freed, 500)
        model.toggle(one)
        XCTAssertEqual(model.selected.freed, 0)
    }

    func testSmallItemsFoldAndFilterFindsThem() {
        let model = model((0..<40).map { item($0, "/p\($0)/x", freed: $0 < 5 ? 100_000_000 : 1000) })
        XCTAssertEqual(model.groups.first?.main.count, 5)
        XCTAssertEqual(model.groups.first?.small.count, 35)
        XCTAssertEqual(model.visible.count, 5)
        model.query = "p39"
        XCTAssertEqual(model.visible.map(\.path), ["/p39/x"])
    }

    func testTreemapAreasMatchValuesAndStayInside() {
        let bounds = CGRect(x: 10, y: 20, width: 640, height: 300)
        let values = (1...40).map { Double($0 * $0) }.reversed() as [Double]
        let frames = Treemap.layout(values, in: bounds), unit = bounds.width * bounds.height / values.reduce(0, +)
        for (index, frame) in frames.enumerated() {
            XCTAssertEqual(frame.width * frame.height, values[index] * unit, accuracy: 0.5)
            XCTAssertTrue(bounds.insetBy(dx: -0.01, dy: -0.01).contains(frame))
            for other in frames[(index + 1)...] { XCTAssertTrue(frame.insetBy(dx: 0.01, dy: 0.01).intersection(other).isEmpty) }
        }
        XCTAssertEqual(Treemap.layout([], in: bounds), [])
        XCTAssertEqual(Treemap.layout([0, 0], in: bounds), [.zero, .zero])
    }

    func testMapOpensItemEvenWhenFolded() throws {
        let model = model((0..<60).map { item($0, "/p\($0)/x", freed: $0 < 5 ? 100_000_000 : Int64(9_000_000 - $0)) })
        let block = try XCTUnwrap(model.overview.first)
        XCTAssertEqual(block.bytes, model.all.reduce(0) { $0 + $1.freed })
        let tile = try XCTUnwrap(block.tiles.first { $0.item != nil && $0.bytes < 10_000_000 })
        model.open(tile)
        XCTAssertEqual(model.page, .verdict(.safe))
        XCTAssertTrue(model.visible.contains { $0.path == model.focused })
        XCTAssertTrue(model.isSelected(tile))
        model.toggle(try XCTUnwrap(tile.item))
        XCTAssertFalse(model.isSelected(tile))
    }

    func testLastScanIsRestoredWithoutAutoScanningWhenDisabled() throws {
        let suite = "modaCleanTests.manualLaunch"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = ScanStore(url: folder.appendingPathComponent("scan.json"))
        // Old scan (> 10 minutes ago) must NOT trigger auto-scan when autoScanOnLaunch is false (default).
        store.save(.init(date: Date(timeIntervalSinceNow: -3600), includesProtected: false, result: ScanResult(items: [item(0, "/a")], bundles: [], stats: ScanStats(), skippedFolders: [])))
        let mode = try FileManager.default.attributesOfItem(atPath: try XCTUnwrap(store.url).path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)

        let model = CleanModel(store: store, defaults: defaults)
        XCTAssertFalse(model.autoScanOnLaunch)
        XCTAssertEqual(model.mode, .devAI)
        model.start()
        XCTAssertFalse(model.scanning)
        XCTAssertEqual(model.all.map(\.path), ["/a"])

        // When enabled and stale, launch DOES start scanning.
        let emptyModel = CleanModel(store: ScanStore(url: nil), defaults: defaults)
        emptyModel.setAutoScanOnLaunch(true)
        emptyModel.start()
        XCTAssertTrue(emptyModel.scanning)
        emptyModel.cancel()
    }

    func testModePersistenceSwitchingPreservesStateAndNeverAutoScans() throws {
        let suite = "modaCleanTests.modes"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let model = CleanModel(store: ScanStore(url: nil), defaults: defaults)
        XCTAssertEqual(model.mode, .devAI)
        model.show(ScanResult(items: [item(0, "/dev/node_modules")], bundles: [], stats: ScanStats(), skippedFolders: []), date: Date())
        model.mode = .mac
        XCTAssertFalse(model.scanning)
        XCTAssertEqual(defaults.string(forKey: CleanModel.modeKey), CleanMode.mac.rawValue)

        let macJunk = Item(id: 0, path: "/tmp/cache", kind: .appCache, label: "DemoCache", freed: 40_000_000, size: 40_000_000, verdict: .safe, reasons: [.appCache])
        let bigFile = Item(id: 1, path: "/tmp/video.mp4", kind: .largeFile, label: "video.mp4", freed: 200_000_000, size: 200_000_000, modified: Date(timeIntervalSinceNow: -120 * 86400), fileKind: .video, verdict: .review, reasons: [.largeFile])
        model.showMac(MacScanResult(
            junk: ScanResult(items: [macJunk], bundles: [], stats: ScanStats(), skippedFolders: []),
            large: ScanResult(items: [bigFile], bundles: [], stats: ScanStats(), skippedFolders: []),
            trashUnreadable: false,
            stats: ScanStats(),
            skippedFolders: []
        ), date: Date())
        XCTAssertEqual(model.macJunkSummary.count, 1)
        XCTAssertEqual(model.macLargeSummary.count, 1)

        // Switching back preserves Dev & AI state and does not trigger scan.
        model.mode = .devAI
        XCTAssertFalse(model.scanning)
        XCTAssertEqual(model.summaries[.safe]?.count, 1)
        model.mode = .mac
        XCTAssertEqual(model.macJunkSummary.count, 1)

        // New instance restores persisted mode.
        let reloaded = CleanModel(store: ScanStore(url: nil), defaults: defaults)
        XCTAssertEqual(reloaded.mode, .mac)
    }

    func testLargeFileFiltersReactInstantlyWithZeroAutoSelection() {
        let model = CleanModel(store: ScanStore(url: nil))
        let now = Date()
        let files = [
            Item(id: 0, path: "/a/small.mp4", kind: .largeFile, label: "small.mp4", freed: 60_000_000, size: 60_000_000, modified: now, fileKind: .video, verdict: .review, reasons: [.largeFile]),
            Item(id: 1, path: "/a/mid.dmg", kind: .largeFile, label: "mid.dmg", freed: 250_000_000, size: 250_000_000, modified: now.addingTimeInterval(-60 * 86400), fileKind: .diskImage, verdict: .review, reasons: [.largeFile]),
            Item(id: 2, path: "/a/huge.zip", kind: .largeFile, label: "huge.zip", freed: 1_500_000_000, size: 1_500_000_000, modified: now.addingTimeInterval(-400 * 86400), fileKind: .archive, verdict: .review, reasons: [.largeFile]),
        ]
        model.mode = .mac
        model.showMac(MacScanResult(
            junk: ScanResult(items: [], bundles: [], stats: ScanStats(), skippedFolders: []),
            large: ScanResult(items: files, bundles: [], stats: ScanStats(), skippedFolders: []),
            trashUnreadable: false,
            stats: ScanStats(),
            skippedFolders: []
        ), date: now)

        // Defaults: 100 MB+, Any time, All kinds, Largest; ZERO pre-selection.
        XCTAssertEqual(model.largeSizeFilter, .mb100)
        XCTAssertEqual(model.largeAgeFilter, .any)
        XCTAssertEqual(model.largeKindFilter, .all)
        XCTAssertEqual(model.largeSort, .largest)
        XCTAssertEqual(model.filteredLargeFiles.map(\.label), ["huge.zip", "mid.dmg"])
        XCTAssertTrue(model.selection.isEmpty)

        model.largeSizeFilter = .mb50
        XCTAssertEqual(model.filteredLargeFiles.count, 3)

        model.largeAgeFilter = .days30
        XCTAssertEqual(model.filteredLargeFiles.map(\.label), ["huge.zip", "mid.dmg"])

        model.largeAgeFilter = .year1
        XCTAssertEqual(model.filteredLargeFiles.map(\.label), ["huge.zip"])

        model.largeAgeFilter = .any
        model.largeKindFilter = .diskImage
        XCTAssertEqual(model.filteredLargeFiles.map(\.label), ["mid.dmg"])

        model.largeKindFilter = .all
        model.largeSort = .name
        XCTAssertEqual(model.filteredLargeFiles.map(\.label), ["huge.zip", "mid.dmg", "small.mp4"])
    }

    func testCleanRescueAndPutBack() async throws {
        let folder = URL(fileURLWithPath: "/private/tmp/modaclean-model-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        func write(_ path: String, _ text: String) throws {
            let file = folder.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: file)
        }
        try write("home/app/package.json", "{}")
        try write("home/app/node_modules/x.js", String(repeating: "x", count: 50_000))
        try write("home/kept/package.json", "{}")
        try write("home/kept/node_modules/x.js", String(repeating: "x", count: 50_000))
        try write("tmp/job/repo/a.txt", "only here")
        let git = Process()
        git.executableURL = URL(fileURLWithPath: try XCTUnwrap(GitInspector.shared).executable)
        git.arguments = ["init", "-q", folder.appendingPathComponent("tmp/job/repo").path]
        try git.run()
        git.waitUntilExit()

        var options = ScanOptions()
        options.home = folder.appendingPathComponent("home").path
        options.temporaryRoots = [folder.appendingPathComponent("tmp").path]
        options.userTemporary = nil
        let support = folder.appendingPathComponent("support"), bin = folder.appendingPathComponent("bin")
        let cleaner = Cleaner(options: options, support: support) { url in
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            let target = bin.appendingPathComponent(url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: target)
            return target
        }
        let suite = "modaCleanTests.flow"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        func make() -> CleanModel { CleanModel(store: ScanStore(url: support.appendingPathComponent("scan.json")), options: options, support: support, cleaner: cleaner, defaults: defaults) }
        let model = make()
        model.rescan()
        while model.scanning { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(model.selected.count, 2)
        model.toggle(try XCTUnwrap(model.all.first { $0.path.contains("/kept/") }))

        model.rescan()
        await model.clean()
        let report = try XCTUnwrap(model.report)
        XCTAssertEqual(report.done.count, 1)
        XCTAssertTrue(report.skipped.isEmpty)
        XCTAssertGreaterThan(report.erased, 49_000)
        XCTAssertNil(model.progress)
        XCTAssertFalse(FileManager.default.fileExists(atPath: options.home + "/app/node_modules"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: options.home + "/kept/node_modules"))
        while model.scanning { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(model.all.contains { $0.path.contains("/app/") })

        model.section = .keep
        let job = try XCTUnwrap(model.all.first)
        await model.rescue(job)
        let record = try XCTUnwrap(model.report?.rescued)
        XCTAssertFalse(FileManager.default.fileExists(atPath: job.path))
        let failure = await model.restore(record)
        XCTAssertNil(failure)
        XCTAssertTrue(FileManager.default.fileExists(atPath: job.path + "/repo/a.txt"))
        XCTAssertEqual(model.history.map(\.restored), [false, true])

        let next = make()
        next.start()
        XCTAssertFalse(next.scanning, "autoScanOnLaunch defaults to false")
        XCTAssertEqual(next.selected.count, 0)
        XCTAssertEqual(next.history.count, 2)
    }

    func testSidebarPageNavigationAcrossBothModes() {
        // Dev & AI mode
        XCTAssertEqual(Page.adjacent(to: .overview, delta: -1, mode: .devAI), .overview)
        XCTAssertEqual(Page.adjacent(to: .overview, delta: 1, mode: .devAI), .verdict(.safe))
        XCTAssertEqual(Page.adjacent(to: .verdict(.review), delta: -1, mode: .devAI), .verdict(.safe))
        XCTAssertEqual(Page.adjacent(to: .verdict(.review), delta: 1, mode: .devAI), .verdict(.keep))
        XCTAssertEqual(Page.adjacent(to: .verdict(.inUse), delta: 1, mode: .devAI), .customFolder)
        XCTAssertEqual(Page.adjacent(to: .customFolder, delta: 1, mode: .devAI), .history)
        XCTAssertEqual(Page.adjacent(to: .updates, delta: -1, mode: .devAI), .general)
        XCTAssertEqual(Page.adjacent(to: .updates, delta: 1, mode: .devAI), .moreApps)
        XCTAssertEqual(Page.adjacent(to: .moreApps, delta: -1, mode: .devAI), .updates)
        XCTAssertEqual(Page.adjacent(to: .moreApps, delta: 1, mode: .devAI), .moreApps)

        // Mac mode
        XCTAssertEqual(Page.adjacent(to: .overview, delta: -1, mode: .mac), .overview)
        XCTAssertEqual(Page.adjacent(to: .overview, delta: 1, mode: .mac), .macJunk)
        XCTAssertEqual(Page.adjacent(to: .macJunk, delta: 1, mode: .mac), .largeFiles)
        XCTAssertEqual(Page.adjacent(to: .largeFiles, delta: 1, mode: .mac), .folders)
        XCTAssertEqual(Page.adjacent(to: .folders, delta: 1, mode: .mac), .apps)
        XCTAssertEqual(Page.adjacent(to: .apps, delta: 1, mode: .mac), .customFolder)
        XCTAssertEqual(Page.adjacent(to: .customFolder, delta: 1, mode: .mac), .history)
        XCTAssertEqual(Page.adjacent(to: .history, delta: 1, mode: .mac), .general)
        XCTAssertEqual(Page.adjacent(to: .updates, delta: -1, mode: .mac), .general)
        XCTAssertEqual(Page.adjacent(to: .updates, delta: 1, mode: .mac), .moreApps)
        XCTAssertEqual(Page.adjacent(to: .moreApps, delta: -1, mode: .mac), .updates)
        XCTAssertEqual(Page.adjacent(to: .moreApps, delta: 1, mode: .mac), .moreApps)
    }

    func testMainWindowMatchesModaShellStyle() {
        _ = NSApplication.shared
        let window = AppController.makeWindow(model: model([]))
        XCTAssertTrue(window.styleMask.contains(.fullSizeContentView))
        XCTAssertEqual(window.titleVisibility, .hidden)
        XCTAssertTrue(window.titlebarAppearsTransparent)
        XCTAssertEqual(window.titlebarSeparatorStyle, .none)
        XCTAssertTrue(window.isMovableByWindowBackground)
        XCTAssertEqual(window.minSize, CGSize(width: 940, height: 580))
        XCTAssertEqual(window.maxSize, CGSize(width: 1600, height: 1400))
    }

    func testVerdictColorsResolveAcrossAppearances() throws {
        func rgb(_ color: NSColor, _ name: NSAppearance.Name) throws -> [CGFloat] {
            let appearance = try XCTUnwrap(NSAppearance(named: name))
            var components: [CGFloat] = []
            appearance.performAsCurrentDrawingAppearance {
                let resolved = color.usingColorSpace(.sRGB) ?? color
                components = [resolved.redComponent, resolved.greenComponent, resolved.blueComponent]
            }
            return components
        }
        for verdict in Verdict.allCases {
            let light = try rgb(verdict.nsColor, .aqua)
            let dark = try rgb(verdict.nsColor, .darkAqua)
            XCTAssertNotEqual(light, dark)
            XCTAssertGreaterThan(dark.reduce(0, +), light.reduce(0, +))
        }
    }

    /// Render representative UI screenshots using `MODACLEAN_RENDER=<dir> swift test --filter testRenderPages`.
    func testRenderPages() async throws {
        guard let directory = ProcessInfo.processInfo.environment["MODACLEAN_RENDER"] else { throw XCTSkip("MODACLEAN_RENDER not set") }
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        _ = NSApplication.shared
        let previousIcon = NSApplication.shared.applicationIconImage
        defer { NSApplication.shared.applicationIconImage = previousIcon }
        if Bundle.main.bundleURL.pathExtension != "app" {
            let iconURL = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("Resources/modaClean.png")
            if let icon = NSImage(contentsOf: iconURL) {
                NSApplication.shared.applicationIconImage = icon
            }
        }
        ModaTheme.registerBrandFont()
        defer { ModaLocale.shared.preference = .system }

        let demo = CleanModel(store: ScanStore(url: nil))
        let now = Date()
        let junkItems = [
            Item(id: 0, path: "/Users/demo/Library/Caches/com.figma.Desktop", kind: .appCache, label: "com.figma.Desktop", freed: 1_820_000_000, size: 1_820_000_000, files: 1420, modified: now.addingTimeInterval(-3 * 86400), verdict: .safe, reasons: [.appCache]),
            Item(id: 1, path: "/Users/demo/Library/Caches/com.spotify.client", kind: .appCache, label: "com.spotify.client", freed: 940_000_000, size: 940_000_000, files: 680, modified: now.addingTimeInterval(-1 * 86400), verdict: .inUse, reasons: [.appRunning("Spotify")]),
            Item(id: 2, path: "/Users/demo/Library/Caches/Google/Chrome", kind: .browserCache, label: "Google Chrome", freed: 2_310_000_000, size: 2_310_000_000, files: 4120, modified: now.addingTimeInterval(-2 * 86400), verdict: .safe, reasons: [.browserCache]),
            Item(id: 3, path: "/Users/demo/Library/Caches/Firefox/Profiles/default/cache2", kind: .browserCache, label: "Firefox", freed: 640_000_000, size: 640_000_000, files: 910, modified: now.addingTimeInterval(-4 * 86400), verdict: .safe, reasons: [.browserCache]),
            Item(id: 4, path: "/Users/demo/Library/Logs/CoreSimulator", kind: .appLog, label: "CoreSimulator", freed: 410_000_000, size: 410_000_000, files: 120, modified: now.addingTimeInterval(-5 * 86400), verdict: .safe, reasons: [.appLog]),
            Item(id: 5, path: "/Users/demo/Downloads/Xcode-16-Beta.dmg", kind: .oldInstaller, label: "Xcode-16-Beta.dmg", freed: 3_150_000_000, size: 3_150_000_000, files: 1, modified: now.addingTimeInterval(-19 * 86400), fileKind: .diskImage, verdict: .safe, reasons: [.oldInstaller(19)]),
            Item(id: 6, path: "/Users/demo/.Trash/old-export.zip", kind: .trashItem, label: "old-export.zip", freed: 780_000_000, size: 780_000_000, files: 1, modified: now.addingTimeInterval(-7 * 86400), fileKind: .archive, verdict: .review, reasons: [.inTrash]),
        ]
        let largeItems = [
            Item(id: 10, path: "/Users/demo/Movies/Keynote-Capture.mov", kind: .largeFile, label: "Keynote-Capture.mov", freed: 4_620_000_000, size: 4_620_000_000, files: 1, modified: now.addingTimeInterval(-140 * 86400), accessed: now.addingTimeInterval(-90 * 86400), mainType: "mov", fileKind: .video, verdict: .review, reasons: [.largeFile]),
            Item(id: 11, path: "/Users/demo/Archive/design-backup-2025.zip", kind: .largeFile, label: "design-backup-2025.zip", freed: 2_840_000_000, size: 2_840_000_000, files: 1, modified: now.addingTimeInterval(-220 * 86400), accessed: now.addingTimeInterval(-210 * 86400), mainType: "zip", fileKind: .archive, verdict: .review, reasons: [.largeFile]),
            Item(id: 12, path: "/Users/demo/Downloads/ubuntu-24.04-desktop.iso", kind: .largeFile, label: "ubuntu-24.04-desktop.iso", freed: 5_900_000_000, size: 5_900_000_000, files: 1, modified: now.addingTimeInterval(-45 * 86400), accessed: now.addingTimeInterval(-45 * 86400), mainType: "iso", fileKind: .diskImage, verdict: .review, reasons: [.largeFile]),
            Item(id: 13, path: "/Users/demo/Photos/Exports/studio-shoot-raw.psd", kind: .largeFile, label: "studio-shoot-raw.psd", freed: 1_120_000_000, size: 1_120_000_000, files: 1, modified: now.addingTimeInterval(-380 * 86400), accessed: now.addingTimeInterval(-360 * 86400), mainType: "psd", fileKind: .audioImage, verdict: .review, reasons: [.largeFile]),
        ]
        var macStats = ScanStats()
        macStats.files = 27640
        macStats.directories = 1630
        macStats.seconds = 4.2
        demo.showMac(MacScanResult(
            junk: ScanResult(items: junkItems, bundles: [], stats: macStats, skippedFolders: ["/Users/demo/Downloads"]),
            large: ScanResult(items: largeItems, bundles: [], stats: ScanStats(), skippedFolders: []),
            trashUnreadable: false,
            stats: macStats,
            skippedFolders: ["/Users/demo/Downloads"]
        ), date: now)

        let customItems = [
            Item(id: 20, path: "/Volumes/SSD/Work/client-web", kind: .folderItem, label: "client-web", freed: 3_400_000_000, size: 3_400_000_000, files: 8420, modified: now.addingTimeInterval(-60 * 86400), repositories: [Repository(path: "/Volumes/SSD/Work/client-web")], verdict: .keep, reasons: [.uncommitted(3), .localCommits(2)]),
            Item(id: 21, path: "/Volumes/SSD/Work/client-web/node_modules", kind: .artifact, label: "node_modules", freed: 1_950_000_000, size: 1_950_000_000, files: 24100, modified: now.addingTimeInterval(-60 * 86400), verdict: .safe, reasons: [.regenerable]),
            Item(id: 22, path: "/Volumes/SSD/Work/promo-renders", kind: .folderItem, label: "promo-renders", freed: 5_200_000_000, size: 5_200_000_000, files: 42, modified: now.addingTimeInterval(-120 * 86400), verdict: .review, reasons: [.customFolderEntry]),
            Item(id: 23, path: "/Volumes/SSD/Work/demo-reel.mov", kind: .largeFile, label: "demo-reel.mov", freed: 2_100_000_000, size: 2_100_000_000, files: 1, modified: now.addingTimeInterval(-95 * 86400), mainType: "mov", fileKind: .video, verdict: .review, reasons: [.largeFile]),
        ]
        var customStats = ScanStats()
        customStats.files = 32563
        customStats.directories = 1840
        customStats.projects = 1
        customStats.seconds = 1.6
        demo.showCustom(CustomFolderScanResult(
            roots: ["/Volumes/SSD/Work"],
            items: customItems,
            childrenByDirectory: ["/Volumes/SSD/Work": customItems],
            bundles: [],
            stats: customStats
        ), date: now)

        // 1. Dev & AI idle landing (EN Light)
        ModaLocale.shared.preference = .english
        demo.mode = .devAI
        demo.page = .overview
        try await render(MainView(model: demo), false, "\(directory)/01-dev-idle-en-light.png", AppController.windowSize)

        // 2. Mac Overview / System Junk (zh-Hans Light)
        ModaLocale.shared.preference = .chinese
        demo.mode = .mac
        demo.page = .overview
        try await render(MainView(model: demo), false, "\(directory)/02-mac-overview-zh-light.png", AppController.windowSize)

        // 3. Large & Old Files (EN Dark)
        ModaLocale.shared.preference = .english
        demo.mode = .mac
        demo.page = .largeFiles
        demo.focused = largeItems[2].path
        try await render(MainView(model: demo), true, "\(directory)/03-large-files-en-dark.png", AppController.windowSize)

        // 4. Custom Folder (zh-Hans Dark)
        ModaLocale.shared.preference = .chinese
        demo.mode = .mac
        demo.page = .customFolder
        demo.focused = customItems[0].path
        try await render(MainView(model: demo), true, "\(directory)/04-custom-folder-zh-dark.png", AppController.windowSize)

        // 5. Folder Sizes, first level (zh-Hans Light) and inside Library (EN Dark)
        demo.page = .folders
        demo.space.show(folders(), date: now)
        demo.focused = "/Users/demo/Projects"
        try await render(MainView(model: demo), false, "\(directory)/05-folders-zh-light.png", AppController.windowSize)
        ModaLocale.shared.preference = .english
        demo.openFolder("/Users/demo/Library")
        demo.focused = "/Users/demo/Library/Caches"
        try await render(MainView(model: demo), true, "\(directory)/06-folders-library-en-dark.png", AppController.windowSize)
        try await render(MainView(model: demo), false, "\(directory)/07-folders-smallest-en-light.png", CGSize(width: 940, height: 580))

        // 8. Apps (zh-Hans Light, EN Dark, smallest window)
        ModaLocale.shared.preference = .chinese
        demo.page = .apps
        demo.apps.show(demoApps(), date: now)
        demo.set(demoApps().apps[3].caches, true)
        demo.focused = "/System/Applications/Messages.app"
        try await render(MainView(model: demo), false, "\(directory)/08-apps-zh-light.png", AppController.windowSize)
        ModaLocale.shared.preference = .english
        demo.focused = "/System/Applications/Notes.app"
        try await render(MainView(model: demo), true, "\(directory)/09-apps-en-dark.png", AppController.windowSize)
        demo.focused = AppsModel.unclaimed
        try await render(MainView(model: demo), false, "\(directory)/10-apps-unclaimed-smallest-en-light.png", CGSize(width: 940, height: 580))

        // 11. Uninstall sheet
        var leaving = demoApps().apps[3]
        leaving.guessed = ["/Users/demo/Library/Application Support/Notes"]
        leaving.systemParts = ["/Library/LaunchDaemons/com.acme.notes.plist"]
        leaving.data.append(folder("/Users/demo/Library/Containers/com.acme.notes", 0, counted: false))
        try await render(PlanSheet(plan: .uninstall(leaving), model: demo), true, "\(directory)/11-uninstall-en-dark.png", nil)
        ModaLocale.shared.preference = .chinese
        try await render(PlanSheet(plan: .uninstall(leaving), model: demo), false, "\(directory)/12-uninstall-zh-light.png", nil)
        demo.focused = leaving.path
        try await render(MainView(model: demo), false, "\(directory)/13-apps-uninstall-button-zh-light.png", AppController.windowSize)
        ModaLocale.shared.preference = .english

        // 14. Full Disk Access guide: before a scan, with results, after a trip to System Settings, and in General
        UserDefaults.standard.removeObject(forKey: "hideDiskAccessGuide")
        let state = Switch()
        ModaLocale.shared.preference = .chinese
        for (name, english) in [("zh-light", false), ("en-dark", true)] {
            ModaLocale.shared.preference = english ? .english : .chinese
            let fresh = CleanModel(store: ScanStore(url: nil), access: access(state, nil))
            fresh.mode = .mac
            fresh.page = .apps
            try await render(MainView(model: fresh), english, "\(directory)/14-access-before-\(name).png", AppController.windowSize)
            fresh.apps.show(demoApps(), date: now)
            try await render(MainView(model: fresh), english, "\(directory)/15-access-results-\(name).png", AppController.windowSize)
            try await render(MainView(model: fresh), english, "\(directory)/15b-access-smallest-\(name).png", CGSize(width: 940, height: 580))
            fresh.access.openSettings(from: .folders)
            fresh.page = .folders
            fresh.space.show(folders(), date: now)
            fresh.focused = "/Users/demo/Documents"
            try await render(MainView(model: fresh), english, "\(directory)/16-access-asked-\(name).png", CGSize(width: 940, height: 580))
            fresh.page = .general
            try await render(MainView(model: fresh), english, "\(directory)/17-access-general-\(name).png", AppController.windowSize)
        }
        ModaLocale.shared.preference = .english

        // Self-check extras (General settings & Trash warning sheet) — cleaned up or kept separate.
        if ProcessInfo.processInfo.environment["MODACLEAN_RENDER_EXTRAS"] == "1" {
            ModaLocale.shared.preference = .english
            demo.mode = .mac
            demo.page = .general
            try await render(MainView(model: demo), false, "\(directory)/extra-general-en-light.png", AppController.windowSize)

            demo.page = .macJunk
            demo.focused = junkItems[6].path
            demo.toggle(junkItems[6])
            try await render(PlanSheet(plan: .clean, model: demo), false, "\(directory)/extra-trash-plan-en-light.png", nil)

            ModaLocale.shared.preference = .chinese
            demo.page = .general
            try await render(MainView(model: demo), true, "\(directory)/extra-general-zh-dark.png", AppController.windowSize)

            let size = CGSize(width: 940, height: 580)
            let empty = ScanResult(items: [], bundles: [], stats: ScanStats(), skippedFolders: [])
            let skipped = MacScanResult(junk: empty, large: empty, trashUnreadable: true, stats: ScanStats(), skippedFolders: ["/Users/demo/Downloads"])
            for (name, dark) in [("zh-light", false), ("en-dark", true)] {
                ModaLocale.shared.preference = dark ? .english : .chinese
                let permission = Switch()
                let restricted = CleanModel(store: ScanStore(url: nil), access: access(permission, nil))
                restricted.mode = .mac
                restricted.showMac(skipped, date: now)
                try await render(MainView(model: restricted), dark, "\(directory)/trash-overview-\(name).png", size)
                restricted.page = .macJunk
                try await render(MainView(model: restricted), dark, "\(directory)/trash-denied-\(name).png", size)
                restricted.access.openSettings(from: .macJunk)
                try await render(MainView(model: restricted), dark, "\(directory)/trash-steps-\(name).png", size)
                permission.on = true
                XCTAssertTrue(restricted.access.check())
                try await render(MainView(model: restricted), dark, "\(directory)/trash-retry-\(name).png", size)
                var partial = skipped
                let unreadable = Item(id: 1, path: "/Users/demo/.Trash/archive", kind: .trashItem,
                                      label: "archive", verdict: .keep, reasons: [.unreadable(1)])
                partial.junk.items = [unreadable, junkItems[6]]
                partial.junk.trashReadIssue = .incomplete
                restricted.showMac(partial, date: now)
                restricted.focused = unreadable.path
                try await render(MainView(model: restricted), dark, "\(directory)/trash-partial-\(name).png", size)
                var record = CleanRecord(path: unreadable.path, kind: .trashItem, label: "archive", freed: 0,
                                         method: .deletedFromTrash, trashPath: "/Users/demo/pending", inode: 1, source: .macJunk)
                record.trashProgress = TrashProgress(total: 3, removed: 1)
                restricted.report = Report(partial: [record], skipped: [(junkItems[6], Wording.failure("cancelled"))])
                try await render(PlanSheet(plan: .clean, model: restricted), dark, "\(directory)/trash-incomplete-\(name).png", nil)
                restricted.history = [record]
                restricted.page = .history
                try await render(MainView(model: restricted), dark, "\(directory)/trash-history-\(name).png", size)
                let feedback = ModaFeedbackView(config: AppController.feedback)
                try await render(feedback, dark, "\(directory)/feedback-\(name).png", CGSize(width: 580, height: 620))
            }

            // Render Dev & AI Overview with Docker/APFS strip, SystemInventorySheet (Docker & APFS tabs),
            // General page with Trash Monitor enabled, and Trash Residuals confirmation sheet.
            let sampleInventory = SystemInventory(
                docker: DockerInventory(
                    status: .available,
                    entries: [
                        DockerDFEntry(category: .images, totalCount: 14, activeCount: 5, sizeBytes: 18_400_000_000, reclaimableBytes: 9_200_000_000, reclaimablePercent: 50),
                        DockerDFEntry(category: .containers, totalCount: 6, activeCount: 2, sizeBytes: 840_000_000, reclaimableBytes: 420_000_000, reclaimablePercent: 50),
                        DockerDFEntry(category: .volumes, totalCount: 9, activeCount: 3, sizeBytes: 4_100_000_000, reclaimableBytes: 1_900_000_000, reclaimablePercent: 46),
                        DockerDFEntry(category: .buildCache, totalCount: 42, activeCount: 0, sizeBytes: 12_700_000_000, reclaimableBytes: 12_700_000_000, reclaimablePercent: 100),
                    ],
                    vmDisks: [
                        DockerVMDisk(runtime: .dockerDesktop, label: "Docker Desktop", path: "/Users/demo/Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw", allocatedBytes: 36_100_000_000, logicalBytes: 64_000_000_000),
                        DockerVMDisk(runtime: .orbStack, label: "OrbStack", path: "/Users/demo/Library/Group Containers/HUAQ24HBR6.dev.orbstack/data/data.img", allocatedBytes: 8_200_000_000, logicalBytes: 64_000_000_000),
                    ]
                ),
                apfs: APFSSnapshotsInventory(
                    status: .available,
                    snapshots: [
                        APFSSnapshot(name: "com.apple.TimeMachine.2026-12-30-142530.local", dateToken: "2026-12-30-142530", date: now.addingTimeInterval(-3600), isTimeMachine: true),
                        APFSSnapshot(name: "com.apple.TimeMachine.2026-12-28-091500.local", dateToken: "2026-12-28-091500", date: now.addingTimeInterval(-2 * 86400), isTimeMachine: true),
                        APFSSnapshot(name: "com.apple.os.update-MSUPrepareUpdate", isTimeMachine: false),
                    ]
                ),
                scannedAt: now
            )
            let sampleResiduals = TrashedAppResiduals(
                appPath: "/Applications/Notes.app",
                appName: "SampleApp",
                bundleID: "com.acme.sample",
                version: "2.4",
                inode: 123,
                detectedAt: now,
                items: [
                    Item(id: 0, path: "/Users/demo/Library/Application Support/com.acme.sample", kind: .appData, label: "com.acme.sample", freed: 480_000_000, size: 480_000_000, verdict: .review),
                    Item(id: 1, path: "/Users/demo/Library/Caches/com.acme.sample", kind: .appData, label: "com.acme.sample", freed: 210_000_000, size: 210_000_000, verdict: .review),
                    Item(id: 2, path: "/Users/demo/Library/Application Support/SampleApp", kind: .appData, label: "SampleApp", freed: 64_000_000, size: 64_000_000, verdict: .review),
                ],
                guessed: ["/Users/demo/Library/Application Support/SampleApp"],
                skippedSharedCount: 1,
                uncountedCount: 1
            )
            for (name, dark, english) in [("en-light", false, true), ("zh-dark", true, false)] {
                ModaLocale.shared.preference = english ? .english : .chinese
                let invModel = CleanModel(store: ScanStore(url: nil), access: access(Switch(), nil))
                invModel.inventory.show(sampleInventory)
                invModel.mode = .devAI
                invModel.page = .overview
                try await render(MainView(model: invModel), dark, "\(directory)/dev-inventory-overview-\(name).png", AppController.windowSize)
                try await render(MainView(model: invModel), dark, "\(directory)/dev-inventory-smallest-\(name).png", CGSize(width: 940, height: 580))
                try await render(SystemInventorySheet(model: invModel, initialTab: .docker), dark, "\(directory)/inventory-docker-\(name).png", nil)
                try await render(SystemInventorySheet(model: invModel, initialTab: .apfs), dark, "\(directory)/inventory-apfs-\(name).png", nil)
                invModel.setTrashMonitorEnabled(true)
                invModel.page = .general
                try await render(MainView(model: invModel), dark, "\(directory)/general-trash-monitor-\(name).png", AppController.windowSize)
                try await render(PlanSheet(plan: .trashResiduals(sampleResiduals), model: invModel), dark, "\(directory)/trash-residuals-sheet-\(name).png", nil)
            }
        }

        ModaLocale.shared.preference = .system
    }

    func testInstallerFoundByBothMacScansIsShownAndCountedOnce() {
        let model = CleanModel(store: ScanStore(url: nil))
        let path = "/Users/demo/Downloads/Demo.dmg"
        let installer = Item(id: 0, path: path, kind: .oldInstaller, label: "Demo.dmg", freed: 240_000_000, size: 240_000_000, files: 1, verdict: .safe, reasons: [.oldInstaller(30)])
        let sameFile = Item(id: 0, path: path, kind: .largeFile, label: "Demo.dmg", freed: 240_000_000, size: 240_000_000, files: 1, verdict: .review, reasons: [.largeFile])
        let video = Item(id: 1, path: "/Users/demo/Movies/a.mov", kind: .largeFile, label: "a.mov", freed: 900_000_000, size: 900_000_000, files: 1, verdict: .review, reasons: [.largeFile])
        model.mode = .mac
        model.showMac(MacScanResult(
            junk: ScanResult(items: [installer], bundles: [], stats: ScanStats(), skippedFolders: []),
            large: ScanResult(items: [video, sameFile], bundles: [], stats: ScanStats(), skippedFolders: []),
            trashUnreadable: false, stats: ScanStats(), skippedFolders: []
        ), date: Date())

        let ids = model.macOverview.flatMap(\.tiles).map(\.id)
        XCTAssertEqual(ids.count, Set(ids).count, "Duplicate tile IDs make SwiftUI draw both tiles in one place")
        XCTAssertEqual(model.found, 1_140_000_000)
        XCTAssertEqual(model.macLargeSummary.count, 1)
    }

    func testCustomFolderNeverAutoSelectsAndDeduplicatesParentChild() {
        let model = CleanModel(store: ScanStore(url: nil))
        let parent = Item(id: 1, path: "/ext/app", kind: .folderItem, label: "app", freed: 200, size: 200, verdict: .review, reasons: [.customFolderEntry])
        let nestedArtifact = Item(id: 2, path: "/ext/app/node_modules", kind: .artifact, label: "node_modules", parent: 1, freed: 120, size: 120, verdict: .safe, reasons: [.regenerable])
        model.page = .customFolder
        model.showCustom(CustomFolderScanResult(
            roots: ["/ext"],
            items: [parent, nestedArtifact],
            childrenByDirectory: ["/ext": [parent], "/ext/app": [nestedArtifact]],
            bundles: [],
            stats: ScanStats()
        ), date: Date())

        XCTAssertTrue(model.selection.isEmpty, "Nested safe artifacts inside Custom Folder must never be auto-selected")
        model.toggle(nestedArtifact)
        XCTAssertEqual(model.selection.map(\.path), ["/ext/app/node_modules"])
        XCTAssertEqual(model.selected.freed, 120)

        model.toggle(parent)
        XCTAssertEqual(model.selection.map(\.path), ["/ext/app"], "Parent selection must subsume nested child to prevent double counting")
        XCTAssertEqual(model.selected.freed, 200)
    }

    func testMacSectionSelectionsAreIsolatedAcrossPages() {
        let model = CleanModel(store: ScanStore(url: nil))
        let cache = Item(id: 0, path: "/tmp/cache", kind: .appCache, label: "DemoCache", freed: 40_000_000, size: 40_000_000, verdict: .safe, reasons: [.appCache])
        let trash = Item(id: 1, path: "/tmp/trash-item", kind: .trashItem, label: "old.zip", freed: 10_000_000, size: 10_000_000, verdict: .review, reasons: [.inTrash])
        let big = Item(id: 2, path: "/tmp/video.mp4", kind: .largeFile, label: "video.mp4", freed: 200_000_000, size: 200_000_000, fileKind: .video, verdict: .review, reasons: [.largeFile])
        model.mode = .mac
        model.showMac(MacScanResult(
            junk: ScanResult(items: [cache, trash], bundles: [], stats: ScanStats(), skippedFolders: []),
            large: ScanResult(items: [big], bundles: [], stats: ScanStats(), skippedFolders: []),
            trashUnreadable: false,
            stats: ScanStats(),
            skippedFolders: []
        ), date: Date())

        model.page = .macJunk
        XCTAssertEqual(model.selection.map(\.path), ["/tmp/cache"])

        model.page = .largeFiles
        XCTAssertTrue(model.selection.isEmpty, "Large & Old must not inherit System Junk selections")
        model.toggle(big)
        XCTAssertEqual(model.selection.map(\.path), ["/tmp/video.mp4"])
        XCTAssertEqual(model.selected.freed, 200_000_000)

        // Filtering out the selected file drops its selection so Overview cannot delete hidden items.
        model.largeSizeFilter = .mb500
        XCTAssertTrue(model.selection.isEmpty)
        model.page = .overview
        XCTAssertEqual(model.selection.map(\.path), ["/tmp/cache"])

        model.page = .largeFiles
        model.largeSizeFilter = .mb100
        XCTAssertTrue(model.selection.isEmpty, "Hidden selection must stay cleared after widening filter")
        model.toggle(big)
        model.page = .overview
        XCTAssertEqual(Set(model.selection.map(\.path)), ["/tmp/cache", "/tmp/video.mp4"])
    }

    func testLargeFileFilterChangesDropHiddenSelectionsAndPreserveMacJunk() {
        let now = Date()
        let model = CleanModel(store: ScanStore(url: nil))
        let cache = Item(id: 0, path: "/tmp/cache", kind: .appCache, label: "Cache", freed: 20_000_000, size: 20_000_000, verdict: .safe, reasons: [.appCache])
        let trash = Item(id: 1, path: "/tmp/trash", kind: .trashItem, label: "trash.zip", freed: 10_000_000, size: 10_000_000, verdict: .review, reasons: [.inTrash])
        let vid = Item(id: 2, path: "/tmp/clip.mp4", kind: .largeFile, label: "clip.mp4", freed: 200_000_000, size: 200_000_000, modified: now.addingTimeInterval(-10 * 86400), fileKind: .video, verdict: .review, reasons: [.largeFile])
        let oldZip = Item(id: 3, path: "/tmp/old.zip", kind: .largeFile, label: "old.zip", freed: 600_000_000, size: 600_000_000, modified: now.addingTimeInterval(-120 * 86400), fileKind: .archive, verdict: .review, reasons: [.largeFile])
        model.mode = .mac
        model.showMac(MacScanResult(
            junk: ScanResult(items: [cache, trash], bundles: [], stats: ScanStats(), skippedFolders: []),
            large: ScanResult(items: [vid, oldZip], bundles: [], stats: ScanStats(), skippedFolders: []),
            trashUnreadable: false, stats: ScanStats(), skippedFolders: []
        ), date: now)

        model.page = .macJunk
        model.toggle(trash)
        model.page = .largeFiles
        model.toggle(vid)
        model.toggle(oldZip)
        model.largeSort = .name
        XCTAssertEqual(Set(model.selection.map(\.path)), [vid.path, oldZip.path])

        // Age filter drops vid; kind filter drops oldZip; Mac Junk selections remain intact.
        model.largeAgeFilter = .days90
        XCTAssertEqual(model.selection.map(\.path), [oldZip.path])
        model.largeKindFilter = .video
        XCTAssertTrue(model.selection.isEmpty)
        model.largeAgeFilter = .any
        model.largeKindFilter = .all
        XCTAssertTrue(model.selection.isEmpty)

        model.toggle(vid)
        model.largeQuery = "nonexistent"
        XCTAssertTrue(model.selection.isEmpty)
        model.largeQuery = ""
        model.page = .overview
        XCTAssertEqual(Set(model.selection.map(\.path)), [cache.path, trash.path])
    }

    func testCustomFolderMapDrillDownAndParentNavigation() {
        let model = CleanModel(store: ScanStore(url: nil))
        let folderA = Item(id: 1, path: "/ext/a/sub", kind: .folderItem, label: "sub", freed: 300, size: 300, verdict: .review, reasons: [.customFolderEntry])
        let leaf = Item(id: 2, path: "/ext/a/sub/file.mov", kind: .largeFile, label: "file.mov", freed: 200, size: 200, verdict: .review, reasons: [.largeFile])
        let folderB = Item(id: 3, path: "/ext/b", kind: .folderItem, label: "b", freed: 100, size: 100, verdict: .review, reasons: [.customFolderEntry])
        let rootA = Item(id: 0, path: "/ext/a", kind: .folderItem, label: "a", freed: 300, size: 300, verdict: .review, reasons: [.customFolderEntry])
        model.page = .customFolder
        model.showCustom(CustomFolderScanResult(
            roots: ["/ext/a", "/ext/b"],
            items: [rootA, folderB],
            childrenByDirectory: ["/ext/a": [folderA], "/ext/a/sub": [leaf], "/ext/empty": []],
            bundles: [], stats: ScanStats()
        ), date: Date())

        XCTAssertFalse(model.canNavigateCustomParent)
        model.enterCustomFolder("/ext/empty")
        XCTAssertNil(model.customCurrentPath)
        model.open(MapTile(id: rootA.path, verdict: .review, items: [rootA], bytes: 300))
        XCTAssertEqual(model.customCurrentPath, "/ext/a")
        XCTAssertTrue(model.canNavigateCustomParent)
        model.enterCustomFolder("/ext/empty")
        XCTAssertEqual(model.customCurrentPath, "/ext/a")

        model.open(MapTile(id: folderA.path, verdict: .review, items: [folderA], bytes: 300))
        XCTAssertEqual(model.customCurrentPath, "/ext/a/sub")
        XCTAssertEqual(model.customBreadcrumbs.map(\.name), ["a", "sub"])

        model.open(MapTile(id: leaf.path, verdict: .review, items: [leaf], bytes: 200))
        XCTAssertEqual(model.customCurrentPath, "/ext/a/sub")
        XCTAssertEqual(model.focused, leaf.path)

        model.navigateCustomParent()
        XCTAssertEqual(model.customCurrentPath, "/ext/a")
        model.navigateCustomParent()
        XCTAssertNil(model.customCurrentPath)
        XCTAssertFalse(model.canNavigateCustomParent)
    }

    private func folder(_ path: String, _ size: Int64, file: Bool = false, counted: Bool = true) -> Item {
        var item = Item(id: 0, path: path, kind: .folderItem, label: (path as NSString).lastPathComponent, size: size, files: file ? 1 : 40)
        item.modified = Date(timeIntervalSinceNow: -5 * 86400)
        if file { item.fileKind = FileCategory.categorize(extension: (path as NSString).pathExtension) }
        if !counted { item.reasons = [.notCounted] }
        return item
    }

    private func folders(home: String = "/Users/demo") -> SpaceResult {
        SpaceResult(home: home, total: 249_000_000_000, files: 2_184_000, children: [
            SpaceResult.top: [folder(home + "/Library", 128_000_000_000), folder("/Applications", 49_000_000_000), folder(home + "/Projects", 38_000_000_000), folder(home + "/Movies", 21_000_000_000), folder(home + "/.ollama", 9_000_000_000), folder(home + "/disk.iso", 3_000_000_000, file: true), folder(home + "/Documents", 0, counted: false)],
            home + "/Library": [folder(home + "/Library/Application Support", 62_000_000_000), folder(home + "/Library/Caches", 44_000_000_000), folder(home + "/Library/Developer", 18_000_000_000), folder(home + "/Library/Containers", 0, counted: false)],
            home + "/Projects": [folder(home + "/Projects/web", 38_000_000_000)],
            home + "/Projects/web": [folder(home + "/Projects/web/demo.mov", 38_000_000_000, file: true)],
            "/Applications": [folder("/Applications/Xcode.app", 12_000_000_000)],
        ], fullDiskAccess: false, skippedProtected: true)
    }

    func testFolderSizesBrowsing() throws {
        let model = CleanModel(store: ScanStore(url: nil))
        model.mode = .mac
        model.page = .folders
        model.space.show(folders(), date: Date())
        XCTAssertEqual(model.space.crumbs.count, 1)
        XCTAssertEqual(model.space.smallerSize, 1_000_000_000)

        let projects = try XCTUnwrap(model.space.visible.first { $0.label == "Projects" })
        model.open(MapTile(id: projects.path, verdict: .safe, items: [projects], bytes: 1))
        model.openFolder(projects.path + "/web")
        XCTAssertEqual(model.space.crumbs.compactMap(\.path), [projects.path, projects.path + "/web"])
        XCTAssertEqual(model.space.currentSize, 38_000_000_000)
        model.openFolder(projects.path + "/web/demo.mov")
        XCTAssertEqual(model.space.current, projects.path + "/web", "files don’t open")

        model.leaveFolder()
        XCTAssertEqual(model.focused, projects.path + "/web")
        model.leaveFolder()
        model.leaveFolder()
        XCTAssertEqual(model.space.current, SpaceResult.top)

        model.openFolder("/Applications")
        XCTAssertEqual(model.space.crumbs.compactMap(\.path), ["/Applications"])
        model.leaveFolder()

        // Cleaning the open folder’s only child leaves nothing to show, so the view moves up.
        model.openFolder(projects.path)
        model.space.forget([projects.path + "/web"])
        XCTAssertEqual(model.space.current, SpaceResult.top)
        XCTAssertEqual(model.space.currentSize, 211_000_000_000)
    }

    func testFolderSizesNeverSelectsAndOnlyHandsOverSafeFolders() {
        let model = CleanModel(store: ScanStore(url: nil))
        model.mode = .mac
        model.page = .folders
        let result = folders()
        model.space.show(result, date: Date())
        let all = result.children.values.flatMap { $0 }
        model.set(all, true)
        XCTAssertTrue(all.allSatisfy { !model.canSelect($0) && !model.isSelected($0) })
        XCTAssertTrue(model.selection.isEmpty)

        func target(_ path: String) -> String? { all.first { $0.path == path }.flatMap(model.space.cleanableFolder) }
        XCTAssertEqual(target("/Users/demo/Projects"), "/Users/demo/Projects")
        XCTAssertEqual(target("/Users/demo/Projects/web/demo.mov"), "/Users/demo/Projects/web")
        for path in ["/Users/demo/Library", "/Users/demo/Library/Caches", "/Applications", "/Applications/Xcode.app", "/Users/demo/disk.iso", "/Users/demo/Documents"] {
            XCTAssertNil(target(path), path)
        }
    }

    private func demoApps() -> AppsResult {
        let library = "/Users/demo/Library/"
        func cache(_ name: String, _ size: Int64, _ verdict: Verdict = .safe) -> Item {
            Item(id: 0, path: library + "Caches/" + name, kind: .appCache, label: name, freed: size, size: size, files: 900, verdict: verdict, reasons: [verdict == .inUse ? .appRunning("Chat") : .appCache])
        }
        func app(_ path: String, _ name: String, _ id: String, _ size: Int64, _ caches: [Item] = [], _ data: [Item] = [], shared: Set<String> = []) -> InstalledApp {
            InstalledApp(path: path, name: name, bundleID: id, version: "4.2", body: folder(path, size), caches: caches, data: data, shared: shared)
        }
        let common = cache("com.acme.photo", 2_070_000_000)
        return AppsResult(apps: [
            app("/System/Applications/Messages.app", "Chat", "com.acme.chat", 2_240_000_000, [cache("ChatShell", 2_530_000_000, .inUse)], [folder(library + "Application Support/ChatShell", 10_090_000_000), folder(library + "Containers/com.acme.chat", 0, counted: false)]),
            app("/System/Applications/Photos.app", "Photo 2027", "com.acme.photo", 6_580_000_000, [common], shared: [common.path]),
            app("/System/Applications/Preview.app", "Photo 2026", "com.acme.photo", 6_460_000_000, [common], shared: [common.path]),
            app("/System/Applications/Notes.app", "Notes", "com.acme.notes", 940_000_000, [cache("com.acme.notes", 480_000_000), cache("com.acme.notes.ShipIt", 120_000_000)], [folder(library + "Application Support/Notes", 510_000_000)]),
        ], unclaimed: [folder(library + "Caches/go-build", 20_900_000_000), folder(library + "Application Support/Old App", 850_000_000)], fullDiskAccess: false)
    }

    func testAppsPageSelectsOnlyCachesAndNothingByDefault() {
        let model = CleanModel(store: ScanStore(url: nil))
        model.mode = .mac
        model.page = .apps
        let result = demoApps()
        model.apps.show(result, date: Date())
        XCTAssertTrue(model.selection.isEmpty, "nothing is picked for you")

        for app in result.apps { model.set([app.body] + app.data + app.caches, true) }
        model.set(result.unclaimed, true)
        XCTAssertEqual(Set(model.selection.map(\.label)), ["com.acme.photo", "com.acme.notes", "com.acme.notes.ShipIt"], "running apps and data are left out, shared caches appear once")
        XCTAssertEqual(model.selected.freed, 2_670_000_000)

        // The choice stays on this page, and leaving System Junk’s own selection alone.
        model.page = .macJunk
        XCTAssertTrue(model.selection.isEmpty)
        model.page = .apps
        XCTAssertEqual(model.selected.count, 3)
    }

    func testAppsKeyboardFilterAndForget() {
        let model = CleanModel(store: ScanStore(url: nil))
        model.mode = .mac
        model.page = .apps
        model.apps.show(demoApps(), date: Date())
        model.move(-1)
        XCTAssertEqual(model.focused, AppsModel.unclaimed)
        model.move(-1)
        XCTAssertEqual(model.focusedItem?.path, "/System/Applications/Notes.app")

        model.apps.query = "photo"
        XCTAssertEqual(model.apps.visible.map(\.name), ["Photo 2027", "Photo 2026"])
        XCTAssertFalse(model.apps.showsUnclaimed)
        model.apps.query = ""

        model.apps.forget(["/Users/demo/Library/Caches/com.acme.notes"])
        XCTAssertEqual(model.apps.visible.last?.cacheSize, 120_000_000)
    }

    func testOldDataComesBackEvenWhenTheAppWasInstalledAgain() async throws {
        let root = URL(fileURLWithPath: "/private/tmp/modaclean-uninstall-\(UUID().uuidString)"), files = FileManager.default
        defer { try? files.removeItem(at: root) }
        func install() throws {
            let contents = root.appendingPathComponent("apps/Tool.app/Contents")
            try files.createDirectory(at: contents, withIntermediateDirectories: true)
            try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "com.acme.tool"], format: .xml, options: 0).write(to: contents.appendingPathComponent("Info.plist"))
        }
        let data = root.appendingPathComponent("home/Library/Application Support/com.acme.tool"), bin = root.appendingPathComponent("bin")
        try install()
        for folder in [data, bin] { try files.createDirectory(at: folder, withIntermediateDirectories: true) }
        try Data("kept".utf8).write(to: data.appendingPathComponent("db"))

        var options = ScanOptions()
        options.home = root.appendingPathComponent("home").path
        options.applicationFolders = [root.appendingPathComponent("apps").path]
        options.runningAppsOverride = []
        let support = root.appendingPathComponent("support")
        let cleaner = Cleaner(options: options, support: support) { file in
            let target = bin.appendingPathComponent(UUID().uuidString)
            try FileManager.default.moveItem(at: file, to: target)
            return target
        }
        let model = CleanModel(store: ScanStore(url: nil), options: options, support: support, cleaner: cleaner)
        let result = try XCTUnwrap(AppsScanner(options: options, support: support, fullDiskAccess: true).run())
        model.mode = .mac
        model.page = .apps
        model.apps.show(result, date: Date())
        await model.uninstall(result.apps[0], picked: [data.path])
        XCTAssertFalse(files.fileExists(atPath: data.path))
        XCTAssertTrue(model.apps.visible.isEmpty)
        XCTAssertEqual(HistoryView.rows(model.history).count, 1)

        try install()
        let problem = await model.restoreUninstall(model.history)
        XCTAssertNotNil(problem, "the new copy stays, and we say why the old one didn’t come back")
        XCTAssertEqual(try String(contentsOf: data.appendingPathComponent("db"), encoding: .utf8), "kept")
    }

    // MARK: - Full Disk Access

    private final class Switch {
        // ModaKit also probes the switch from a background queue.
        private let lock = NSLock()
        private var enabled = false
        var on: Bool {
            get { lock.withLock { enabled } }
            set { lock.withLock { enabled = newValue } }
        }
        var opened = 0
        var reopened = 0
    }

    private func access(_ state: Switch, _ defaults: UserDefaults?) -> DiskAccess {
        DiskAccess(defaults: defaults, monitor: PermissionMonitor(
            kinds: [.fullDiskAccess], activateAppOnGrant: false,
            checker: { _ in state.on ? .granted : .denied },
            settingsOpener: { _ in state.opened += 1; return true },
            relaunchHandler: { state.reopened += 1; return true }
        ))
    }

    private func emptySandbox() throws -> (ScanOptions, URL, UserDefaults) {
        let root = URL(fileURLWithPath: "/private/tmp/modaclean-access-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("home"), withIntermediateDirectories: true)
        var options = ScanOptions()
        options.home = root.appendingPathComponent("home").path
        options.applicationFolders = [root.appendingPathComponent("apps").path]
        options.temporaryRoots = []
        options.userTemporary = nil
        options.runningAppsOverride = []
        let suite = "modaclean-access-\(UUID().uuidString)", defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock {
            try? FileManager.default.removeItem(at: root)
            UserDefaults().removePersistentDomain(forName: suite)
        }
        return (options, root.appendingPathComponent("support"), defaults)
    }

    func testFolderAndAppScansSurviveRelaunchCancellationAndCleaning() async throws {
        let (options, support, defaults) = try emptySandbox()
        let files = FileManager.default
        let root = support.deletingLastPathComponent()
        let contents = root.appendingPathComponent("apps/Tool.app/Contents")
        let cache = root.appendingPathComponent("home/Library/Caches/com.acme.tool")
        let bin = root.appendingPathComponent("bin")
        for folder in [contents, cache, bin] {
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let info = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "com.acme.tool"], format: .xml, options: 0)
        try info.write(to: contents.appendingPathComponent("Info.plist"))
        try Data(repeating: 1, count: 11_000_000).write(to: cache.appendingPathComponent("blob"))
        let macStore = MacScanStore(url: support.appendingPathComponent("last-scan-mac.json"))
        func launch() -> CleanModel {
            let cleaner = Cleaner(options: options, support: support) { file in
                let target = bin.appendingPathComponent(file.lastPathComponent)
                try FileManager.default.moveItem(at: file, to: target)
                return target
            }
            let model = CleanModel(store: ScanStore(url: nil), macStore: macStore, options: options,
                                   support: support, cleaner: cleaner, defaults: defaults, access: access(Switch(), defaults))
            model.start()
            return model
        }
        let first = launch()
        first.mode = .mac
        for page in [Page.folders, .apps] {
            first.page = page
            XCTAssertNil(first.scannedAt)
            first.rescan()
            while first.scanning { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertNotNil(first.scannedAt)
        }
        first.set(first.apps.cleanable, true)
        XCTAssertEqual(first.selection.map(\.path), [cache.path])
        for url in [macStore.folders.url, macStore.apps.url] {
            let attributes = try files.attributesOfItem(atPath: XCTUnwrap(url).path)
            XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
        }

        let second = launch()
        XCTAssertEqual(second.space.scannedAt, first.space.scannedAt)
        XCTAssertEqual(second.apps.scannedAt, first.apps.scannedAt)
        XCTAssertEqual(second.space.stats.files, first.space.stats.files)
        XCTAssertEqual(second.apps.visible.map(\.bundleID), ["com.acme.tool"])
        XCTAssertFalse(second.apps.map.isEmpty)
        XCTAssertTrue(second.space.open(cache.deletingLastPathComponent().path))
        XCTAssertEqual(second.space.visible.map(\.path), [cache.path])
        for page in [Page.folders, .apps] {
            second.page = page
            XCTAssertFalse(second.scanning)
            XCTAssertTrue(second.selection.isEmpty)
            second.rescan()
            second.cancel()
            while second.scanning { try await Task.sleep(for: .milliseconds(10)) }
        }

        let third = launch()
        XCTAssertEqual(third.space.scannedAt, first.space.scannedAt)
        XCTAssertEqual(third.apps.scannedAt, first.apps.scannedAt)
        third.page = .apps
        third.set(third.apps.cleanable, true)
        await third.clean()
        XCTAssertFalse(files.fileExists(atPath: cache.path))
        let cleaned = launch()
        XCTAssertFalse(cleaned.space.canOpen(cache.path))
        XCTAssertEqual(cleaned.space.currentSize, third.space.currentSize)
        XCTAssertLessThan(cleaned.space.currentSize, first.space.currentSize)
        XCTAssertTrue(cleaned.apps.cleanable.isEmpty)
        XCTAssertEqual(cleaned.apps.scannedAt, first.apps.scannedAt)
        await cleaned.uninstall(try XCTUnwrap(cleaned.apps.visible.first), picked: [])
        let last = launch()
        XCTAssertNotNil(last.apps.result)
        XCTAssertTrue(last.apps.visible.isEmpty)
    }

    func testFolderAndAppCachesRespectScopeAndLoadIndependently() throws {
        let (options, support, defaults) = try emptySandbox(), state = Switch()
        let store = MacScanStore(url: support.appendingPathComponent("last-scan-mac.json"))
        func launch() -> CleanModel {
            let model = CleanModel(store: ScanStore(url: nil), macStore: store, options: options,
                                   support: support, defaults: defaults, access: access(state, defaults))
            model.start()
            return model
        }
        let date = Date(timeIntervalSinceNow: -86_400)
        store.folders.save(.init(date: date, result: folders(home: options.home)))
        store.apps.save(.init(date: date, result: demoApps()))
        let restored = launch()
        XCTAssertEqual(restored.space.scannedAt, date)
        XCTAssertEqual(restored.apps.scannedAt, date)
        XCTAssertEqual(restored.apps.visible.map(\.shared), demoApps().apps.map(\.shared))
        XCTAssertEqual(restored.apps.unclaimedSize, 21_750_000_000)

        defaults.set(true, forKey: CleanModel.protectedKey)
        let expanded = launch()
        XCTAssertEqual(expanded.space.scannedAt, date)
        XCTAssertEqual(expanded.space.result?.skippedProtected, true)
        XCTAssertFalse(expanded.space.scanning)
        XCTAssertNotNil(expanded.apps.result)
        defaults.set(false, forKey: CleanModel.protectedKey)
        try Data("broken".utf8).write(to: XCTUnwrap(store.apps.url))
        let partial = launch()
        XCTAssertNotNil(partial.space.result)
        XCTAssertNil(partial.apps.result)

        store.apps.save(.init(date: date, result: demoApps()))
        state.on = true
        let granted = launch()
        XCTAssertEqual(granted.space.scannedAt, date)
        XCTAssertEqual(granted.apps.scannedAt, date)
        XCTAssertEqual(granted.space.result?.fullDiskAccess, false)
        XCTAssertEqual(granted.apps.result?.fullDiskAccess, false)
        XCTAssertFalse(granted.apps.scanning)
        XCTAssertTrue(granted.appsIncluded.isEmpty)

        var full = demoApps()
        full.fullDiskAccess = true
        store.apps.save(.init(date: date, result: full))
        XCTAssertNotNil(launch().apps.result)
        state.on = false
        XCTAssertNil(launch().apps.result)
    }

    func testRestrictedScansReturnWhenAccessAndFolderScopeCatchUp() throws {
        let (options, support, defaults) = try emptySandbox(), state = Switch()
        let store = MacScanStore(url: support.appendingPathComponent("last-scan-mac.json"))
        let date = Date(timeIntervalSinceNow: -86_400)
        var fullFolders = folders(home: options.home)
        fullFolders.fullDiskAccess = true
        fullFolders.skippedProtected = false
        store.folders.save(.init(date: date, includesProtected: true, result: fullFolders))
        var fullApps = demoApps()
        fullApps.fullDiskAccess = true
        store.apps.save(.init(date: date, result: fullApps))

        let model = CleanModel(store: ScanStore(url: nil), macStore: store, options: options,
                               support: support, defaults: defaults, access: access(state, defaults))
        model.start()
        model.mode = .mac
        for page in [Page.apps, .folders] {
            model.page = page
            XCTAssertNil(model.scannedAt)
            XCTAssertEqual(model.restrictedScanDate, date)
            XCTAssertTrue(model.visible.isEmpty)
        }
        model.page = .overview
        state.on = true
        XCTAssertTrue(model.access.check())
        XCTAssertEqual(model.apps.scannedAt, date)
        XCTAssertNil(model.apps.restrictedScanDate)
        XCTAssertNil(model.space.result)
        model.setIncludeProtected(true)
        XCTAssertEqual(model.space.scannedAt, date)
        XCTAssertNil(model.space.restrictedScanDate)
        XCTAssertFalse(model.space.scanning || model.apps.scanning)
    }

    func testManualRescanUsesActivePageAndNeverStartsCleanup() async throws {
        let (options, support, defaults) = try emptySandbox()
        let model = CleanModel(store: ScanStore(url: nil), options: options, support: support,
                               defaults: defaults, access: access(Switch(), defaults))
        let folder = URL(fileURLWithPath: options.home).appendingPathComponent("Folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("keep.txt")
        try Data("keep".utf8).write(to: file)
        model.customRoots = [folder.path]

        for mode in CleanMode.allCases {
            model.mode = mode
            for page in Page.all(for: mode) {
                switch page {
                case .history, .general, .updates, .moreApps: continue
                default: break
                }
                model.page = page
                let previous = model.scannedAt
                model.rescan()
                XCTAssertTrue(model.scanning)
                switch page {
                case .folders: XCTAssertTrue(model.space.scanning)
                case .apps: XCTAssertTrue(model.apps.scanning)
                case .customFolder: XCTAssertTrue(model.customScanning)
                default: XCTAssertTrue(mode == .mac ? model.macScanning : model.devScanning)
                }
                while model.scanning { try await Task.sleep(for: .milliseconds(10)) }
                XCTAssertNotNil(model.scannedAt)
                XCTAssertNotEqual(model.scannedAt, previous)
                XCTAssertNil(model.progress)
                XCTAssertNil(model.report)
            }
        }
        XCTAssertEqual(model.customResult?.roots, [folder.path])
        XCTAssertEqual(try Data(contentsOf: file), Data("keep".utf8))
        XCTAssertTrue(model.history.isEmpty)
    }

    func testTrashAccessRestoresSystemJunkOnceAndLeavesItemsUnchecked() async throws {
        let (options, support, defaults) = try emptySandbox(), state = Switch()
        let trash = URL(fileURLWithPath: options.home).appendingPathComponent(".Trash")
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: false)
        try Data("test".utf8).write(to: trash.appendingPathComponent("old.txt"))
        let store = MacScanStore(url: support.appendingPathComponent("scan.json"))
        let empty = ScanResult(items: [], bundles: [], stats: ScanStats(), skippedFolders: [])
        let legacy = MacScanResult(junk: empty, large: empty, trashUnreadable: true, stats: ScanStats(), skippedFolders: [])
        store.save(.init(date: Date(), result: legacy))
        func launch() -> CleanModel {
            let model = CleanModel(store: ScanStore(url: nil), macStore: store, options: options,
                                   support: support, defaults: defaults, access: access(state, defaults))
            model.start()
            return model
        }
        let before = launch()
        XCTAssertEqual(before.macTrashIssue, .accessDenied)
        before.access.openSettings(from: .macJunk)
        XCTAssertEqual(state.opened, 1)
        XCTAssertTrue(before.access.monitor.isPolling)
        before.access.reopen(from: .macJunk)
        XCTAssertEqual(state.reopened, 1)
        state.on = true
        let after = launch()
        XCTAssertEqual(after.mode, .mac)
        XCTAssertEqual(after.page, .macJunk)
        XCTAssertTrue(after.macScanning)
        while after.macScanning { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(after.macTrashIssue)
        XCTAssertEqual(after.all.map(\.kind), [.trashItem])
        XCTAssertTrue(after.selection.isEmpty)
        XCTAssertFalse(after.includesProtected)
        XCTAssertEqual(launch().page, .overview)
    }

    func testTrashRescanDropsSelectionAndRefreshesSameSizeReplacement() async throws {
        try XCTSkipIf(geteuid() == 0)
        let (options, support, defaults) = try emptySandbox()
        let trash = URL(fileURLWithPath: options.home).appendingPathComponent(".Trash")
        let blocked = trash.appendingPathComponent("restricted/private")
        let files = FileManager.default
        try files.createDirectory(at: blocked, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: blocked.deletingLastPathComponent().appendingPathComponent("visible"))
        XCTAssertEqual(chmod(blocked.path, 0), 0)
        defer { chmod(blocked.path, 0o700) }
        let path = trash.appendingPathComponent("same-name")
        try Data(repeating: 1, count: 8192).write(to: path)
        let cleaner = Cleaner(options: options, support: support) { _ in throw CocoaError(.fileWriteNoPermission) }
        let model = CleanModel(store: ScanStore(url: nil), options: options, support: support,
                               cleaner: cleaner, defaults: defaults, access: access(Switch(), defaults))
        model.mode = .mac
        model.page = .macJunk
        func rescan() async throws -> Item {
            model.rescanMac()
            while model.macScanning { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(model.macTrashIssue, .incomplete)
            let rows = try XCTUnwrap(model.macJunkGroups.first { $0.kind == .trashItem })
            let restricted = try XCTUnwrap(rows.main.first { $0.label == "restricted" })
            XCTAssertFalse(model.canSelect(restricted))
            model.toggle(restricted)
            XCTAssertFalse(model.isSelected(restricted))
            return try XCTUnwrap(rows.main.first { $0.path == path.path })
        }

        let original = try await rescan()
        model.toggle(original)
        XCTAssertEqual(model.selection.map(\.inode), [original.inode])
        try files.moveItem(at: path, to: trash.deletingLastPathComponent().appendingPathComponent("moved"))
        let replacement = Data(repeating: 2, count: 8192)
        try replacement.write(to: path)
        XCTAssertEqual(cleaner.clean([original]), [.skipped(.changed)])
        let current = try await rescan()
        XCTAssertEqual(original.size, current.size)
        XCTAssertNotEqual(original.inode, current.inode)
        XCTAssertEqual(model.macJunkItems[path.path]?.inode, current.inode)
        XCTAssertEqual(model.selected.count, 0)
        XCTAssertTrue(model.selection.isEmpty)
        await model.clean()
        XCTAssertEqual(try Data(contentsOf: path), replacement)
        model.toggle(original)
        XCTAssertTrue(model.selection.isEmpty, "A stale row cannot select the replacement")
        model.toggle(current)
        XCTAssertEqual(model.selection.map(\.inode), [current.inode])
        model.rescanMac()
        await model.clean()
        while model.macScanning { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(model.selection.isEmpty)
        XCTAssertEqual(try Data(contentsOf: path), replacement)
        XCTAssertTrue(model.history.isEmpty)
    }

    func testCleanupProgressResetsEstimatesBelowOneFilePerSecond() throws {
        let (_, support, _) = try emptySandbox()
        let progress = CleanupProgress(total: 1, log: DiagnosticCenter(directoryURL: support))
        var target = item(1, "/example/cache")
        target.files = 100
        let counter = RemovalCounter()
        progress.handle(.staged(target))
        progress.handle(.deleting(target, counter))
        progress.handle(.erasing)
        var now = ProcessInfo.processInfo.systemUptime
        for (index, count) in [3, 2, 1, 3, 3, 3, 0].enumerated() {
            for _ in 0..<count { counter.count(file: true) }
            now += 1.02
            progress.sample(now: now)
            XCTAssertNotNil(progress.remaining)
            if index == 2 || index == 6 { XCTAssertEqual(progress.speed, 0) }
            if index == 5 { XCTAssertNotNil(progress.eta) } else { XCTAssertNil(progress.eta) }
        }
    }

    func testCleanupProgressDropsUnreliableEstimatesAndExportsOnlyAggregates() async throws {
        let (_, support, _) = try emptySandbox()
        let center = DiagnosticCenter(directoryURL: support)
        let progress = CleanupProgress(total: 1, log: center)
        var target = item(1, "/Users/Example/private-project/node_modules")
        target.files = 2
        let counter = RemovalCounter()
        progress.handle(.preflight(items: 1, files: 2))
        progress.handle(.started(target))
        progress.handle(.staged(target))
        progress.handle(.deleting(target, counter))
        progress.handle(.erasing)
        counter.count(file: true)
        progress.sample()
        XCTAssertEqual(progress.remaining, 1)
        XCTAssertEqual(progress.finished, 0)
        counter.count(file: true)
        progress.sample()
        XCTAssertNil(progress.remaining)
        XCTAssertNil(progress.eta)
        let now = ProcessInfo.processInfo.systemUptime
        for _ in 0..<1000 { progress.sample(now: now + 31) }
        progress.stop()
        progress.handle(.finished(target, .failed("private-project@example.com")))
        progress.finish()
        XCTAssertEqual(progress.report.failed, 1)
        let zip = support.appendingPathComponent("test.zip")
        let logs = await center.recentLogsAsync()
        try DiagnosticBundleExporter.exportArchive(environment: .current(displays: []), logText: logs, to: zip)
        let unzip = Process(), output = Pipe()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        unzip.arguments = ["-p", zip.path, "runtime.log"]
        unzip.standardOutput = output
        try unzip.run()
        let exported = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        unzip.waitUntilExit()
        XCTAssertEqual(unzip.terminationStatus, 0)
        XCTAssertFalse(exported.contains("private-project") || exported.contains("node_modules") || exported.contains("/Users/"))
        let entries = try exported.split(separator: "\n").map { try JSONDecoder().decode(DiagnosticLogEntry.self, from: Data($0.utf8)) }
        XCTAssertEqual(entries.filter { $0.event == "stalled" }.count, 1)
        XCTAssertLessThan(entries.count, 12)
        XCTAssertTrue(entries.contains { $0.event == "stop" && $0.fields["queued"] == "1" })
        XCTAssertEqual(entries.last?.fields["reason"], "other")
        XCTAssertEqual(entries.last?.fields["removed"], "2")
    }

    func testTrashModelRecoversStagedContentsAndInvalidatesOldSelection() async throws {
        let (options, support, defaults) = try emptySandbox()
        let id = UUID()
        let trash = URL(fileURLWithPath: options.home).appendingPathComponent(".Trash")
        let pending = support.appendingPathComponent("Removing/pending-" + id.uuidString)
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: pending, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: pending.appendingPathComponent("file"))
        let path = trash.appendingPathComponent("archive").path
        let inode = try XCTUnwrap(Identity(pending.path)?.inode)
        var record = CleanRecord(id: id, path: path, kind: .trashItem, label: "archive", freed: 0,
                                 method: .deletedFromTrash, trashPath: pending.path, inode: inode)
        record.trashProgress = TrashProgress(total: 3, removed: nil)
        XCTAssertTrue(History(support).append(record))
        let cleaner = Cleaner(options: options, support: support) { _ in throw CocoaError(.fileWriteNoPermission) }
        let model = CleanModel(store: ScanStore(url: nil), options: options, support: support,
                               cleaner: cleaner, defaults: defaults, access: access(Switch(), defaults))
        model.mode = .mac
        model.page = .macJunk
        let stale = Item(id: 1, path: path, kind: .trashItem, label: "archive", freed: 8192, inode: inode,
                         verdict: .review, reasons: [.inTrash])
        let empty = ScanResult(items: [], bundles: [], stats: ScanStats(), skippedFolders: [])
        var junk = empty
        junk.items = [stale]
        model.showMac(MacScanResult(junk: junk, large: empty, trashUnreadable: false, stats: ScanStats(), skippedFolders: []), date: Date())
        model.toggle(stale)
        XCTAssertEqual(model.selection.count, 1)
        model.start()
        let deadline = Date().addingTimeInterval(5)
        while !model.recoveredTrash && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(model.recoveredTrash)
        XCTAssertTrue(model.selection.isEmpty)
        XCTAssertNil(model.macJunkItems[path])
        XCTAssertEqual(model.history.first?.trashProgress?.removed, 1)
        XCTAssertNil(model.history.first?.trashPath)
        XCTAssertEqual(try String(contentsOfFile: path + "/file", encoding: .utf8), "keep")
    }

    func testCancelledCallerStillCollectsInFlightTrashResult() async throws {
        let (options, support, _) = try emptySandbox()
        let file = URL(fileURLWithPath: options.home).appendingPathComponent(".Trash/selected")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 1, count: 4096).write(to: file)
        let cleaner = Cleaner(options: options, support: support) { _ in throw CocoaError(.fileWriteNoPermission) }
        let model = CleanModel(store: ScanStore(url: nil), options: options, support: support, cleaner: cleaner)
        model.mode = .mac
        model.page = .macJunk
        model.rescanMac()
        while model.macScanning { try await Task.sleep(for: .milliseconds(10)) }
        model.toggle(try XCTUnwrap(model.macJunkItems[file.path]))
        let started = expectation(description: "Trash item verified")
        let proceed = DispatchSemaphore(value: 0)
        let unlink = cleaner.removeTrashEntry
        cleaner.removeTrashEntry = { parent, name, directory in
            started.fulfill()
            XCTAssertEqual(proceed.wait(timeout: .now() + 10), .success)
            return unlink(parent, name, directory)
        }
        let job = Task { await model.clean() }
        await fulfillment(of: [started], timeout: 30)
        model.page = .general
        await model.clean()
        XCTAssertTrue(model.working)
        job.cancel()
        proceed.signal()
        await job.value
        XCTAssertTrue(model.report?.stopped == true)
        XCTAssertEqual(model.report?.removed, 1)
        XCTAssertEqual(model.report?.done, model.history)
        XCTAssertEqual(model.history.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testTrashModelDistinguishesLockedPartialAndCompleteCleanup() async throws {
        let (options, support, defaults) = try emptySandbox()
        let folder = URL(fileURLWithPath: options.home).appendingPathComponent(".Trash/archive")
        let locked = folder.appendingPathComponent("locked")
        let payload = folder.appendingPathComponent("other/data")
        try FileManager.default.createDirectory(at: payload.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x41, count: 8192).write(to: locked)
        try Data(repeating: 0x42, count: 512 * 1024).write(to: payload)
        let cleaner = Cleaner(options: options, support: support) { _ in throw CocoaError(.fileWriteNoPermission) }
        let model = CleanModel(store: ScanStore(url: nil), options: options, support: support,
                               cleaner: cleaner, defaults: defaults, access: access(Switch(), defaults))
        model.mode = .mac
        model.page = .macJunk
        model.rescanMac()
        while model.macScanning { try await Task.sleep(for: .milliseconds(10)) }
        let selected = try XCTUnwrap(model.macJunkItems[folder.path])
        model.toggle(selected)
        XCTAssertEqual(chflags(locked.path, UInt32(UF_IMMUTABLE)), 0)
        defer { chflags(locked.path, 0) }
        await model.clean()
        XCTAssertTrue(Identity(locked.path)?.isLocked == true)
        XCTAssertEqual(try Data(contentsOf: locked).count, 8192)
        XCTAssertEqual(try Data(contentsOf: payload).count, 512 * 1024)
        XCTAssertEqual(model.report?.skipped.count, 1)
        XCTAssertEqual(model.report?.partial.count, 0)
        XCTAssertTrue(model.history.isEmpty)
        XCTAssertEqual(chflags(locked.path, 0), 0)

        let unlink = cleaner.removeTrashEntry
        var calls = 0
        cleaner.removeTrashEntry = { parent, name, directory in
            calls += 1
            if calls == 1 { return unlink(parent, name, directory) }
            errno = EIO
            return -1
        }
        if !model.isSelected(selected) { model.toggle(selected) }
        await model.clean()
        let report = try XCTUnwrap(model.report)
        XCTAssertTrue(report.done.isEmpty && report.skipped.isEmpty)
        XCTAssertEqual(report.erased, 0)
        XCTAssertEqual(report.partial.count, 1)
        XCTAssertEqual(report.partial, model.history)
        let partial = try XCTUnwrap(report.partial.first)
        XCTAssertNil(partial.trashPath)
        XCTAssertEqual(partial.trashProgress, TrashProgress(total: 4, removed: 1))
        XCTAssertEqual(calls, 2)
        XCTAssertEqual([locked, payload].filter { FileManager.default.fileExists(atPath: $0.path) }.count, 1)
        while model.macScanning { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(model.selection.isEmpty)
        let remainder = try XCTUnwrap(model.macJunkItems[folder.path])
        XCTAssertEqual(remainder.files, 1)
        cleaner.removeTrashEntry = unlink
        model.toggle(remainder)
        await model.clean()
        XCTAssertEqual(model.report?.done.count, 1)
        XCTAssertEqual(model.report?.partial.count, 0)
        XCTAssertEqual(model.history.count, 2)
        XCTAssertNil(model.history.last?.trashProgress)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    func testLiveTrashGrantRechecksActualReadEvenIfItStillFails() async throws {
        try XCTSkipIf(geteuid() == 0)
        let (options, support, defaults) = try emptySandbox(), state = Switch()
        let trash = options.home + "/.Trash"
        try FileManager.default.createDirectory(atPath: trash, withIntermediateDirectories: false)
        XCTAssertEqual(chmod(trash, 0), 0)
        defer { chmod(trash, 0o700) }
        let model = CleanModel(store: ScanStore(url: nil), options: options, support: support,
                               defaults: defaults, access: access(state, defaults))
        model.start()
        model.mode = .mac
        model.page = .macJunk
        model.rescan()
        while model.macScanning { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(model.macTrashIssue, .accessDenied)
        let first = try XCTUnwrap(model.macScannedAt)
        let granted = expectation(description: "Off-main permission probe")
        model.access.monitor.onStatusChanged = { _, _, status in
            if status == .granted { granted.fulfill() }
        }
        model.access.openSettings(from: model.page)
        model.access.monitor.startPolling(for: .fullDiskAccess, interval: 0.03)
        state.on = true
        await fulfillment(of: [granted], timeout: 5)
        model.access.monitor.onStatusChanged = nil
        while model.macScanning { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(model.access.granted)
        XCTAssertNil(defaults.object(forKey: DiskAccess.returnKey))
        XCTAssertGreaterThan(try XCTUnwrap(model.macScannedAt), first)
        XCTAssertEqual(model.macTrashIssue, .accessDenied)

        XCTAssertEqual(chmod(trash, 0o700), 0)
        model.rescanMac()
        while model.macScanning { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(model.macTrashIssue)
        XCTAssertTrue(model.all.isEmpty)
        state.on = false
        XCTAssertFalse(model.access.check())
        state.on = true
        XCTAssertTrue(model.access.check())
        XCTAssertFalse(model.macScanning, "An empty, readable Trash needs no rescan")
    }

    func testTurningOnAccessComesBackToTheSamePageAndScans() async throws {
        let (options, support, defaults) = try emptySandbox(), state = Switch()
        func launch() -> CleanModel {
            let model = CleanModel(store: ScanStore(url: nil), options: options, support: support, defaults: defaults, access: access(state, defaults))
            model.start()
            return model
        }
        let before = launch()
        before.mode = .mac
        before.page = .apps
        XCTAssertFalse(before.access.asked)
        before.access.openSettings(from: .apps)
        XCTAssertEqual(state.opened, 1)
        XCTAssertTrue(before.access.asked, "offers to reopen from here on")
        XCTAssertFalse(before.access.check())
        before.access.reopen(from: .apps)
        XCTAssertEqual(state.reopened, 1)
        defaults.set(CleanMode.devAI.rawValue, forKey: CleanModel.modeKey)

        // Reopened, but the switch is still off: an ordinary launch.
        let tooEarly = launch()
        XCTAssertEqual(tooEarly.page, .overview)

        state.on = true
        let after = launch()
        XCTAssertEqual(after.mode, .mac)
        XCTAssertEqual(after.page, .apps)
        XCTAssertTrue(after.apps.scanning, "picks up the scan without another click")
        after.apps.cancel()
        while after.apps.scanning { try await Task.sleep(for: .milliseconds(10)) }

        XCTAssertEqual(launch().page, .overview, "only once")
    }

    func testAccessTurningOnWhileOpenLeavesNothingForTheNextLaunch() throws {
        let (options, support, defaults) = try emptySandbox(), state = Switch()
        let model = CleanModel(store: ScanStore(url: nil), options: options, support: support, defaults: defaults, access: access(state, defaults))
        model.start()
        model.access.openSettings(from: .apps)
        XCTAssertNotNil(defaults.object(forKey: DiskAccess.returnKey))
        state.on = true
        XCTAssertTrue(model.access.check())
        XCTAssertTrue(model.access.granted)
        XCTAssertNil(defaults.object(forKey: DiskAccess.returnKey))
    }

    func testAccessAppliedJustAfterLaunchStillComesBack() async throws {
        let (options, support, defaults) = try emptySandbox(), state = Switch()
        access(state, defaults).openSettings(from: .folders)
        let model = CleanModel(store: ScanStore(url: nil), options: options, support: support, defaults: defaults, access: access(state, defaults))
        model.start()
        XCTAssertEqual(model.page, .overview)
        state.on = true
        XCTAssertTrue(model.access.check())
        XCTAssertEqual(model.page, .folders)
        XCTAssertTrue(model.space.scanning)
        model.space.cancel()
        while model.space.scanning { try await Task.sleep(for: .milliseconds(10)) }
    }

    func testReturnPageExpires() throws {
        let (_, _, defaults) = try emptySandbox(), state = Switch()
        access(state, defaults).openSettings(from: .folders)
        state.on = true
        XCTAssertNil(access(state, defaults).takeReturnPage(now: Date(timeIntervalSinceNow: DiskAccess.returnWindow + 60)))
        XCTAssertNil(access(state, defaults).takeReturnPage(), "an expired request is gone for good")
    }

    func testAccessStepsMatchTheSystemVersion() {
        defer { ModaLocale.shared.preference = .system }
        ModaLocale.shared.preference = .chinese
        XCTAssertEqual(DiskAccess.path(.protection), "系统设置 → 隐私与安全 → 完全磁盘访问权限")
        XCTAssertEqual(DiskAccess.path(.accessibility), "系统设置 → 隐私与安全性 → 完全磁盘访问权限")
        XCTAssertEqual(DiskAccess.steps(.protection).count, 5)
        XCTAssertTrue(DiskAccess.steps(.protection)[2].contains("绕过系统保护"))
        XCTAssertFalse(DiskAccess.steps(.deviceControl).joined().contains("绕过系统保护"))
        ModaLocale.shared.preference = .english
        XCTAssertTrue(DiskAccess.steps(.protection)[2].contains("Bypass System Protections"))
    }

    func testFeedbackUsesModaCleanDestinations() throws {
        let config = AppController.feedback
        XCTAssertEqual(config.appName, "modaClean")
        let draft = IssueReportDraft(title: "Example")
        let issue = IssueReportBuilder.buildGitHubIssuePlan(config: config, draft: draft, fullMarkdown: "Example")
        XCTAssertEqual(issue.url.host, "github.com")
        XCTAssertEqual(issue.url.path, "/ModaInnovation/modaclean/issues/new")
        let mail = try XCTUnwrap(IssueReportBuilder.buildMailtoPlan(config: config, draft: draft, fullMarkdown: "Example"))
        XCTAssertEqual(mail.url.scheme, "mailto")
        XCTAssertEqual(mail.url.path, "support@modainnovation.com")
    }

    func testAnUninstallIsOneHistoryRow() {
        let batch = UUID()
        func record(_ kind: Kind, _ label: String, _ batch: UUID?) -> CleanRecord {
            var record = CleanRecord(path: "/x/" + label, kind: kind, label: label, freed: 10, method: .trashed, inode: 1, source: .apps)
            record.batch = batch
            return record
        }
        let rows = HistoryView.rows([record(.appCache, "old", nil), record(.app, "Tool", batch), record(.appData, "db", batch), record(.appData, "orphan", UUID())])
        XCTAssertEqual(rows.map(\.label), ["orphan", "Tool", "old"])
    }

    func testDevBigHittersNeverAutoSelectedInModel() {
        var xcode = item(0, "/x/Archive.xcarchive", .xcodeData, .review)
        xcode.reasons = [.xcodeData]
        var ai = item(1, "/x/models--org--m", .aiModel, .review)
        ai.reasons = [.costly]
        var ollama = item(2, "/x/.ollama/models", .aiModel, .review)
        ollama.reasons = [.sharedModelBlobs]
        var pip = item(3, "/x/pip", .cache, .review)
        pip.reasons = [.costly, .regenerable]
        var poetry = item(4, "/x/pypoetry", .cache, .review)
        poetry.reasons = [.costly, .regenerable]
        var cargoGit = item(5, "/x/.cargo/git", .cache, .review)
        cargoGit.reasons = [.costly, .regenerable]
        let model = model([xcode, ai, ollama, pip, poetry, cargoGit])
        XCTAssertTrue(model.selection.isEmpty)
        XCTAssertEqual(model.selected.count, 0)
    }

    func testSpaceMapReconciledHoverClearsMissingAndRefreshesUpdated() {
        let a = item(0, "/a", .cache, .safe, freed: 100)
        let b = item(1, "/b", .cache, .review, freed: 200)
        let updatedA = item(0, "/a", .cache, .review, freed: 500)
        let stale = MapTile(id: "/a", verdict: .safe, items: [a], bytes: 100)
        let blocks = [MapBlock(id: "review", verdict: .review, items: [updatedA, b], limit: 10)]

        let refreshed = SpaceMap.reconciledHover(stale, in: blocks)
        XCTAssertEqual(refreshed?.id, "/a")
        XCTAssertEqual(refreshed?.bytes, 500)
        XCTAssertEqual(refreshed?.verdict, .review)

        let gone = MapTile(id: "/missing", verdict: .safe, items: [a], bytes: 100)
        XCTAssertNil(SpaceMap.reconciledHover(gone, in: blocks))
        XCTAssertNil(SpaceMap.reconciledHover(nil, in: blocks))
    }

    func testDevSearchMatchesHumanLabels() {
        let torch = Item(id: 0, path: "/home/.cache/torch/hub", kind: .aiModel, label: "PyTorch Hub", freed: 100, size: 100, verdict: .review, reasons: [.costly])
        let poetry = Item(id: 1, path: "/home/Library/Caches/pypoetry", kind: .cache, label: "Poetry", freed: 100, size: 100, verdict: .review, reasons: [.costly, .regenerable])
        let llama = Item(id: 2, path: "/home/.cache/huggingface/hub/models--meta-llama--Llama-3.1-8B-Instruct", kind: .aiModel, label: "meta-llama/Llama-3.1-8B-Instruct", freed: 100, size: 100, verdict: .review, reasons: [.costly])
        let model = model([torch, poetry, llama])
        model.section = .review

        model.query = "PyTorch"
        XCTAssertEqual(model.all.map(\.path), [torch.path])
        model.query = "Poetry"
        XCTAssertEqual(model.all.map(\.path), [poetry.path])
        model.query = "meta-llama/Llama"
        XCTAssertEqual(model.all.map(\.path), [llama.path])
    }

    func testCommandLineScanDeduplicatesMacInstallers() throws {
        let root = URL(fileURLWithPath: "/private/tmp/modaclean-cli-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let dmg = root.appendingPathComponent("home/Downloads/App.dmg")
        let mov = root.appendingPathComponent("home/Movies/clip.mov")
        for (file, days) in [(dmg, 14.0), (mov, 30.0)] {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 0x42, count: 8192).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -days * 86400)], ofItemAtPath: file.path)
        }
        var options = ScanOptions()
        options.home = root.appendingPathComponent("home").path
        options.temporaryRoots = []
        options.userTemporary = nil
        options.includeProtected = true
        options.largeMinBytes = 4096
        options.runningAppsOverride = []

        let result = try XCTUnwrap(executeMacScan(options: options, support: root.appendingPathComponent("support")))
        XCTAssertTrue(result.junk.items.contains { $0.path == dmg.path && $0.kind == .oldInstaller })
        XCTAssertFalse(result.large.items.contains { $0.path == dmg.path })
        XCTAssertTrue(result.large.items.contains { $0.path == mov.path && $0.kind == .largeFile })
    }

    func testCancelledInitialDevScanClearsPartialItems() async {
        let model = CleanModel(store: ScanStore(url: nil))
        model.rescan()
        model.cancel()
        while model.devScanning { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(model.all.isEmpty)
        XCTAssertEqual(model.selected.count, 0)
    }

    func testCancelAllScansAndCleanDuringCustomFolderScanDoNotDeadlock() async throws {
        let folder = URL(fileURLWithPath: "/private/tmp/modaclean-cancel-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        func write(_ path: String, _ text: String) throws {
            let file = folder.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: file)
        }
        try write("home/app/package.json", "{}")
        try write("home/app/node_modules/x.js", String(repeating: "x", count: 50_000))
        let customDir = folder.appendingPathComponent("custom")
        for sub in 0..<20 {
            for idx in 0..<10 {
                try write("custom/sub\(sub)/file\(idx).txt", "data-\(sub)-\(idx)")
            }
        }

        let suite = "modaCleanTests.cancelCustomDeadlock.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        var options = ScanOptions()
        options.home = folder.appendingPathComponent("home").path
        options.temporaryRoots = []
        options.userTemporary = nil
        let support = folder.appendingPathComponent("support")
        let bin = folder.appendingPathComponent("bin")
        let cleaner = Cleaner(options: options, support: support) { url in
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            let target = bin.appendingPathComponent(url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: target)
            return target
        }

        let model = CleanModel(store: ScanStore(url: nil), options: options, support: support, cleaner: cleaner, defaults: defaults)
        model.rescan()
        while model.devScanning { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(model.selected.count, 1)

        // Part A: cancelAllScans() directly must let customScanning reset promptly.
        model.scanCustomFolders([customDir.path])
        XCTAssertTrue(model.customScanning)
        model.cancelAllScans()
        let cancelDeadline = ContinuousClock.now + .seconds(5)
        while model.customScanning && ContinuousClock.now < cancelDeadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(model.customScanning, "cancelAllScans must allow customScanning to reset promptly")

        // Part B: clean() / run(...) while a Custom Folder scan is in flight must not deadlock.
        model.scanCustomFolders([customDir.path])
        XCTAssertTrue(model.customScanning)
        var finished = false
        let cleanTask = Task { @MainActor in
            await model.clean()
            finished = true
        }
        let cleanDeadline = ContinuousClock.now + .seconds(5)
        while !finished && ContinuousClock.now < cleanDeadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        if !finished {
            cleanTask.cancel()
            XCTFail("clean() deadlocked waiting for cancelled Custom Folder scan")
        } else {
            await cleanTask.value
        }
        XCTAssertTrue(finished)
        XCTAssertFalse(model.customScanning)
        XCTAssertEqual(model.report?.done.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: options.home + "/app/node_modules"))
        while model.devScanning { try? await Task.sleep(for: .milliseconds(10)) }
    }

    func testKeptLargeFileCannotBeSelected() {
        let model = CleanModel(store: ScanStore(url: nil))
        let kept = Item(
            id: 42,
            path: "/tmp/repo/dirty.bin",
            kind: .largeFile,
            label: "dirty.bin",
            freed: 200_000_000,
            size: 200_000_000,
            fileKind: .other,
            verdict: .keep,
            reasons: [.uncommitted(1)]
        )
        model.mode = .mac
        model.page = .largeFiles
        model.showMac(MacScanResult(
            junk: ScanResult(items: [], bundles: [], stats: ScanStats(), skippedFolders: []),
            large: ScanResult(items: [kept], bundles: [], stats: ScanStats(), skippedFolders: []),
            trashUnreadable: false,
            stats: ScanStats(),
            skippedFolders: []
        ), date: Date())

        XCTAssertFalse(model.canSelect(kept))
        model.toggle(kept)
        XCTAssertFalse(model.isSelected(kept))
        model.set([kept], true)
        XCTAssertFalse(model.isSelected(kept))
        XCTAssertTrue(model.selection.isEmpty)
    }

    func testTrashMonitorDefaultOffPersistenceAndFDAAutoStart() async throws {
        let (options, support, defaults) = try emptySandbox()
        let trash = options.home + "/.Trash"
        try FileManager.default.createDirectory(atPath: trash, withIntermediateDirectories: true)

        let state = Switch()
        state.on = false

        final class StartCounter: @unchecked Sendable {
            private let lock = NSLock()
            var calls: [Bool?] = []
            func record(_ fda: Bool?) { lock.withLock { calls.append(fda) } }
            func all() -> [Bool?] { lock.withLock { calls } }
        }
        let counter = StartCounter()

        let model = CleanModel(
            store: ScanStore(url: nil),
            options: options,
            support: support,
            defaults: defaults,
            access: access(state, defaults),
            allowLiveHostSubsystems: false,
            trashMonitorFactory: { opts, sup, fda, onDetected, onStateChange in
                counter.record(fda)
                return TrashAppMonitor(
                    options: opts,
                    support: sup,
                    debounceInterval: 0.08,
                    fullDiskAccess: fda,
                    onDetected: onDetected,
                    onStateChange: onStateChange
                )
            }
        )
        XCTAssertFalse(model.trashMonitorEnabled, "Conservative default must be OFF")
        XCTAssertEqual(model.trashMonitorState, .stopped)
        model.start()
        XCTAssertTrue(counter.all().isEmpty)

        // Enabling without FDA enters .accessDenied cleanly.
        model.setTrashMonitorEnabled(true)
        XCTAssertTrue(defaults.bool(forKey: CleanModel.trashMonitorKey))
        XCTAssertEqual(model.trashMonitorState, .accessDenied)
        XCTAssertEqual(counter.all(), [false])

        // Once FDA turns on, monitor auto-starts and enters .watching.
        state.on = true
        XCTAssertTrue(model.access.check())
        XCTAssertEqual(model.trashMonitorState, .watching)
        XCTAssertEqual(counter.all(), [false, true])

        // Disabling stops monitoring and persists preference.
        model.setTrashMonitorEnabled(false)
        XCTAssertFalse(defaults.bool(forKey: CleanModel.trashMonitorKey))
        XCTAssertEqual(model.trashMonitorState, .stopped)
        model.stopTrashMonitor()
    }

    func testCleanTrashedAppResidualsRecordsPerItemRestorableHistory() async throws {
        let (options, support, defaults) = try emptySandbox()
        let root = URL(fileURLWithPath: options.home).deletingLastPathComponent()
        let trash = root.appendingPathComponent("home/.Trash")
        let bin = root.appendingPathComponent("bin")

        func write(_ rel: String, _ bytes: Int = 16_384) throws {
            let file = root.appendingPathComponent(rel)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 0x33, count: bytes).write(to: file)
        }
        try write("home/.Trash/Demo.app/Contents/MacOS/main", 4096)
        let plist = try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleIdentifier": "com.acme.demo", "CFBundleDisplayName": "Demo"],
            format: .xml,
            options: 0
        )
        try plist.write(to: trash.appendingPathComponent("Demo.app/Contents/Info.plist"))
        try write("home/Library/Application Support/com.acme.demo/db")
        try write("home/Library/Caches/com.acme.demo/cache.bin")
        try write("home/Library/Application Support/Demo/name-match.db")

        var quiet = options
        quiet.runningAppsOverride = []
        let cleaner = Cleaner(options: quiet, support: support) { file in
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            let dest = bin.appendingPathComponent(UUID().uuidString + "-" + file.lastPathComponent)
            try FileManager.default.moveItem(at: file, to: dest)
            return dest
        }

        let residuals = try XCTUnwrap(TrashResidualFinder.findResiduals(
            forTrashedAppAt: trash.appendingPathComponent("Demo.app").path,
            options: quiet,
            support: support,
            fullDiskAccess: true
        ))
        XCTAssertEqual(residuals.preselectedPaths.count, 2)
        XCTAssertEqual(residuals.guessed.count, 1)

        let model = CleanModel(
            store: ScanStore(url: nil),
            options: quiet,
            support: support,
            cleaner: cleaner,
            defaults: defaults,
            allowLiveHostSubsystems: false
        )
        model.enqueueTrashResidual(residuals)
        XCTAssertEqual(model.pendingTrashResiduals.count, 1)
        XCTAssertEqual(model.presentedTrashResidual?.id, residuals.id)

        await model.cleanTrashedAppResiduals(residuals, picked: Set(residuals.preselectedPaths))
        XCTAssertTrue(model.pendingTrashResiduals.isEmpty)
        XCTAssertNil(model.presentedTrashResidual)
        XCTAssertEqual(model.report?.done.count, 2)

        // Because there is no .app history row for the Finder-trashed app, each residual shows individually.
        let rows = HistoryView.rows(model.history)
        XCTAssertEqual(rows.count, 2)
        XCTAssertTrue(rows.allSatisfy { $0.source == .apps && $0.kind == .appData && $0.method == .trashed })

        for record in rows {
            let err = await model.restore(record)
            XCTAssertNil(err)
            XCTAssertTrue(FileManager.default.fileExists(atPath: record.path))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("home/Library/Application Support/Demo/name-match.db").path))
    }

    func testUninstallSuppressesTrashMonitorDuplicatePrompt() async throws {
        let (options, support, defaults) = try emptySandbox()
        let root = URL(fileURLWithPath: options.home).deletingLastPathComponent()
        let trash = root.appendingPathComponent("home/.Trash")
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)

        func write(_ rel: String, _ bytes: Int = 16_384) throws {
            let file = root.appendingPathComponent(rel)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 0x44, count: bytes).write(to: file)
        }
        try write("apps/SelfRemoved.app/Contents/MacOS/main", 4096)
        let plist = try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleIdentifier": "com.acme.selfremoved", "CFBundleDisplayName": "SelfRemoved"],
            format: .xml,
            options: 0
        )
        try plist.write(to: root.appendingPathComponent("apps/SelfRemoved.app/Contents/Info.plist"))
        try write("home/Library/Application Support/com.acme.selfremoved/db")

        var quiet = options
        quiet.applicationFolders = [root.appendingPathComponent("apps").path]
        quiet.runningAppsOverride = []

        // Move trashed apps into the sandbox ~/.Trash so TrashAppMonitor observes the real event.
        let cleaner = Cleaner(options: quiet, support: support) { file in
            let dest = trash.appendingPathComponent(file.lastPathComponent)
            try FileManager.default.moveItem(at: file, to: dest)
            return dest
        }

        let state = Switch()
        state.on = true
        let unexpected = expectation(description: "Must not trigger duplicate residual prompt")
        unexpected.isInverted = true

        let model = CleanModel(
            store: ScanStore(url: nil),
            options: quiet,
            support: support,
            cleaner: cleaner,
            defaults: defaults,
            access: access(state, defaults),
            allowLiveHostSubsystems: false,
            trashMonitorFactory: { opts, sup, fda, onDetected, onStateChange in
                TrashAppMonitor(
                    options: opts,
                    support: sup,
                    debounceInterval: 0.08,
                    fullDiskAccess: fda,
                    onDetected: { res in
                        onDetected(res)
                        unexpected.fulfill()
                    },
                    onStateChange: onStateChange
                )
            }
        )
        model.setTrashMonitorEnabled(true)
        XCTAssertEqual(model.trashMonitorState, .watching)
        defer { model.stopTrashMonitor() }

        let scanResult = try XCTUnwrap(AppsScanner(options: quiet, support: support, fullDiskAccess: true).run())
        let installedApp = try XCTUnwrap(scanResult.apps.first { $0.bundleID == "com.acme.selfremoved" })
        // Leave residual behind while uninstalling just the app body to verify suppression.
        await model.uninstall(installedApp, picked: [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: trash.appendingPathComponent("SelfRemoved.app").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("home/Library/Application Support/com.acme.selfremoved/db").path))
        await fulfillment(of: [unexpected], timeout: 0.5)
        XCTAssertTrue(model.pendingTrashResiduals.isEmpty)
    }

    func testSystemInventoryModelUsesInjectedScannerAndUpdatesState() async {
        let model = SystemInventoryModel(autoInspectEnabled: true) { fda in
            SystemInventoryScanner(
                home: "/nonexistent/sandbox-home",
                fullDiskAccess: fda,
                tmutilPath: "/fake/tmutil",
                dockerBinaryLookup: { "/fake/docker" },
                commandRunner: { exe, _, _ in
                    if exe == "/fake/docker" {
                        return CommandOutput(
                            exitCode: 0,
                            stdout: "{\"Active\":\"1\",\"Reclaimable\":\"2GB (50%)\",\"Size\":\"4GB\",\"TotalCount\":\"2\",\"Type\":\"Images\"}\n"
                        )
                    }
                    return CommandOutput(exitCode: 0, stdout: "Snapshots for disk /:\ncom.apple.TimeMachine.2026-12-30-100000.local\n")
                }
            )
        }
        XCTAssertNil(model.inventory)
        model.refreshIfNeeded(fullDiskAccess: false)
        while model.loading { try? await Task.sleep(for: .milliseconds(10)) }
        let inv = try? XCTUnwrap(model.inventory)
        XCTAssertEqual(inv?.docker.status, .available)
        XCTAssertEqual(inv?.docker.totalReclaimableBytes, 2_000_000_000)
        XCTAssertEqual(inv?.apfs.count, 1)
    }

    func testEnqueueSecondTrashResidualPresentsNewAppAfterFirstDismissed() {
        let model = CleanModel(store: ScanStore(url: nil), allowLiveHostSubsystems: false)
        let first = TrashedAppResiduals(
            appPath: "/tmp/home/.Trash/AppA.app",
            appName: "AppA",
            bundleID: "com.acme.a",
            inode: 101,
            items: [Item(id: 0, path: "/tmp/home/Library/Application Support/com.acme.a", kind: .appData, label: "com.acme.a", verdict: .review)]
        )
        let second = TrashedAppResiduals(
            appPath: "/tmp/home/.Trash/AppB.app",
            appName: "AppB",
            bundleID: "com.acme.b",
            inode: 202,
            items: [Item(id: 1, path: "/tmp/home/Library/Application Support/com.acme.b", kind: .appData, label: "com.acme.b", verdict: .review)]
        )

        model.enqueueTrashResidual(first)
        XCTAssertEqual(model.presentedTrashResidual?.id, first.id)

        model.dismissPresentedTrashResidual()
        XCTAssertNil(model.presentedTrashResidual)
        XCTAssertEqual(model.pendingTrashResiduals.map(\.id), [first.id])

        model.enqueueTrashResidual(second)
        XCTAssertEqual(model.presentedTrashResidual?.id, second.id)
        XCTAssertEqual(model.pendingTrashResiduals.map(\.id), [first.id, second.id])
    }

    func testDiskDualMetricThresholdAndLocalization() {
        defer { ModaLocale.shared.preference = .system }
        let below = Disk(total: 1_000_000_000_000, free: 120_000_000_000, importantFree: 125_000_000_000)
        XCTAssertEqual(below.purgeableDelta, 5_000_000_000)
        XCTAssertFalse(below.showsPurgeableCaption)
        XCTAssertNil(Wording.diskPurgeableCaption(below))

        let above = Disk(total: 1_000_000_000_000, free: 120_000_000_000, importantFree: 138_000_000_000)
        XCTAssertEqual(above.purgeableDelta, 18_000_000_000)
        XCTAssertTrue(above.showsPurgeableCaption)
        ModaLocale.shared.preference = .english
        XCTAssertTrue(Wording.diskPurgeableCaption(above)?.contains("purgeable") == true)
        ModaLocale.shared.preference = .chinese
        XCTAssertTrue(Wording.diskPurgeableCaption(above)?.contains("可清除") == true)
    }

    func testAgentArchivedSessionsDefaultUncheckedAndSQLiteAdvisoryUnselectable() {
        let m = CleanModel(store: ScanStore(url: nil), allowLiveHostSubsystems: false)
        let archived = Item(
            id: 1,
            path: "/Users/demo/.codex/archived_sessions",
            kind: .agentJunk,
            label: "Codex Archived Sessions",
            freed: 920_000_000,
            size: 920_000_000,
            files: 48,
            agent: .codex,
            verdict: .review,
            reasons: [.codexArchivedSessions]
        )
        let advisory = Item(
            id: 2,
            path: "/Users/demo/.codex/thread_history_1.sqlite",
            kind: .agentJunk,
            label: "thread_history_1.sqlite",
            freed: 0,
            size: 1_450_000_000,
            files: 3,
            agent: .codex,
            verdict: .keep,
            reasons: [.agentDatabaseAdvisory]
        )
        let scratch = Item(
            id: 3,
            path: "/Users/demo/Library/Application Support/orca/agy-sessions/demo/brain/conv-01/scratch",
            kind: .agentJunk,
            label: "Orca Scratch (conv-01)",
            freed: 640_000_000,
            size: 640_000_000,
            files: 120,
            agent: .orca,
            verdict: .safe,
            reasons: [.agentScratch]
        )

        m.mode = .devAI
        m.show(ScanResult(items: [archived, advisory, scratch], bundles: [], stats: ScanStats(), skippedFolders: []), date: Date())
        XCTAssertFalse(m.isSelected(archived))
        XCTAssertFalse(m.canSelect(advisory))
        XCTAssertFalse(m.isSelected(advisory))
        XCTAssertTrue(m.isSelected(scratch))
        m.toggle(advisory)
        XCTAssertFalse(m.isSelected(advisory))
        m.toggle(archived)
        XCTAssertTrue(m.isSelected(archived))

        m.mode = .mac
        m.showMac(MacScanResult(
            junk: ScanResult(items: [archived, advisory, scratch], bundles: [], stats: ScanStats(), skippedFolders: []),
            large: ScanResult(items: [], bundles: [], stats: ScanStats(), skippedFolders: []),
            trashUnreadable: false,
            stats: ScanStats(),
            skippedFolders: []
        ), date: Date())
        XCTAssertFalse(m.isSelected(archived))
        XCTAssertFalse(m.canSelect(advisory))
        XCTAssertFalse(m.isSelected(advisory))
        XCTAssertTrue(m.isSelected(scratch))
        XCTAssertEqual(m.selection.map(\.path), [scratch.path])

        // Defense-in-depth: even a forged `.safe` advisory item must return false from `isSelected`.
        var forgedAdvisory = advisory
        forgedAdvisory.verdict = .safe
        XCTAssertFalse(m.isSelected(forgedAdvisory))

        // Verify Chinese localization of updater residual and agent junk display titles.
        defer { ModaLocale.shared.preference = .system }
        let dockerItem = Item(id: 4, path: "/Users/demo/Library/Application Support/com.docker.install/in_progress", kind: .updaterResidual, label: "Docker Installer Residual", verdict: .safe, reasons: [.updaterResidual])
        let larkShellItem = Item(id: 5, path: "/Users/demo/Library/Application Support/LarkShell/update/update.noindex", kind: .updaterResidual, label: "Feishu / LarkShell Update Cache", verdict: .safe, reasons: [.updaterResidual])
        let larkIntlItem = Item(id: 6, path: "/Users/demo/Library/Application Support/LarkInternational/update/update_downloading", kind: .updaterResidual, label: "Lark International Downloading Update", verdict: .safe, reasons: [.updaterResidual])
        ModaLocale.shared.preference = .chinese
        XCTAssertEqual(Wording.title(dockerItem), "Docker 安装器残留")
        XCTAssertEqual(Wording.title(larkShellItem), "飞书更新缓存")
        XCTAssertEqual(Wording.title(larkIntlItem), "Lark 国际版下载中更新")
        XCTAssertEqual(Wording.title(archived), "Codex 已归档会话")
        XCTAssertEqual(Wording.title(scratch), "Orca 临时目录 (conv-01)")
        ModaLocale.shared.preference = .english
        XCTAssertEqual(Wording.title(dockerItem), "Docker Installer Residual")
        XCTAssertEqual(Wording.title(larkShellItem), "Feishu / LarkShell Update Cache")
        XCTAssertEqual(Wording.title(larkIntlItem), "Lark International Downloading Update")
    }

    /// Renders 4 sanitized Batch A acceptance screenshots when `MODACLEAN_BATCH_A_RENDER=<dir>` is set.
    func testRenderBatchAShots() async throws {
        guard let directory = ProcessInfo.processInfo.environment["MODACLEAN_BATCH_A_RENDER"] else {
            throw XCTSkip("MODACLEAN_BATCH_A_RENDER not set")
        }
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        _ = NSApplication.shared
        let previousIcon = NSApplication.shared.applicationIconImage
        defer { NSApplication.shared.applicationIconImage = previousIcon }
        if Bundle.main.bundleURL.pathExtension != "app" {
            let iconURL = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("Resources/modaClean.png")
            if let icon = NSImage(contentsOf: iconURL) {
                NSApplication.shared.applicationIconImage = icon
            }
        }
        ModaTheme.registerBrandFont()
        defer { ModaLocale.shared.preference = .system }

        let now = Date()
        let pastYear = String(Calendar.current.component(.year, from: now) - 1)
        let devItems: [Item] = [
            Item(id: 0, path: "/Users/demo/Library/Application Support/orca/agy-sessions/demo/brain/conv-01/scratch", kind: .agentJunk, label: "Orca Scratch (conv-01)", freed: 3_420_000_000, size: 3_420_000_000, files: 840, modified: now.addingTimeInterval(-96 * 3600), agent: .orca, verdict: .safe, reasons: [.agentScratch]),
            Item(id: 1, path: "/Users/demo/Library/Application Support/orca/agy-sessions/demo/brain/conv-02/.system_generated/tasks/build-trace.log", kind: .agentJunk, label: "Orca Task Log (build-trace.log)", freed: 640_000_000, size: 640_000_000, files: 1, modified: now.addingTimeInterval(-72 * 3600), mainType: "log", agent: .orca, verdict: .safe, reasons: [.agentOversizedLog]),
            Item(id: 2, path: "/Users/demo/Library/Logs/com.openai.codex/\(pastYear)", kind: .agentJunk, label: "Codex Logs (\(pastYear))", freed: 1_280_000_000, size: 1_280_000_000, files: 215, modified: now.addingTimeInterval(-120 * 3600), agent: .codex, verdict: .safe, reasons: [.codexPastYearLog]),
            Item(id: 3, path: "/Users/demo/Library/Caches/com.openai.codex/org.sparkle-project.Sparkle", kind: .agentJunk, label: "Codex Sparkle Updater Cache", freed: 490_000_000, size: 490_000_000, files: 14, modified: now.addingTimeInterval(-168 * 3600), agent: .codex, verdict: .safe, reasons: [.agentUpdaterCache]),
            Item(id: 4, path: "/Users/demo/.codex/packages/app-server-daemon/releases/0.9.9", kind: .agentJunk, label: "Codex Daemon (0.9.9)", freed: 310_000_000, size: 310_000_000, files: 42, modified: now.addingTimeInterval(-240 * 3600), agent: .codex, verdict: .safe, reasons: [.codexOldDaemonRelease]),
            Item(id: 5, path: "/Users/demo/.codex/archived_sessions", kind: .agentJunk, label: "Codex Archived Sessions", freed: 2_150_000_000, size: 2_150_000_000, files: 186, modified: now.addingTimeInterval(-192 * 3600), agent: .codex, verdict: .review, reasons: [.codexArchivedSessions]),
            Item(id: 6, path: "/Users/demo/.codex/thread_history_1.sqlite", kind: .agentJunk, label: "thread_history_1.sqlite", freed: 0, size: 1_840_000_000, files: 3, modified: now.addingTimeInterval(-12 * 3600), agent: .codex, verdict: .keep, reasons: [.agentDatabaseAdvisory]),
            Item(id: 7, path: "/Users/demo/Library/Caches/golangci-lint", kind: .cache, label: "golangci-lint", freed: 890_000_000, size: 890_000_000, files: 3240, modified: now.addingTimeInterval(-72 * 3600), verdict: .safe, reasons: [.regenerable]),
            Item(id: 8, path: "/Users/demo/Library/Caches/node-gyp", kind: .cache, label: "node-gyp", freed: 540_000_000, size: 540_000_000, files: 1120, modified: now.addingTimeInterval(-72 * 3600), verdict: .safe, reasons: [.regenerable]),
            Item(id: 9, path: "/Users/demo/.cache/go-mod", kind: .cache, label: "Go modules (.cache)", freed: 2_600_000_000, size: 2_600_000_000, files: 9420, modified: now.addingTimeInterval(-144 * 3600), verdict: .review, reasons: [.costly, .regenerable]),
            Item(id: 10, path: "/Users/demo/Library/Caches/ms-playwright-go", kind: .cache, label: "Playwright (ms-playwright-go)", freed: 1_120_000_000, size: 1_120_000_000, files: 680, modified: now.addingTimeInterval(-200 * 3600), verdict: .review, reasons: [.costly, .regenerable]),
        ]
        let updaterAndMacItems: [Item] = [
            Item(id: 20, path: "/Users/demo/Library/Application Support/LarkShell/update/update.noindex", kind: .updaterResidual, label: "Feishu / LarkShell Update Cache", freed: 1_420_000_000, size: 1_420_000_000, files: 38, modified: now.addingTimeInterval(-96 * 3600), verdict: .safe, reasons: [.updaterResidual]),
            Item(id: 21, path: "/Users/demo/Library/Application Support/LarkInternational/update/update_downloading", kind: .updaterResidual, label: "Lark International Downloading Update", freed: 980_000_000, size: 980_000_000, files: 12, modified: now.addingTimeInterval(-120 * 3600), verdict: .safe, reasons: [.updaterResidual]),
            Item(id: 22, path: "/Users/demo/Library/Application Support/com.docker.install/in_progress", kind: .updaterResidual, label: "Docker Installer Residual", freed: 2_240_000_000, size: 2_240_000_000, files: 4, modified: now.addingTimeInterval(-48 * 3600), verdict: .safe, reasons: [.updaterResidual]),
            Item(id: 23, path: "/Users/demo/Library/Caches/golangci-lint", kind: .appCache, label: "golangci-lint", freed: 890_000_000, size: 890_000_000, files: 3240, modified: now.addingTimeInterval(-72 * 3600), verdict: .safe, reasons: [.appCache]),
            Item(id: 24, path: "/Users/demo/Library/Caches/node-gyp", kind: .appCache, label: "node-gyp", freed: 540_000_000, size: 540_000_000, files: 1120, modified: now.addingTimeInterval(-72 * 3600), verdict: .safe, reasons: [.appCache]),
            Item(id: 25, path: "/Users/demo/Library/Caches/ms-playwright-go", kind: .appCache, label: "ms-playwright-go", freed: 1_120_000_000, size: 1_120_000_000, files: 680, modified: now.addingTimeInterval(-200 * 3600), verdict: .review, reasons: [.costly, .appCache]),
            Item(id: 26, path: "/Users/demo/.cache/go-mod", kind: .appCache, label: "go-mod (.cache)", freed: 2_600_000_000, size: 2_600_000_000, files: 9420, modified: now.addingTimeInterval(-144 * 3600), verdict: .review, reasons: [.costly, .appCache]),
        ]

        var stats = ScanStats()
        stats.files = 18_420
        stats.directories = 940
        stats.seconds = 2.4

        let demo = CleanModel(store: ScanStore(url: nil), allowLiveHostSubsystems: false)
        let dualDisk = Disk(total: 1_000_000_000_000, free: 184_000_000_000, importantFree: 226_000_000_000)

        // 1. Overview with dual-metric available space caption (EN Light)
        ModaLocale.shared.preference = .english
        demo.mode = .devAI
        demo.page = .overview
        demo.show(ScanResult(items: devItems, bundles: [], stats: stats, skippedFolders: []), date: now)
        demo.disk = dualDisk
        try await render(MainView(model: demo), false, "\(directory)/01-overview-dual-metric-en-light.png", AppController.windowSize)

        // 2. AI / Coding Agent junk section (EN Dark) with read-only SQLite advisory selected for inspection
        demo.mode = .mac
        demo.page = .macJunk
        demo.showMac(MacScanResult(
            junk: ScanResult(items: Array(devItems.prefix(7)), bundles: [], stats: stats, skippedFolders: []),
            large: ScanResult(items: [], bundles: [], stats: ScanStats(), skippedFolders: []),
            trashUnreadable: false,
            stats: stats,
            skippedFolders: []
        ), date: now)
        demo.disk = dualDisk
        demo.focused = devItems[6].path
        try await render(MainView(model: demo), true, "\(directory)/02-agent-junk-section-en-dark.png", AppController.windowSize)

        // 3. Lark / Docker updater residuals + new developer caches (ZH Light)
        ModaLocale.shared.preference = .chinese
        demo.mode = .mac
        demo.page = .macJunk
        demo.showMac(MacScanResult(
            junk: ScanResult(items: updaterAndMacItems, bundles: [], stats: stats, skippedFolders: []),
            large: ScanResult(items: [], bundles: [], stats: ScanStats(), skippedFolders: []),
            trashUnreadable: false,
            stats: stats,
            skippedFolders: []
        ), date: now)
        demo.disk = dualDisk
        demo.focused = updaterAndMacItems[0].path
        try await render(MainView(model: demo), false, "\(directory)/03-updater-residuals-dev-caches-zh-light.png", AppController.windowSize)

        // 4. Plan confirmation sheet showing opt-in archived_sessions Trash-only handling + .cache/go-mod (EN Light)
        ModaLocale.shared.preference = .english
        demo.mode = .devAI
        demo.page = .verdict(.safe)
        demo.show(ScanResult(items: devItems + Array(updaterAndMacItems.prefix(3)), bundles: [], stats: stats, skippedFolders: []), date: now)
        demo.disk = dualDisk
        demo.toggle(devItems[5]) // opt-in archived_sessions
        demo.toggle(devItems[9]) // opt-in .cache/go-mod
        try await render(PlanSheet(plan: .clean, model: demo), false, "\(directory)/04-plan-confirmation-en-light.png", nil)
    }

    func testZombieWorktreeFilterSortAndWording() {
        defer { ModaLocale.shared.preference = .system }

        let now = Date()
        var goneRepo = Repository(path: "/Users/demo/trees/webapp-merged-pr")
        goneRepo.linked = true
        goneRepo.remote = "github.com/demo/webapp"
        goneRepo.branch = "feat/webapp-merged-pr"
        goneRepo.upstreamGone = true
        goneRepo.hasObservedStashes = false
        goneRepo.hasUnpushedCommits = false

        var detachedRepo = Repository(path: "/Users/demo/trees/api-detached-exp")
        detachedRepo.linked = true
        detachedRepo.remote = "github.com/demo/api"
        detachedRepo.detachedHead = true
        detachedRepo.headModified = now.addingTimeInterval(-23 * 86_400)
        detachedRepo.hasObservedStashes = false
        detachedRepo.hasUnpushedCommits = false

        let bigArtifact = Item(id: 0, path: "/Users/demo/projects/webapp/node_modules", kind: .artifact, label: "node_modules", freed: 2_400_000_000, size: 2_400_000_000, files: 18_400, modified: now.addingTimeInterval(-5 * 86_400), verdict: .safe, reasons: [.regenerable])
        let activeWorktree = Item(id: 1, path: "/Users/demo/trees/webapp-active", kind: .worktree, label: "webapp-active", freed: 900_000_000, size: 900_000_000, files: 920, modified: now.addingTimeInterval(-3 * 86_400), verdict: .safe, reasons: [.everythingPushed])
        let goneZombie = Item(id: 2, path: "/Users/demo/trees/webapp-merged-pr", kind: .worktree, label: "webapp-merged-pr", freed: 420_000_000, size: 420_000_000, files: 610, modified: now.addingTimeInterval(-19 * 86_400), repositories: [goneRepo], verdict: .safe, reasons: [.everythingPushed], zombieWorktree: .upstreamGone)
        let detachedZombie = Item(id: 3, path: "/Users/demo/trees/api-detached-exp", kind: .worktree, label: "api-detached-exp", freed: 310_000_000, size: 310_000_000, files: 410, modified: now.addingTimeInterval(-23 * 86_400), repositories: [detachedRepo], verdict: .safe, reasons: [.everythingPushed], zombieWorktree: .staleDetachedHead(days: 23))

        let demo = CleanModel(store: ScanStore(url: nil), allowLiveHostSubsystems: false)
        demo.mode = .devAI
        demo.page = .overview
        demo.show(ScanResult(items: [bigArtifact, activeWorktree, goneZombie, detachedZombie], bundles: [], stats: ScanStats(), skippedFolders: []), date: now)

        XCTAssertEqual(demo.devZombieCount, 2)
        XCTAssertEqual(demo.devTotalZombieCount, 2)
        XCTAssertEqual(demo.devTotalZombieFreed, 730_000_000)

        // Default sort places largest artifact group first and active worktree ahead of zombie worktrees.
        XCTAssertEqual(demo.groups.map(\.kind), [.artifact, .worktree])
        XCTAssertEqual(demo.groups[1].main.map(\.label), ["webapp-active", "webapp-merged-pr", "api-detached-exp"])

        // Zombie-first sort elevates worktree group and zombie entries ahead of active worktrees.
        demo.devSort = .zombieFirst
        XCTAssertEqual(demo.groups.map(\.kind), [.worktree, .artifact])
        XCTAssertEqual(demo.groups[0].main.map(\.label), ["webapp-merged-pr", "api-detached-exp", "webapp-active"])

        // Filter isolates only zombie worktrees.
        demo.devFilter = .zombieWorktrees
        XCTAssertEqual(demo.visible.map(\.label), ["webapp-merged-pr", "api-detached-exp"])

        // Helper jumps straight from Overview into zombie worktrees list.
        demo.devFilter = .all
        demo.devSort = .largest
        demo.page = .overview
        demo.openZombieWorktrees()
        XCTAssertEqual(demo.page, .verdict(.safe))
        XCTAssertEqual(demo.devFilter, .zombieWorktrees)
        XCTAssertEqual(demo.devSort, .zombieFirst)

        // Group equality detects zombie badge transitions even when path/size stay equal.
        let groupBefore = Group(kind: .worktree, main: [activeWorktree], small: [], freed: 900_000_000)
        var tagged = activeWorktree
        tagged.zombieWorktree = .upstreamGone
        let groupAfter = Group(kind: .worktree, main: [tagged], small: [], freed: 900_000_000)
        XCTAssertNotEqual(groupBefore, groupAfter)

        ModaLocale.shared.preference = .chinese
        XCTAssertEqual(Wording.zombieBadge(compact: true), "已合入 / 僵尸工作树")
        XCTAssertTrue(Wording.zombieShortReason(.upstreamGone).contains("[gone]"))
        XCTAssertTrue(Wording.zombieDetailExplanation(.staleDetachedHead(days: 23)).contains("23"))
        ModaLocale.shared.preference = .english
        XCTAssertEqual(Wording.zombieBadge(compact: true), "Merged / Zombie")
        XCTAssertEqual(Wording.zombieBadge(compact: false), "Merged / Zombie Worktree")
        XCTAssertTrue(Wording.zombieDetailExplanation(.upstreamGone).contains("[gone]"))
    }

    /// Renders exactly 4 sanitized Batch B acceptance screenshots when `MODACLEAN_BATCH_B_RENDER=<dir>` is set.
    func testRenderBatchBShots() async throws {
        guard let directory = ProcessInfo.processInfo.environment["MODACLEAN_BATCH_B_RENDER"] else {
            throw XCTSkip("MODACLEAN_BATCH_B_RENDER not set")
        }
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        _ = NSApplication.shared
        let previousIcon = NSApplication.shared.applicationIconImage
        defer { NSApplication.shared.applicationIconImage = previousIcon }
        if Bundle.main.bundleURL.pathExtension != "app" {
            let iconURL = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("Resources/modaClean.png")
            if let icon = NSImage(contentsOf: iconURL) {
                NSApplication.shared.applicationIconImage = icon
            }
        }
        ModaTheme.registerBrandFont()
        defer { ModaLocale.shared.preference = .system }

        let now = Date()
        let anon1 = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
        let anon2 = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        let anon3 = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        let inventory = SystemInventory(
            docker: DockerInventory(
                status: .available,
                entries: [
                    DockerDFEntry(category: .images, totalCount: 11, activeCount: 4, sizeBytes: 12_800_000_000, reclaimableBytes: 7_400_000_000, reclaimablePercent: 58),
                    DockerDFEntry(category: .containers, totalCount: 5, activeCount: 3, sizeBytes: 420_000_000, reclaimableBytes: 180_000_000, reclaimablePercent: 43),
                    DockerDFEntry(category: .volumes, totalCount: 8, activeCount: 3, sizeBytes: 3_600_000_000, reclaimableBytes: 1_900_000_000, reclaimablePercent: 53),
                    DockerDFEntry(category: .buildCache, totalCount: 24, activeCount: 0, sizeBytes: 6_200_000_000, reclaimableBytes: 6_200_000_000, reclaimablePercent: 100),
                ],
                vmDisks: [
                    DockerVMDisk(runtime: .dockerDesktop, label: "Docker Desktop", path: "/Users/demo/Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw", allocatedBytes: 24_100_000_000, logicalBytes: 64_000_000_000),
                ],
                volumeBreakdown: DockerVolumeBreakdown(
                    anonymous: [
                        DockerDanglingVolume(name: anon1, sizeBytes: 310_000_000),
                        DockerDanglingVolume(name: anon2, sizeBytes: 180_000_000),
                        DockerDanglingVolume(name: anon3, sizeBytes: 95_000_000),
                    ],
                    namedProtected: [
                        DockerDanglingVolume(name: "demo_postgres_data", sizeBytes: 860_000_000),
                        DockerDanglingVolume(name: "api_redis_data", sizeBytes: 455_000_000),
                    ]
                ),
                imageBreakdown: DockerImageBreakdown(
                    activeCount: 4,
                    activeSizeBytes: 5_400_000_000,
                    danglingCount: 3,
                    danglingSizeBytes: 1_920_000_000,
                    danglingUniqueSizeBytes: 1_610_000_000,
                    unusedTaggedCount: 4,
                    unusedTaggedSizeBytes: 5_480_000_000,
                    unusedTaggedUniqueSizeBytes: 4_850_000_000,
                    unusedTaggedSamples: ["node:22-bookworm", "python:3.12-slim", "redis:7-alpine", "nginx:1.27"]
                )
            ),
            apfs: APFSSnapshotsInventory(status: .available, snapshots: []),
            scannedAt: now
        )

        let invModel = CleanModel(store: ScanStore(url: nil), access: access(Switch(), nil), allowLiveHostSubsystems: false)
        invModel.inventory.show(inventory)

        // 1. Docker Inventory (EN Dark)
        ModaLocale.shared.preference = .english
        try await render(SystemInventorySheet(model: invModel, initialTab: .docker), true, "\(directory)/01-docker-inventory-en-dark.png", nil)

        // 2. Docker Inventory (ZH Light)
        ModaLocale.shared.preference = .chinese
        try await render(SystemInventorySheet(model: invModel, initialTab: .docker), false, "\(directory)/02-docker-inventory-zh-light.png", nil)

        // Prepare sanitized zombie worktree list
        var goneRepo = Repository(path: "/Users/demo/worktrees/webapp-merged-pr")
        goneRepo.linked = true
        goneRepo.remote = "github.com/demo/webapp"
        goneRepo.branch = "feat/webapp-merged-pr"
        goneRepo.upstreamGone = true
        goneRepo.hasObservedStashes = false
        goneRepo.hasUnpushedCommits = false

        var detachedRepo = Repository(path: "/Users/demo/worktrees/api-detached-exp")
        detachedRepo.linked = true
        detachedRepo.remote = "github.com/demo/api-service"
        detachedRepo.detachedHead = true
        detachedRepo.headModified = now.addingTimeInterval(-23 * 86_400)
        detachedRepo.hasObservedStashes = false
        detachedRepo.hasUnpushedCommits = false

        let items: [Item] = [
            Item(id: 0, path: "/Users/demo/worktrees/webapp-merged-pr", kind: .worktree, label: "webapp-merged-pr", freed: 1_240_000_000, size: 1_240_000_000, files: 1_420, modified: now.addingTimeInterval(-18 * 86_400), repositories: [goneRepo], verdict: .safe, reasons: [.everythingPushed], zombieWorktree: .upstreamGone),
            Item(id: 1, path: "/Users/demo/worktrees/api-detached-exp", kind: .worktree, label: "api-detached-exp", freed: 860_000_000, size: 860_000_000, files: 910, modified: now.addingTimeInterval(-23 * 86_400), repositories: [detachedRepo], verdict: .safe, reasons: [.everythingPushed], zombieWorktree: .staleDetachedHead(days: 23)),
            Item(id: 2, path: "/Users/demo/worktrees/docs-active", kind: .worktree, label: "docs-active", freed: 540_000_000, size: 540_000_000, files: 380, modified: now.addingTimeInterval(-4 * 86_400), verdict: .safe, reasons: [.everythingPushed]),
            Item(id: 3, path: "/Users/demo/projects/webapp/node_modules", kind: .artifact, label: "node_modules", freed: 2_380_000_000, size: 2_380_000_000, files: 19_200, modified: now.addingTimeInterval(-6 * 86_400), verdict: .safe, reasons: [.regenerable]),
        ]
        var stats = ScanStats()
        stats.files = 21_910
        stats.directories = 1_120
        stats.seconds = 1.9

        let devModel = CleanModel(store: ScanStore(url: nil), access: access(Switch(), nil), allowLiveHostSubsystems: false)
        devModel.disk = Disk(total: 1_000_000_000_000, free: 210_000_000_000, importantFree: 242_000_000_000)
        devModel.mode = .devAI
        devModel.show(ScanResult(items: items, bundles: [], stats: stats, skippedFolders: []), date: now)

        // 3. Dev & AI list with zombie badges + filter/sort active (ZH Light)
        ModaLocale.shared.preference = .chinese
        devModel.page = .verdict(.safe)
        devModel.devFilter = .all
        devModel.devSort = .zombieFirst
        devModel.focused = items[0].path
        try await render(MainView(model: devModel), false, "\(directory)/03-zombie-worktrees-list-zh-light.png", AppController.windowSize)

        // 4. Zombie worktree Detail Inspector (EN Dark)
        ModaLocale.shared.preference = .english
        devModel.devFilter = .zombieWorktrees
        devModel.devSort = .zombieFirst
        devModel.focused = items[1].path
        try await render(MainView(model: devModel), true, "\(directory)/04-zombie-worktree-detail-en-dark.png", AppController.windowSize)
    }

    func testBatchCAppsModelAndSpaceAdvisorWording() {
        defer { ModaLocale.shared.preference = .system }

        let now = Date()
        let yesterday = now.addingTimeInterval(-86_400)
        let ps2026 = InstalledApp(
            path: "/Applications/Adobe Photoshop 2026/Adobe Photoshop 2026.app",
            name: "Adobe Photoshop 2026",
            bundleID: "com.adobe.Photoshop",
            version: "27.1.0",
            lastUsed: yesterday,
            officialUninstaller: OfficialUninstallerAdvice(kind: .adobeCreativeCloud, uninstallerPath: "/Applications/Adobe Photoshop 2026/Uninstall Adobe Photoshop 2026.app", managerName: "Adobe Creative Cloud"),
            body: Item(id: 0, path: "/Applications/Adobe Photoshop 2026/Adobe Photoshop 2026.app", kind: .folderItem, label: "Adobe Photoshop 2026", size: 4_800_000_000)
        )
        let ps2027 = InstalledApp(
            path: "/Applications/Adobe Photoshop 2027/Adobe Photoshop 2027.app",
            name: "Adobe Photoshop 2027",
            bundleID: "com.adobe.Photoshop",
            version: "28.0.0",
            lastUsed: nil,
            officialUninstaller: OfficialUninstallerAdvice(kind: .adobeCreativeCloud, uninstallerPath: "/Applications/Adobe Photoshop 2027/Uninstall Adobe Photoshop 2027.app", managerName: "Adobe Creative Cloud"),
            body: Item(id: 1, path: "/Applications/Adobe Photoshop 2027/Adobe Photoshop 2027.app", kind: .folderItem, label: "Adobe Photoshop 2027", size: 5_200_000_000)
        )
        let notes = InstalledApp(
            path: "/Applications/Notes.app",
            name: "Notes",
            bundleID: "com.acme.notes",
            version: "1.0",
            lastUsed: yesterday,
            body: Item(id: 2, path: "/Applications/Notes.app", kind: .folderItem, label: "Notes", size: 200_000_000)
        )

        let model = CleanModel(store: ScanStore(url: nil), allowLiveHostSubsystems: false)
        model.apps.show(AppsResult(apps: [ps2027, ps2026, notes]), date: now)
        XCTAssertEqual(model.apps.duplicateFamilyCount, 1)
        XCTAssertEqual(model.apps.duplicateAppCount, 2)
        XCTAssertTrue(model.apps.isMostRecentlyUsedInDuplicateFamily(ps2026))
        XCTAssertFalse(model.apps.isMostRecentlyUsedInDuplicateFamily(ps2027))

        model.apps.filter = .multiVersion
        XCTAssertEqual(model.apps.visible.map(\.name), ["Adobe Photoshop 2026", "Adobe Photoshop 2027"])
        XCTAssertFalse(model.apps.showsUnclaimed)

        XCTAssertEqual(SystemInventoryTab.allCases, [.docker, .apfs, .spaceAdvisor])
        let highSwap = SwapAdvisory(source: .both, usedBytes: 22_400_000_000, allocatedBytes: 24_000_000_000, freeBytes: 1_600_000_000, swapfileCount: 22, swapfileBytes: 24_000_000_000)
        let okSwap = SwapAdvisory(source: .sysctl, usedBytes: 6_200_000_000, allocatedBytes: 8_000_000_000)
        XCTAssertTrue(highSwap.needsRestartReminder)
        XCTAssertFalse(okSwap.needsRestartReminder)

        ModaLocale.shared.preference = .chinese
        XCTAssertEqual(SystemInventoryTab.spaceAdvisor.title, "空间顾问")
        XCTAssertTrue(Wording.swapOverviewNotice(highSwap).contains("15 GB"))
        XCTAssertTrue(Wording.imBuiltinPath(.wechat).contains("存储空间管理"))
        XCTAssertTrue(Wording.imBuiltinPath(.feishuLark).contains("清理缓存"))
        XCTAssertTrue(Wording.officialUninstallerTitle(ps2026.officialUninstaller!).contains("Adobe Creative Cloud"))

        ModaLocale.shared.preference = .english
        XCTAssertEqual(SystemInventoryTab.spaceAdvisor.title, "Space Advisor")
        XCTAssertTrue(Wording.swapOverviewNotice(highSwap).contains("15 GB"))
        XCTAssertTrue(Wording.lastUsedSummary(nil, neverOpened: true).contains("Never opened"))
    }

    /// Renders exactly 4 sanitized Batch C acceptance screenshots when `MODACLEAN_BATCH_C_RENDER=<dir>` is set.
    func testRenderBatchCShots() async throws {
        guard let directory = ProcessInfo.processInfo.environment["MODACLEAN_BATCH_C_RENDER"] else {
            throw XCTSkip("MODACLEAN_BATCH_C_RENDER not set")
        }
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        _ = NSApplication.shared
        let previousIcon = NSApplication.shared.applicationIconImage
        defer { NSApplication.shared.applicationIconImage = previousIcon }
        if Bundle.main.bundleURL.pathExtension != "app" {
            let iconURL = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("Resources/modaClean.png")
            if let icon = NSImage(contentsOf: iconURL) {
                NSApplication.shared.applicationIconImage = icon
            }
        }
        ModaTheme.registerBrandFont()
        defer { ModaLocale.shared.preference = .system }

        let now = Date()
        let advisor = SpaceAdvisorInventory(
            icloudDrive: ICloudDriveAdvisory(
                status: .available,
                rootPath: "/Users/demo/Library/Mobile Documents/com~apple~CloudDocs",
                totalLocalBytes: 18_400_000_000,
                topDirectories: [
                    ICloudDriveDirectory(name: "Design Assets", path: "/Users/demo/Library/Mobile Documents/com~apple~CloudDocs/Design Assets", localBytes: 9_800_000_000, localFiles: 412, modified: now.addingTimeInterval(-3 * 86_400)),
                    ICloudDriveDirectory(name: "Project Archive", path: "/Users/demo/Library/Mobile Documents/com~apple~CloudDocs/Project Archive", localBytes: 5_400_000_000, localFiles: 189, modified: now.addingTimeInterval(-19 * 86_400)),
                    ICloudDriveDirectory(name: "Video Drafts", path: "/Users/demo/Library/Mobile Documents/com~apple~CloudDocs/Video Drafts", localBytes: 3_200_000_000, localFiles: 28, modified: now.addingTimeInterval(-42 * 86_400)),
                ],
                skippedDatalessCount: 148
            ),
            swap: SwapAdvisory(
                source: .both,
                usedBytes: 22_400_000_000,
                allocatedBytes: 25_769_803_776,
                freeBytes: 3_369_803_776,
                swapfileCount: 24,
                swapfileBytes: 25_769_803_776,
                encrypted: true
            ),
            tartVMs: TartVMAdvisory(
                status: .available,
                rootPath: "/Users/demo/.tart/vms",
                vms: [
                    TartVMInfo(
                        name: "macos-test-vm",
                        path: "/Users/demo/.tart/vms/macos-test-vm",
                        logicalBytes: 50_000_000_000,
                        allocatedBytes: 28_600_000_000,
                        privateBytes: 7_200_000_000,
                        sharesBlocks: true,
                        lastModified: now.addingTimeInterval(-47 * 86_400),
                        idleDays: 47,
                        deleteCommand: "tart delete macos-test-vm"
                    ),
                    TartVMInfo(
                        name: "ubuntu-ci-base",
                        path: "/Users/demo/.tart/vms/ubuntu-ci-base",
                        logicalBytes: 30_000_000_000,
                        allocatedBytes: 14_800_000_000,
                        privateBytes: 14_800_000_000,
                        sharesBlocks: false,
                        lastModified: now.addingTimeInterval(-6 * 86_400),
                        idleDays: 6,
                        deleteCommand: "tart delete ubuntu-ci-base"
                    ),
                ]
            ),
            imMedia: IMMediaAdvisory(apps: [
                IMMediaAppFootprint(kind: .wechat, paths: ["/Users/demo/Library/Containers/com.tencent.xinWeChat/Data/Documents/xwechat_files"], totalBytes: 19_200_000_000, permissionRequired: false, present: true),
                IMMediaAppFootprint(kind: .feishuLark, paths: ["/Users/demo/Library/Application Support/LarkShell"], totalBytes: 8_600_000_000, permissionRequired: false, present: true),
            ])
        )

        let inventory = SystemInventory(
            docker: DockerInventory(
                status: .available,
                entries: [
                    DockerDFEntry(category: .images, totalCount: 9, activeCount: 3, sizeBytes: 11_400_000_000, reclaimableBytes: 6_200_000_000, reclaimablePercent: 54),
                    DockerDFEntry(category: .buildCache, totalCount: 18, activeCount: 0, sizeBytes: 4_800_000_000, reclaimableBytes: 4_800_000_000, reclaimablePercent: 100),
                ],
                vmDisks: [
                    DockerVMDisk(runtime: .dockerDesktop, label: "Docker Desktop", path: "/Users/demo/Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw", allocatedBytes: 19_600_000_000, logicalBytes: 64_000_000_000),
                ]
            ),
            apfs: APFSSnapshotsInventory(
                status: .available,
                snapshots: [
                    APFSSnapshot(name: "com.apple.TimeMachine.2027-01-01-090000.local", dateToken: "2027-01-01-090000", date: now.addingTimeInterval(-86_400), isTimeMachine: true),
                ]
            ),
            advisor: advisor,
            scannedAt: now
        )

        let invModel = CleanModel(store: ScanStore(url: nil), access: access(Switch(), nil), allowLiveHostSubsystems: false)
        invModel.disk = Disk(total: 1_000_000_000_000, free: 186_000_000_000, importantFree: 224_000_000_000)
        invModel.inventory.show(inventory)

        // 1. Space Advisor tab (EN, dark)
        ModaLocale.shared.preference = .english
        try await render(SystemInventorySheet(model: invModel, initialTab: .spaceAdvisor), true, "\(directory)/01-space-advisor-en-dark.png", nil)

        // 2. Space Advisor tab (ZH, light)
        ModaLocale.shared.preference = .chinese
        try await render(SystemInventorySheet(model: invModel, initialTab: .spaceAdvisor), false, "\(directory)/02-space-advisor-zh-light.png", nil)

        // 3. Overview (ZH, light): subtle Swap > 15 GB notice + Space Advisor entry card alongside Docker & APFS cards
        let devItems: [Item] = [
            Item(id: 0, path: "/Users/demo/projects/web/node_modules", kind: .artifact, label: "node_modules", freed: 2_840_000_000, size: 2_840_000_000, files: 19_200, modified: now.addingTimeInterval(-5 * 86_400), verdict: .safe, reasons: [.regenerable]),
            Item(id: 1, path: "/Users/demo/projects/core/.build", kind: .artifact, label: ".build", freed: 4_120_000_000, size: 4_120_000_000, files: 6_400, modified: now.addingTimeInterval(-9 * 86_400), verdict: .safe, reasons: [.regenerable]),
            Item(id: 2, path: "/Users/demo/worktrees/feature-archive", kind: .worktree, label: "feature-archive", freed: 1_320_000_000, size: 1_320_000_000, files: 810, modified: now.addingTimeInterval(-19 * 86_400), verdict: .review, reasons: [.notGit]),
        ]
        var devStats = ScanStats()
        devStats.files = 26_410
        devStats.directories = 1_480
        devStats.seconds = 1.7
        invModel.mode = .devAI
        invModel.page = .overview
        invModel.show(ScanResult(items: devItems, bundles: [], stats: devStats, skippedFolders: []), date: now)
        invModel.disk = Disk(total: 1_000_000_000_000, free: 186_000_000_000, importantFree: 224_000_000_000)
        try await render(MainView(model: invModel), false, "\(directory)/03-overview-swap-advisor-zh-light.png", AppController.windowSize)

        // 4. Apps view (EN, dark): multi-version duplicate grouping + lastUsed + Adobe Creative Cloud official uninstaller notice
        ModaLocale.shared.preference = .english
        let appsModel = CleanModel(store: ScanStore(url: nil), access: access(Switch(), nil), allowLiveHostSubsystems: false)
        let ps2026 = InstalledApp(
            path: "/Applications/Adobe Photoshop 2026/Adobe Photoshop 2026.app",
            name: "Adobe Photoshop 2026",
            bundleID: "com.adobe.Photoshop",
            version: "27.1.0",
            lastUsed: now.addingTimeInterval(-22 * 3_600),
            officialUninstaller: OfficialUninstallerAdvice(kind: .adobeCreativeCloud, uninstallerPath: "/Applications/Adobe Photoshop 2026/Uninstall Adobe Photoshop 2026.app", managerName: "Adobe Creative Cloud"),
            body: Item(id: 0, path: "/Applications/Adobe Photoshop 2026/Adobe Photoshop 2026.app", kind: .folderItem, label: "Adobe Photoshop 2026", size: 4_850_000_000),
            caches: [Item(id: 1, path: "/Users/demo/Library/Caches/com.adobe.Photoshop", kind: .appCache, label: "com.adobe.Photoshop", freed: 420_000_000, size: 420_000_000, verdict: .safe, reasons: [.appCache])],
            data: [Item(id: 2, path: "/Users/demo/Library/Application Support/Adobe/Photoshop 2026", kind: .appData, label: "Photoshop 2026", freed: 0, size: 1_120_000_000)],
            shared: ["/Users/demo/Library/Caches/com.adobe.Photoshop"]
        )
        let ps2027 = InstalledApp(
            path: "/Applications/Adobe Photoshop 2027/Adobe Photoshop 2027.app",
            name: "Adobe Photoshop 2027",
            bundleID: "com.adobe.Photoshop",
            version: "28.0.0",
            lastUsed: nil,
            officialUninstaller: OfficialUninstallerAdvice(kind: .adobeCreativeCloud, uninstallerPath: "/Applications/Adobe Photoshop 2027/Uninstall Adobe Photoshop 2027.app", managerName: "Adobe Creative Cloud"),
            body: Item(id: 3, path: "/Applications/Adobe Photoshop 2027/Adobe Photoshop 2027.app", kind: .folderItem, label: "Adobe Photoshop 2027", size: 5_240_000_000),
            caches: [Item(id: 4, path: "/Users/demo/Library/Caches/com.adobe.Photoshop", kind: .appCache, label: "com.adobe.Photoshop", freed: 420_000_000, size: 420_000_000, verdict: .safe, reasons: [.appCache])],
            shared: ["/Users/demo/Library/Caches/com.adobe.Photoshop"]
        )
        let blender42 = InstalledApp(
            path: "/Applications/Blender 4.2/Blender 4.2.app",
            name: "Blender 4.2",
            bundleID: "org.blenderfoundation.blender",
            version: "4.2.3",
            lastUsed: now.addingTimeInterval(-3 * 86_400),
            body: Item(id: 5, path: "/Applications/Blender 4.2/Blender 4.2.app", kind: .folderItem, label: "Blender 4.2", size: 1_180_000_000)
        )
        let blender43 = InstalledApp(
            path: "/Applications/Blender 4.3/Blender 4.3.app",
            name: "Blender 4.3",
            bundleID: "org.blenderfoundation.blender",
            version: "4.3.0",
            lastUsed: now.addingTimeInterval(-45 * 86_400),
            body: Item(id: 6, path: "/Applications/Blender 4.3/Blender 4.3.app", kind: .folderItem, label: "Blender 4.3", size: 1_310_000_000)
        )
        let illustrator = InstalledApp(
            path: "/Applications/Adobe Illustrator 2026/Adobe Illustrator 2026.app",
            name: "Adobe Illustrator 2026",
            bundleID: "com.adobe.illustrator",
            version: "30.0.0",
            lastUsed: now.addingTimeInterval(-12 * 86_400),
            officialUninstaller: OfficialUninstallerAdvice(kind: .adobeCreativeCloud, uninstallerPath: "/Applications/Adobe Illustrator 2026/Uninstall Adobe Illustrator 2026.app", managerName: "Adobe Creative Cloud"),
            body: Item(id: 7, path: "/Applications/Adobe Illustrator 2026/Adobe Illustrator 2026.app", kind: .folderItem, label: "Adobe Illustrator 2026", size: 3_420_000_000)
        )
        appsModel.mode = .mac
        appsModel.page = .apps
        appsModel.apps.show(AppsResult(apps: [ps2026, ps2027, illustrator, blender43, blender42]), date: now)
        appsModel.apps.filter = .multiVersion
        appsModel.focused = ps2026.path
        try await render(MainView(model: appsModel), true, "\(directory)/04-apps-multiversion-uninstaller-en-dark.png", AppController.windowSize)
    }

    private func render(_ view: some View, _ dark: Bool, _ path: String, _ size: CGSize? = nil) async throws {
        let host = NSHostingView(rootView: view.appLocale())
        host.safeAreaRegions = []
        let frame = CGRect(origin: .zero, size: size ?? host.fittingSize)
        // Same as the real window: content never resizes it.
        host.sizingOptions = []
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.backgroundColor = ModaTheme.nsCanvas
        window.contentView = host
        host.frame = frame
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(350))
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: path))
    }
}
