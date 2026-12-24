import CleanCore
import Foundation
import Observation

/// 上次扫描的结果，下次打开时立刻显示，不用等。
struct ScanStore {
    var url: URL?

    static let standard = ScanStore(url: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
        .appendingPathComponent("modaClean/last-scan.json"))

    struct Saved: Codable {
        var date: Date
        var includesProtected: Bool
        var result: ScanResult
    }

    func load() -> Saved? {
        guard let url, let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Saved.self, from: data)
    }

    func save(_ saved: Saved) {
        guard let url, let data = try? JSONEncoder().encode(saved) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // 里面有本机路径，只允许当前用户读取。
        guard (try? data.write(to: url, options: .atomic)) != nil else { return }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

/// 列表里的一组。小项目默认收起，避免几百个零碎文件夹淹没真正占地方的。
struct Group: Identifiable, Equatable {
    var kind: Kind
    var main: [Item]
    var small: [Item]
    var freed: Int64
    var id: Kind { kind }

    static func == (a: Group, b: Group) -> Bool {
        a.kind == b.kind && a.freed == b.freed && a.main.map(\.path) == b.main.map(\.path) && a.small.count == b.small.count
    }
}

/// 面积图上的一块。太小的合成一块「其余」，否则图上全是碎屑。
struct MapTile: Identifiable {
    var id: String
    var verdict: Verdict
    var items: [Item]
    var bytes: Int64

    /// 只代表一个项目时才有。
    var item: Item? { items.count == 1 ? items[0] : nil }
}

struct MapBlock: Identifiable {
    var id: String
    var verdict: Verdict
    var tiles: [MapTile]
    var bytes: Int64

    init(id: String, verdict: Verdict, items: [Item], limit: Int) {
        let sorted = items.filter { $0.freed > 0 }.sorted { ($0.freed, $1.path) > ($1.freed, $0.path) }
        let cut = sorted.count > limit + 1 ? limit : sorted.count
        var tiles = sorted[..<cut].map { MapTile(id: $0.path, verdict: verdict, items: [$0], bytes: $0.freed) }
        let rest = Array(sorted[cut...])
        if !rest.isEmpty { tiles.append(MapTile(id: "rest-" + id, verdict: verdict, items: rest, bytes: rest.reduce(0) { $0 + $1.freed })) }
        self.id = id
        self.verdict = verdict
        // 「其余」也按大小排，否则面积图会挤出细条。
        self.tiles = tiles.sorted { $0.bytes > $1.bytes }
        bytes = tiles.reduce(0) { $0 + $1.bytes }
    }
}

struct Disk: Equatable {
    var total: Int64 = 0
    var free: Int64 = 0

    static func current() -> Disk {
        let keys: Set<URLResourceKey> = [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey]
        guard let values = try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: keys) else { return Disk() }
        return Disk(total: Int64(values.volumeTotalCapacity ?? 0), free: values.volumeAvailableCapacityForImportantUsage ?? 0)
    }
}

enum Page: Hashable {
    case overview
    case verdict(Verdict)
    case history
    case general
    case updates

    static let all: [Page] = [.overview] + Verdict.allCases.map(Page.verdict) + [.history, .general, .updates]

    static func adjacent(to page: Page, delta: Int) -> Page {
        guard let index = all.firstIndex(of: page) else { return all[0] }
        return all[min(max(index + delta, 0), all.count - 1)]
    }
}

struct Summary: Equatable {
    var count = 0
    var freed: Int64 = 0
}

/// 正在进行的清理。
struct Progress: Equatable {
    var total = 0
    var finished = 0
    var current = ""
    /// 文件夹都移走了，正在释放空间。
    var erasing = false
    var stage: RescueStage?
}

/// 清理结果。跳过的每一项都要说明原因。
struct Report {
    var rescued: CleanRecord?
    var done: [CleanRecord] = []
    var skipped: [(item: Item, why: String)] = []
    var before = Disk()
    var after = Disk()

    /// 已经腾出来的，和还要清空废纸篓才会腾出来的，分开说。
    var erased: Int64 { done.filter { $0.method == .erased }.reduce(0) { $0 + $1.freed } }
    var trashed: Int64 { done.filter { $0.method == .trashed }.reduce(0) { $0 + $1.freed } }
}

