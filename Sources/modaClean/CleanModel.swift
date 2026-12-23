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

struct Summary: Equatable {
    var count = 0
    var freed: Int64 = 0
}

@MainActor
@Observable
final class CleanModel {
    static let smallSize: Int64 = 20_000_000
    static let refreshInterval: TimeInterval = 600

    var section = Verdict.safe { didSet { if section != oldValue { focused = nil; rebuild() } } }
    var query = "" { didSet { if query != oldValue { rebuild() } } }
    var focused: String?
    var expanded: Set<Kind> = []
    private(set) var groups: [Group] = []
    private(set) var summaries: [Verdict: Summary] = [:]
    private(set) var selected = Summary()
    private(set) var stats = ScanStats()
    private(set) var scanning = false
    private(set) var scannedAt: Date?
    private(set) var includesProtected = false

    @ObservationIgnored private var items: [String: Item] = [:]
    /// 随所在文件夹一起清理的产物，不单独列出，也不单独计数。
    @ObservationIgnored private var covered: Set<String> = []
    @ObservationIgnored private var result: ScanResult?
    /// 可清理的默认选中，这里记下用户取消的；需确认的默认不选，这里记下用户勾上的。
    private var excluded: Set<String> = []
    private var included: Set<String> = []
    @ObservationIgnored private let store: ScanStore
    @ObservationIgnored private var scanner: CleanCore.Scanner?
    @ObservationIgnored private let inbox = Inbox()

    init(store: ScanStore) { self.store = store }

    /// 有上次的结果就先显示；隔得不久就不重扫。
    func start() {
        if let saved = store.load() {
            includesProtected = saved.includesProtected
            show(saved.result, date: saved.date)
            if -saved.date.timeIntervalSinceNow < Self.refreshInterval { return }
        }
        rescan()
    }

    func rescan(includingProtected: Bool? = nil) {
        guard !scanning else { return }
        if let includingProtected { includesProtected = includingProtected }
        scanning = true
        stats = ScanStats()
        // 已有结果时，新结果攒齐再一次换上，列表不会在眼前乱跳。
        let streaming = result == nil
        var options = ScanOptions()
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
        items = Dictionary(result.items.map { ($0.path, $0) }, uniquingKeysWith: { $1 })
        let paths = Set(items.keys)
        excluded.formIntersection(paths)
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
        updateSelected()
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
