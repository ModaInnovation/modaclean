import CleanCore
import Foundation

/// Keep each page's last completed scan in its own private, atomically replaced file.
struct ScanCache<Result: Codable & Sendable>: Sendable {
    let url: URL?

    struct Saved: Codable, Sendable {
        var date: Date
        var includesProtected: Bool = false
        var result: Result
    }

    func load() -> Saved? {
        guard let url, let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Saved.self, from: data)
    }

    func save(_ saved: Saved) {
        guard let url, let data = try? JSONEncoder().encode(saved) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard (try? data.write(to: url, options: .atomic)) != nil else { return }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    func persist(_ saved: Saved) async {
        await Task.detached(priority: .utility) { save(saved) }.value
    }

    /// After cleaning, a snapshot skipped because its scan scope changed is also stale.
    func invalidate() {
        if let url { unlink(url.path) }
    }
}

typealias ScanStore = ScanCache<ScanResult>
typealias MacScanStore = ScanCache<MacScanResult>

extension ScanCache where Result == ScanResult {
    static var standard: Self { Self(url: Cleaner.defaultSupport.appendingPathComponent("last-scan.json")) }
}

extension ScanCache where Result == MacScanResult {
    static var standard: Self { Self(url: Cleaner.defaultSupport.appendingPathComponent("last-scan-mac.json")) }

    var folders: ScanCache<SpaceResult> {
        ScanCache<SpaceResult>(url: url?.deletingLastPathComponent().appendingPathComponent("last-scan-folders.json"))
    }

    var apps: ScanCache<AppsResult> {
        ScanCache<AppsResult>(url: url?.deletingLastPathComponent().appendingPathComponent("last-scan-apps.json"))
    }
}

enum LargeSizeFilter: Int64, CaseIterable, Hashable {
    case mb50 = 50_000_000
    case mb100 = 100_000_000
    case mb500 = 500_000_000
    case gb1 = 1_000_000_000
}

enum LargeAgeFilter: Int, CaseIterable, Hashable {
    case any = 0
    case days30 = 30
    case days90 = 90
    case year1 = 365
}

enum LargeKindFilter: String, CaseIterable, Hashable {
    case all
    case video
    case diskImage
    case archive
    case audioImage
    case other

    func matches(_ category: FileCategory?) -> Bool {
        switch self {
        case .all: true
        case .video: category == .video
        case .diskImage: category == .diskImage
        case .archive: category == .archive
        case .audioImage: category == .audioImage
        case .other: (category ?? .other) == .other
        }
    }
}

enum LargeSort: String, CaseIterable, Hashable {
    case largest
    case oldest
    case name
}

enum DevItemFilter: String, CaseIterable, Hashable {
    case all
    case zombieWorktrees
}

enum DevItemSort: String, CaseIterable, Hashable {
    case largest
    case zombieFirst
}

enum CustomFilter: String, CaseIterable, Hashable {
    case all
    case devGit
    case large
}

enum CustomSort: String, CaseIterable, Hashable {
    case largest
    case name
    case newest
}

enum AppsFilter: String, CaseIterable, Hashable {
    case all
    case multiVersion
}

/// A grouped list section. Tiny items fold under a toggle row so large items stay visible.
struct Group: Identifiable, Equatable, Sendable {
    var kind: Kind
    var main: [Item]
    var small: [Item]
    var freed: Int64
    var id: Kind { kind }

    static func == (a: Group, b: Group) -> Bool {
        guard a.kind == b.kind, a.freed == b.freed, a.main.count == b.main.count, a.small.count == b.small.count else { return false }
        // A Trash entry or worktree zombie tag can update without changing its path or allocated size.
        if a.kind == .trashItem || a.kind == .worktree { return a.main == b.main && a.small == b.small }
        for index in a.main.indices where a.main[index].path != b.main[index].path { return false }
        return true
    }
}

/// A tile inside `SpaceMap`. Tiny items are rolled into a single "more" tile.
struct MapTile: Identifiable, Sendable {
    var id: String
    var verdict: Verdict
    var items: [Item]
    var bytes: Int64
    var customTitle: String? = nil

    var item: Item? { items.count == 1 ? items[0] : nil }
}

struct MapBlock: Identifiable, Sendable {
    var id: String
    var verdict: Verdict
    var tiles: [MapTile]
    var bytes: Int64
    var customTitle: String? = nil
    var customSymbol: String? = nil

    init(
        id: String,
        verdict: Verdict,
        items: [Item],
        limit: Int,
        customTitle: String? = nil,
        customSymbol: String? = nil,
        useTotalSize: Bool = false,
        tileTitle: ((Item) -> String)? = nil
    ) {
        let metric: (Item) -> Int64 = { useTotalSize ? $0.size : $0.freed }
        let ranked = Self.rankedTiles(items, limit: limit, metric: metric)
        var tiles = ranked.top.map {
            MapTile(id: $0.path, verdict: $0.verdict ?? verdict, items: [$0], bytes: metric($0), customTitle: tileTitle?($0))
        }
        if !ranked.rest.isEmpty {
            tiles.append(MapTile(id: "rest-" + id, verdict: verdict, items: ranked.rest, bytes: ranked.restBytes))
        }
        self.id = id
        self.verdict = verdict
        self.tiles = tiles.sorted { $0.bytes > $1.bytes }
        self.customTitle = customTitle
        self.customSymbol = customSymbol
        bytes = tiles.reduce(0) { $0 + $1.bytes }
    }