@MainActor
@Observable
final class CleanModel {
    static let smallSize: Int64 = 20_000_000
    static let refreshInterval: TimeInterval = 600

    var page = Page.overview { didSet { if page != oldValue { focused = nil; rebuild() } } }
    var section: Verdict {
        get { if case .verdict(let verdict) = page { verdict } else { .safe } }
        set { page = .verdict(newValue) }
    }
    var query = "" { didSet { if query != oldValue { rebuild() } } }
    var focused: String?
    var expanded: Set<Kind> = []
    private(set) var groups: [Group] = []
    private(set) var overview: [MapBlock] = []
    private(set) var map: [MapBlock] = []
    private(set) var disk = Disk()
    private(set) var summaries: [Verdict: Summary] = [:]
    private(set) var selected = Summary()
    private(set) var stats = ScanStats()
    private(set) var scanning = false
    private(set) var scannedAt: Date?
    private(set) var includesProtected = false
    private(set) var progress: Progress?
    private(set) var report: Report?
    private(set) var history: [CleanRecord] = []

    @ObservationIgnored private var items: [String: Item] = [:]
    /// 随所在文件夹一起清理的产物，不单独列出，也不单独计数。
    @ObservationIgnored private var covered: Set<String> = []
    @ObservationIgnored private var result: ScanResult?
    /// 可清理的默认选中，这里记下用户取消的；需确认的默认不选，这里记下用户勾上的。
    private var excluded: Set<String> = []
    private var included: Set<String> = []
    @ObservationIgnored private let store: ScanStore
    @ObservationIgnored private let cleaner: Cleaner
    @ObservationIgnored private let options: ScanOptions
    @ObservationIgnored private let support: URL
    @ObservationIgnored private let defaults: UserDefaults?
    private static let excludedKey = "excludedPaths"
    @ObservationIgnored private var scanner: CleanCore.Scanner?
    @ObservationIgnored private let inbox = Inbox()

    init(store: ScanStore, options: ScanOptions = ScanOptions(), support: URL = Cleaner.defaultSupport, cleaner: Cleaner? = nil, defaults: UserDefaults? = nil) {
        self.store = store
        self.options = options
        self.support = support
        self.cleaner = cleaner ?? Cleaner(options: options, support: support)
        self.defaults = defaults
        excluded = Set(defaults?.stringArray(forKey: Self.excludedKey) ?? [])
    }

    /// 有上次的结果就先显示；隔得不久就不重扫。
    func start() {
        disk = .current()
        history = History(support).load()
        let cleaner = cleaner
        Task.detached(priority: .utility) { cleaner.resume() }
        if let saved = store.load() {
            includesProtected = saved.includesProtected
            show(saved.result, date: saved.date)
            if -saved.date.timeIntervalSinceNow < Self.refreshInterval { return }
        }
        rescan()
    }

