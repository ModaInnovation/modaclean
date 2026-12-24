@testable import CleanCore
@testable import modaClean
import ModaAppCore
import ModaDesign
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
        // 重扫后编号会变，选择按路径保留；变成「有未保存内容」的自动失效。
        model.show(ScanResult(items: [item(7, "/b", .temporary, .keep), item(8, "/a")], bundles: [], stats: ScanStats(), skippedFolders: []), date: Date())
        XCTAssertTrue(model.selection.isEmpty)
    }

    func testContentsOfCleanedFolderAreNotCountedTwice() {
        let model = model([item(0, "/t", .worktree, .safe, freed: 10), item(1, "/t/node_modules", freed: 100, parent: 0),
                           item(2, "/k", .worktree, .keep, freed: 10), item(3, "/k/node_modules", freed: 1000, parent: 2)])
        XCTAssertEqual(Set(model.all.map(\.path)), ["/t", "/k/node_modules"])
        XCTAssertEqual(model.selected.freed, 1110)
        XCTAssertEqual(model.selected.count, 2, "列表里看得到几项，就说选了几项")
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
        XCTAssertEqual(block.bytes, model.all.reduce(0) { $0 + $1.freed }, "合并的一块不能漏算")
        let tile = try XCTUnwrap(block.tiles.first { $0.item != nil && $0.bytes < 10_000_000 })
        model.open(tile)
        XCTAssertEqual(model.page, .verdict(.safe))
        XCTAssertTrue(model.visible.contains { $0.path == model.focused })
        XCTAssertTrue(model.isSelected(tile))
        model.toggle(try XCTUnwrap(tile.item))
        XCTAssertFalse(model.isSelected(tile))
    }

    func testLastScanIsRestored() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = ScanStore(url: folder.appendingPathComponent("scan.json"))
        store.save(.init(date: Date(), includesProtected: false, result: ScanResult(items: [item(0, "/a")], bundles: [], stats: ScanStats(), skippedFolders: [])))
        let mode = try FileManager.default.attributesOfItem(atPath: try XCTUnwrap(store.url).path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        let model = CleanModel(store: store)
        model.start()
        XCTAssertFalse(model.scanning, "刚扫过，不必重扫")
        XCTAssertEqual(model.all.map(\.path), ["/a"])
    }

    /// 从扫描到清理、保全、放回，在假的用户目录里走一遍。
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
        try write("tmp/job/repo/a.txt", "只有这一份")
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

        // 扫描还没结束就点清理，也要先等它停下。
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

        // 取消勾选的，下次打开也记得。
        let next = make()
        next.start()
        while next.scanning { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(next.selected.count, 0)
        XCTAssertEqual(next.history.count, 2)
    }

    func testSidebarPageNavigationClampsAtEnds() {
        XCTAssertEqual(Page.adjacent(to: .overview, delta: -1), .overview)
        XCTAssertEqual(Page.adjacent(to: .overview, delta: 1), .verdict(.safe))
        XCTAssertEqual(Page.adjacent(to: .verdict(.review), delta: -1), .verdict(.safe))
        XCTAssertEqual(Page.adjacent(to: .verdict(.review), delta: 1), .verdict(.keep))
        XCTAssertEqual(Page.adjacent(to: .updates, delta: -1), .general)
        XCTAssertEqual(Page.adjacent(to: .updates, delta: 1), .updates)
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

    /// 用本机真实数据出图并计时：MODACLEAN_RENDER=<目录> swift test --filter testRenderPages
    func testRenderPages() async throws {
        guard let directory = ProcessInfo.processInfo.environment["MODACLEAN_RENDER"] else { throw XCTSkip("未指定截图目录") }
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
        ModaLocale.shared.preference = .chinese
        // MODACLEAN_RESULT=<存档> 直接用已有的扫描结果，不重扫。官网截图用编造的数据，不能露出真实项目。
        let saved = try ProcessInfo.processInfo.environment["MODACLEAN_RESULT"].map { try XCTUnwrap(ScanStore(url: URL(fileURLWithPath: $0)).load()) }
        let cache = URL(fileURLWithPath: directory).appendingPathComponent("scan.json")
        let model = CleanModel(store: ScanStore(url: cache))
        let clock = ContinuousClock(), start = clock.now
        if let saved { model.show(saved.result, date: Date()) } else { model.rescan() }
        var first: Duration?, half: Duration?, timeline: [(Duration, Int64)] = [], longest = Duration.zero, last = clock.now, shot = false
        while model.scanning {
            try await Task.sleep(for: .milliseconds(16))
            longest = max(longest, clock.now - last)
            last = clock.now
            let freed = model.summaries[.safe]?.freed ?? 0
            if first == nil, freed > 0 { first = clock.now - start }
            timeline.append((clock.now - start, freed))
            if !shot, freed > 15_000_000_000 {
                shot = true
                try await render(MainView(model: model), false, "\(directory)/scanning.png")
                last = clock.now
            }
        }
        if let total = timeline.last { half = timeline.first { $0.1 * 2 >= total.1 }?.0 }
        print("首个结果", first as Any, "一半空间", half as Any, "全部", clock.now - start, "主线程最长停顿", longest)
        let rebuild = clock.measure { model.query = "a"; model.query = "" }
        print("重建列表两次", rebuild, "项目数", model.all.count)

        for (language, dark) in [(ModaLanguage.chinese, false), (.english, true), (.english, false)] {
            let look = (language == .chinese ? "zh" : "en") + (dark ? "-dark" : "-light")
            ModaLocale.shared.preference = language
            model.page = .overview
            try await render(MainView(model: model), dark, "\(directory)/overview-\(look).png")
            for (page, name) in [(Page.history, "history"), (.general, "general"), (.updates, "updates")] {
                model.page = page
                try await render(MainView(model: model), dark, "\(directory)/\(name)-\(look).png")
            }
            for verdict in Verdict.allCases {
                model.section = verdict
                model.move(1)
                if verdict == .safe { model.move(1) }
                try await render(MainView(model: model), dark, "\(directory)/\(verdict.rawValue)-\(look).png")
            }
            model.section = .keep
            model.move(1)
            let held = try XCTUnwrap(model.all.first { $0.reasons.count > 2 } ?? model.focusedItem)
            model.focused = held.path
            try await render(MainView(model: model), dark, "\(directory)/unsaved-\(look).png")
            try await render(PlanSheet(plan: .clean, model: model), dark, "\(directory)/plan-\(look).png", nil)
            try await render(PlanSheet(plan: .rescue(held), model: model), dark, "\(directory)/rescue-\(look).png", nil)
        }
        ModaLocale.shared.preference = .system
    }

    private func render(_ view: some View, _ dark: Bool, _ path: String, _ size: CGSize? = AppController.windowSize) async throws {
        let host = NSHostingView(rootView: view.appLocale())
        host.safeAreaRegions = []
        let frame = CGRect(origin: .zero, size: size ?? host.fittingSize)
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