    /// Same order as a full sort, but only the visible head is fully ordered when the list is long.
    private static func rankedTiles(
        _ items: [Item],
        limit: Int,
        metric: (Item) -> Int64
    ) -> (top: [Item], rest: [Item], restBytes: Int64) {
        func better(_ left: Int, _ right: Int) -> Bool {
            let a = items[left], b = items[right]
            let am = metric(a), bm = metric(b)
            return am == bm ? a.path > b.path : am > bm
        }
        var candidates: [Int] = []
        candidates.reserveCapacity(items.count)
        for index in items.indices where metric(items[index]) > 0 { candidates.append(index) }
        let cut = candidates.count > limit + 1 ? limit : candidates.count
        if cut <= 0 {
            return ([], candidates.map { items[$0] }, candidates.reduce(0) { $0 + metric(items[$1]) })
        }
        if candidates.count <= cut {
            candidates.sort(by: better)
            return (candidates.map { items[$0] }, [], 0)
        }
        var top: [Int] = []
        var rest: [Item] = []
        var restBytes: Int64 = 0
        var worst = 0
        top.reserveCapacity(cut)
        rest.reserveCapacity(candidates.count - cut)
        for index in candidates {
            if top.count < cut {
                top.append(index)
                if top.count == cut {
                    worst = 0
                    for slot in 1..<cut where better(top[worst], top[slot]) { worst = slot }
                }
                continue
            }
            if better(index, top[worst]) {
                let displaced = top[worst]
                top[worst] = index
                rest.append(items[displaced])
                restBytes += metric(items[displaced])
                worst = 0
                for slot in 1..<cut where better(top[worst], top[slot]) { worst = slot }
            } else {
                rest.append(items[index])
                restBytes += metric(items[index])
            }
        }
        top.sort(by: better)
        return (top.map { items[$0] }, rest, restBytes)
    }
}

struct Disk: Equatable, Sendable {
    static let purgeableNoticeThreshold: Int64 = 5_000_000_000

    var total: Int64 = 0
    /// Immediately available capacity (`volumeAvailableCapacityKey`).
    var free: Int64 = 0
    /// Available capacity including system-purgeable space (`volumeAvailableCapacityForImportantUsageKey`).
    var importantFree: Int64? = nil

    var purgeableDelta: Int64 {
        guard let importantFree else { return 0 }
        return max(0, importantFree - free)
    }

    var showsPurgeableCaption: Bool {
        purgeableDelta > Self.purgeableNoticeThreshold
    }

    static func current(at url: URL = URL(fileURLWithPath: NSHomeDirectory())) -> Disk {
        let keys: Set<URLResourceKey> = [
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey,
        ]
        guard let values = try? url.resourceValues(forKeys: keys) else { return Disk() }
        return Disk(
            total: Int64(values.volumeTotalCapacity ?? 0),
            free: Int64(values.volumeAvailableCapacity ?? 0),
            importantFree: values.volumeAvailableCapacityForImportantUsage
        )
    }
}

enum Page: Hashable {
    case overview
    case verdict(Verdict)
    case macJunk
    case largeFiles
    case folders
    case apps
    case customFolder
    case history
    case general
    case updates
    case moreApps

    static func all(for mode: CleanMode) -> [Page] {
        switch mode {
        case .devAI:
            [.overview] + Verdict.allCases.map(Page.verdict) + [.customFolder, .history, .general, .updates, .moreApps]
        case .mac:
            [.overview, .macJunk, .largeFiles, .folders, .apps, .customFolder, .history, .general, .updates, .moreApps]
        }
    }

    static let all: [Page] = all(for: .devAI)

    static func adjacent(to page: Page, delta: Int, mode: CleanMode = .devAI) -> Page {
        let pages = all(for: mode)
        guard let index = pages.firstIndex(of: page) else { return pages[0] }
        return pages[min(max(index + delta, 0), pages.count - 1)]
    }
}

struct Summary: Equatable, Sendable {
    var count = 0
    var freed: Int64 = 0
}

struct Report {
    var stopped = false
    var failed = 0
    var cancelled = 0
    var removed = 0
    var historyFailed = false
    var recoveredTrash = false
    var rescued: CleanRecord?
    var done: [CleanRecord] = []
    var partial: [CleanRecord] = []
    var skipped: [(item: Item, why: String)] = []
    var before = Disk()
    var after = Disk()

    var erased: Int64 { done.filter { $0.method == .erased || $0.method == .deletedFromTrash }.reduce(0) { $0 + $1.freed } }
    var deletedFromTrash: Int64 { done.filter { $0.method == .deletedFromTrash }.reduce(0) { $0 + $1.freed } }
    var trashed: Int64 { done.filter { $0.method == .trashed }.reduce(0) { $0 + $1.freed } }
}

/// Collects scanner events off the main thread so the UI can drain them in batches.
final class ScanInbox: @unchecked Sendable {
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