    func rescan(includingProtected: Bool? = nil) {
        guard !scanning, progress == nil else { return }
        if let includingProtected { includesProtected = includingProtected }
        scanning = true
        stats = ScanStats()
        // 已有结果时，新结果攒齐再一次换上，列表不会在眼前乱跳。
        let streaming = result == nil
        var options = options
        options.includeProtected = includesProtected
        let inbox = inbox
        let scanner = CleanCore.Scanner(options: options) { inbox.add($0) }
        self.scanner = scanner
        Task { [weak self] in
            async let finished = Task.detached(priority: .userInitiated) { scanner.run() }.value
            let ticker = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(120))
                    self?.drain(streaming: streaming)
                }
            }
            let result = await finished
            ticker.cancel()
            guard let self else { return }
            _ = inbox.take()
            scanning = false
            self.scanner = nil
            guard let result else { return }
            let now = Date()
            show(result, date: now)
            let saved = ScanStore.Saved(date: now, includesProtected: includesProtected, result: result), store = store
            Task.detached(priority: .utility) { store.save(saved) }
        }
    }

    func cancel() { scanner?.cancel() }

    func show(_ result: ScanResult, date: Date) {
        self.result = result
        scannedAt = date
        stats = result.stats
        disk = .current()
        items = Dictionary(result.items.map { ($0.path, $0) }, uniquingKeysWith: { $1 })
        let paths = Set(items.keys)
        included.formIntersection(paths)
        rebuild()
    }

    private func drain(streaming: Bool) {
        let (found, progress) = inbox.take()
        if let progress { stats = progress }
        guard streaming, !found.isEmpty else { return }
        for item in found { items[item.path] = item }
        rebuild()
    }

    // MARK: - 选择

    func isSelected(_ item: Item) -> Bool {
        switch item.verdict {
        case .safe: !excluded.contains(item.path)
        case .review: included.contains(item.path)
        default: false
        }
    }

    func isSelected(_ tile: MapTile) -> Bool { tile.items.allSatisfy(isSelected) }

    /// 点图上的一块：去到它所在的页，并选中那一行。
    func open(_ tile: MapTile) {
        section = tile.verdict
        guard let item = tile.item else {
            if let kind = tile.items.first?.kind { expanded.insert(kind) }
            return
        }
        if !visible.contains(where: { $0.path == item.path }) { expanded.insert(item.kind) }
        focused = item.path
    }

    /// 四类加起来的总量。
    var found: Int64 { summaries.values.reduce(0) { $0 + $1.freed } }

    func canSelect(_ item: Item) -> Bool { item.verdict == .safe || item.verdict == .review }

    func toggle(_ item: Item) { set([item], !isSelected(item)) }

    func set(_ list: [Item], _ on: Bool) {
        for item in list {
            if item.verdict == .safe {
                if on { excluded.remove(item.path) } else { excluded.insert(item.path) }
            } else if item.verdict == .review {
                if on { included.insert(item.path) } else { included.remove(item.path) }
            }
        }
        // 用户说过不清的，下次打开也记得。
        defaults?.set(Array(excluded), forKey: Self.excludedKey)
        updateSelected()
    }

    // MARK: - 清理

    var working: Bool { progress != nil }

    /// 保全留下的备份，还没放回的才算。
    var backups: Summary {
        let archives = history.filter { !$0.restored }.compactMap(\.archive)
        let sizes = archives.compactMap { try? URL(fileURLWithPath: $0).resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize }
        return Summary(count: sizes.count, freed: Int64(sizes.reduce(0, +)))
    }

    var backupFolder: URL { support.appendingPathComponent("Rescued") }

    func clean() async {
        let chosen = selection
        guard !working, !chosen.isEmpty else { return }
        await run(total: chosen.count) { cleaner, notify in
            cleaner.clean(chosen, onEvent: notify)
            return nil
        }
    }

    func rescue(_ item: Item) async {
        guard !working else { return }
        await run(total: 1) { cleaner, notify in
            notify(.started(item))
            let outcome = cleaner.rescue(item) { stage in Task { @MainActor in self.progress?.stage = stage } }
            notify(.finished(item, outcome))
            if case .done(let record) = outcome { return record }
            return nil
        }
    }

    func stop() { cleaner.stop() }
    func dismissReport() { report = nil }

    private func run(total: Int, _ body: @escaping @Sendable (Cleaner, @escaping @Sendable (CleanEvent) -> Void) -> CleanRecord?) async {
        // 正在后台重扫时先停下，免得两边同时读写。
        progress = Progress(total: total)
        scanner?.cancel()
        while scanning { try? await Task.sleep(for: .milliseconds(20)) }
        report = nil
        let before = Disk.current(), cleaner = cleaner
        let (events, feed) = AsyncStream.makeStream(of: CleanEvent.self)
        let job = Task.detached(priority: .userInitiated) {
            defer { feed.finish() }
            return body(cleaner) { feed.yield($0) }
        }
        var result = Report(before: before)
        for await event in events {
            switch event {
            case .started(let item): progress?.current = Wording.title(item)
            case .finished(let item, let outcome):
                progress?.finished += 1
                switch outcome {
                case .done(let record): result.done.append(record)
                case .skipped(let reason): result.skipped.append((item, Wording.skip(reason)))
                case .failed(let message): result.skipped.append((item, Wording.failure(message)))
                }
            case .erasing: progress?.erasing = true
            }
        }
        result.rescued = await job.value
        result.after = .current()
        progress = nil
        report = result
        forget(Set(result.done.map(\.path)))
        history = History(support).load()
        // 别处共享的数据可能因此变成独占，重扫一遍数字才准。
        if !result.done.isEmpty { rescan() }
    }

    private func forget(_ paths: Set<String>) {
        guard var result, !paths.isEmpty else { return }
        let gone = Set(result.items.filter { item in paths.contains { item.path == $0 || item.path.hasPrefix($0 + "/") } }.map(\.id))
        result.items.removeAll { gone.contains($0.id) }
        result.bundles.removeAll { !gone.isDisjoint(with: $0.items) }
        show(result, date: scannedAt ?? Date())
    }

    /// 返回空表示已经放回去，否则是给用户看的原因。
    func restore(_ record: CleanRecord) async -> String? {
        let cleaner = cleaner
        let result = await Task.detached(priority: .userInitiated) { Result { try cleaner.restore(record) } }.value
        history = History(support).load()
        switch result {
        case .success(let connected):
            rescan()
            return connected ? nil : Wording.disconnected
        case .failure(let error): return Wording.restoreFailure(error)
        }
    }

    /// 当前页能看到的全部项目，按显示顺序。
    var visible: [Item] { groups.flatMap { $0.main + (expanded.contains($0.kind) ? $0.small : []) } }
    var all: [Item] { groups.flatMap { $0.main + $0.small } }
    var focusedItem: Item? { focused.flatMap { items[$0] } }
    var selection: [Item] { items.values.filter { isSelected($0) && !covered.contains($0.path) }.sorted { $0.freed > $1.freed } }

    func move(_ step: Int) {
        let list = visible
        guard !list.isEmpty else { return }
        let index = list.firstIndex { $0.path == focused }.map { min(max($0 + step, 0), list.count - 1) } ?? (step > 0 ? 0 : list.count - 1)
        focused = list[index].path
    }

    // MARK: - 汇总

    private func rebuild() {
        let byID = Dictionary(items.values.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        covered = Set(items.values.filter { $0.parent.flatMap { byID[$0] }?.verdict == .safe }.map(\.path))
        let shown = items.values.filter { $0.verdict != nil && !covered.contains($0.path) }
        summaries = Dictionary(grouping: shown, by: { $0.verdict! }).mapValues { Summary(count: $0.count, freed: reclaimable($0)) }
        let text = query.trimmingCharacters(in: .whitespaces)
        let page = shown.filter { $0.verdict == section && (text.isEmpty || $0.path.localizedCaseInsensitiveContains(text)) }
        let next = Dictionary(grouping: page, by: \.kind).map { kind, list in
            let sorted = list.sorted { ($0.freed, $1.path) > ($1.freed, $0.path) }
            let small = sorted.firstIndex { $0.freed < Self.smallSize } ?? sorted.count
            // 收起一两项没有意义；整组都小时也至少露出几项。
            let cut = sorted.count - max(small, 3) < 3 || !text.isEmpty ? sorted.count : max(small, 3)
            return Group(kind: kind, main: Array(sorted[..<cut]), small: Array(sorted[cut...]), freed: reclaimable(list))
        }.sorted { $0.freed > $1.freed }
        if next != groups { groups = next }
        let byVerdict = Dictionary(grouping: shown, by: { $0.verdict! })
        overview = Verdict.allCases.map { MapBlock(id: $0.rawValue, verdict: $0, items: byVerdict[$0] ?? [], limit: 64) }.filter { $0.bytes > 0 }.sorted { $0.bytes > $1.bytes }
        map = [MapBlock(id: section.rawValue, verdict: section, items: page, limit: 64)].filter { $0.bytes > 0 }
        updateSelected()
    }

    private func updateSelected() {
        let chosen = selection
        selected = Summary(count: chosen.count, freed: reclaimable(chosen))
    }

    private func reclaimable(_ list: [Item]) -> Int64 {
        guard let result else { return list.reduce(0) { $0 + $1.freed } }
        return result.reclaimable(Set(list.map(\.id)))
    }
}

/// 扫描线程往里放，主线程定时取走，界面不会被几千条事件淹没。
private final class Inbox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Item] = []
    private var progress: ScanStats?

    func add(_ event: ScanEvent) {
        lock.withLock {
            switch event {
            case .item(let item): items.append(item)
            case .progress(let stats): progress = stats
            }
        }
    }

    func take() -> ([Item], ScanStats?) {
        lock.withLock {
            defer { items = []; progress = nil }
            return (items, progress)
        }
    }
}
