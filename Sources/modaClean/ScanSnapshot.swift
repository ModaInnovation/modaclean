import CleanCore
import Foundation

/// Immutable Dev & AI view state produced off the main thread.
struct DevViewSnapshot: Sendable {
    var items: [String: Item]
    var covered: Set<String>
    var groups: [Group]
    var overview: [MapBlock]
    var map: [MapBlock]
    var summaries: [Verdict: Summary]
    var sectionZombieCount: Int = 0
    var totalZombieCount: Int = 0
    var totalZombieFreed: Int64 = 0
}

/// Immutable Mac junk view state produced off the main thread.
struct MacJunkSnapshot: Sendable {
    var groups: [Group]
    var overview: [MapBlock]
    var junkSummary: Summary
    var largeSummary: Summary
}

/// Immutable Large & Old Files view state produced off the main thread.
struct LargeFilesSnapshot: Sendable {
    var files: [Item]
    var visiblePaths: Set<String>
    var summary: Summary
}

/// Immutable Custom Folder view state produced off the main thread.
struct CustomViewSnapshot: Sendable {
    var items: [Item]
    var map: [MapBlock]
}

/// Pure snapshot builders. Safe to run on a background actor; they never touch UI state.
enum ScanSnapshot {
    static let smallSize: Int64 = 20_000_000

    static func itemsByPath(_ items: [Item]) -> [String: Item] {
        var map: [String: Item] = [:]
        map.reserveCapacity(items.count)
        for item in items { map[item.path] = item }
        return map
    }

    static func reclaimableDev(_ list: [Item], result: ScanResult?) -> Int64 {
        reclaimableDev(list, result: result, simple: isSimpleReclaim(result))
    }

    static func isSimpleReclaim(_ result: ScanResult?) -> Bool {
        guard let result else { return true }
        return result.bundles.isEmpty && result.items.allSatisfy { $0.parent == nil }
    }

    static func reclaimableDev(_ list: [Item], result: ScanResult?, simple: Bool) -> Int64 {
        if simple { return list.reduce(0) { $0 + $1.freed } }
        guard let result else { return list.reduce(0) { $0 + $1.freed } }
        return result.reclaimable(Set(list.map(\.id)))
    }

    static func dev(
        items: [String: Item],
        result: ScanResult?,
        query: String,
        section: Verdict,
        filter: DevItemFilter = .all,
        sort: DevItemSort = .largest,
        smallSize: Int64 = smallSize,
        includeItems: Bool = true
    ) -> DevViewSnapshot {
        let simple = isSimpleReclaim(result)
        var byID: [Int: Item] = [:]
        byID.reserveCapacity(items.count)
        for item in items.values { byID[item.id] = item }

        var covered: Set<String> = []
        covered.reserveCapacity(items.count)
        var shown: [Item] = []
        shown.reserveCapacity(items.count)
        var byVerdict: [Verdict: [Item]] = [:]
        byVerdict.reserveCapacity(Verdict.allCases.count)
        var totalZombieCount = 0
        var totalZombieItems: [Item] = []
        for item in items.values {
            if let parent = item.parent, byID[parent]?.verdict == .safe {
                covered.insert(item.path)
                continue
            }
            guard let verdict = item.verdict else { continue }
            shown.append(item)
            byVerdict[verdict, default: []].append(item)
            if item.isZombieWorktree {
                totalZombieCount += 1
                totalZombieItems.append(item)
            }
        }

        var summaries: [Verdict: Summary] = [:]
        summaries.reserveCapacity(byVerdict.count)
        for (verdict, list) in byVerdict {
            summaries[verdict] = Summary(count: list.count, freed: reclaimableDev(list, result: result, simple: simple))
        }

        let text = query.trimmingCharacters(in: .whitespaces)
        let sectionItems = byVerdict[section] ?? []
        let sectionZombieCount = sectionItems.reduce(0) { $0 + ($1.isZombieWorktree ? 1 : 0) }
        let modeFiltered: [Item] = filter == .zombieWorktrees ? sectionItems.filter(\.isZombieWorktree) : sectionItems
        let filtered: [Item]
        if text.isEmpty {
            filtered = modeFiltered
        } else {
            filtered = modeFiltered.filter {
                $0.path.localizedCaseInsensitiveContains(text)
                    || $0.label.localizedCaseInsensitiveContains(text)
                    || Wording.title($0).localizedCaseInsensitiveContains(text)
                    || ($0.zombieWorktree.map { Wording.zombieBadge(compact: false).localizedCaseInsensitiveContains(text) || Wording.zombieShortReason($0).localizedCaseInsensitiveContains(text) } ?? false)
            }
        }

        var byKind: [Kind: [Item]] = [:]
        byKind.reserveCapacity(8)
        for item in filtered { byKind[item.kind, default: []].append(item) }
        let groups = byKind.map { kind, list in
            let order = list.indices.sorted { left, right in
                let a = list[left], b = list[right]
                if sort == .zombieFirst, a.isZombieWorktree != b.isZombieWorktree {
                    return a.isZombieWorktree
                }
                let am = a.isReadOnlyAdvisory ? a.size : a.freed
                let bm = b.isReadOnlyAdvisory ? b.size : b.freed
                return am == bm ? a.path > b.path : am > bm
            }
            let hasZombie = list.contains(where: \.isZombieWorktree)
            let small = order.firstIndex {
                let item = list[$0]
                return (item.isReadOnlyAdvisory ? item.size : item.freed) < smallSize
            } ?? order.count
            let unfold = !text.isEmpty || filter == .zombieWorktrees || (sort == .zombieFirst && hasZombie)
            let cut = order.count - max(small, 3) < 3 || unfold ? order.count : max(small, 3)
            var main: [Item] = []
            var smallItems: [Item] = []
            main.reserveCapacity(cut)
            smallItems.reserveCapacity(order.count - cut)
            for index in order[..<cut] { main.append(list[index]) }
            for index in order[cut...] { smallItems.append(list[index]) }
            return Group(
                kind: kind,
                main: main,
                small: smallItems,
                freed: reclaimableDev(list, result: result, simple: simple)
            )
        }.sorted { lhs, rhs in
            if sort == .zombieFirst {
                let lZombie = (lhs.main + lhs.small).contains(where: \.isZombieWorktree)
                let rZombie = (rhs.main + rhs.small).contains(where: \.isZombieWorktree)
                if lZombie != rZombie { return lZombie }
            }
            if lhs.freed != rhs.freed { return lhs.freed > rhs.freed }
            let lSize = (lhs.main + lhs.small).reduce(Int64(0)) { $0 + ($1.isReadOnlyAdvisory ? $1.size : $1.freed) }
            let rSize = (rhs.main + rhs.small).reduce(Int64(0)) { $0 + ($1.isReadOnlyAdvisory ? $1.size : $1.freed) }
            return lSize > rSize
        }

        let overview = Verdict.allCases.map { MapBlock(id: $0.rawValue, verdict: $0, items: byVerdict[$0] ?? [], limit: 64) }
            .filter { $0.bytes > 0 }
            .sorted { $0.bytes > $1.bytes }
        let map = [MapBlock(id: section.rawValue, verdict: section, items: filtered, limit: 64)].filter { $0.bytes > 0 }
        return DevViewSnapshot(
            items: includeItems ? items : [:],
            covered: covered,
            groups: groups,
            overview: overview,
            map: map,
            summaries: summaries,
            sectionZombieCount: sectionZombieCount,
            totalZombieCount: totalZombieCount,
            totalZombieFreed: reclaimableDev(totalZombieItems, result: result, simple: simple)
        )
    }

    static func macJunk(
        junkItems: [String: Item],
        largeItems: [Item],
        query: String,
        smallSize: Int64 = smallSize
    ) -> MacJunkSnapshot {
        let junkList = Array(junkItems.values)
        let junkSummary = Summary(count: junkList.count, freed: junkList.reduce(0) { $0 + $1.freed })
        let largeSummary = Summary(count: largeItems.count, freed: largeItems.reduce(0) { $0 + $1.size })
        let text = query.trimmingCharacters(in: .whitespaces)
        let filtered = junkList.filter {
            text.isEmpty
                || $0.path.localizedCaseInsensitiveContains(text)
                || $0.label.localizedCaseInsensitiveContains(text)
                || Wording.title($0).localizedCaseInsensitiveContains(text)
        }
        let grouped = Dictionary(grouping: filtered, by: \.kind)
        let kindOrder: [Kind] = [.agentJunk, .updaterResidual, .appCache, .browserCache, .appLog, .oldInstaller, .trashItem]
        let groups = kindOrder.compactMap { kind -> Group? in
            guard let unsorted = grouped[kind], !unsorted.isEmpty else { return nil }
            let list = unsorted.sorted {
                let a = $0.isReadOnlyAdvisory ? $0.size : $0.freed
                let b = $1.isReadOnlyAdvisory ? $1.size : $1.freed
                return (a, $1.path) > (b, $0.path)
            }
            let small = list.firstIndex { ($0.isReadOnlyAdvisory ? $0.size : $0.freed) < smallSize } ?? list.count
            let cut = list.count - max(small, 5) < 3 || !text.isEmpty ? list.count : max(small, 5)
            return Group(kind: kind, main: Array(list[..<cut]), small: Array(list[cut...]), freed: list.reduce(0) { $0 + $1.freed })
        }
        let overview = [
            MapBlock(id: "mac-junk", verdict: .safe, items: junkList, limit: 64, customSymbol: "sparkles"),
            MapBlock(id: "mac-large", verdict: .review, items: largeItems, limit: 48, customSymbol: "doc.badge.clock", useTotalSize: true),
        ].filter { $0.bytes > 0 }.sorted { $0.bytes > $1.bytes }
        return MacJunkSnapshot(groups: groups, overview: overview, junkSummary: junkSummary, largeSummary: largeSummary)
    }

    static func largeFiles(
        items: [Item],
        query: String,
        sizeFilter: LargeSizeFilter,
        ageFilter: LargeAgeFilter,
        kindFilter: LargeKindFilter,
        sort: LargeSort,
        now: Date = Date()
    ) -> LargeFilesSnapshot {
        let text = query.trimmingCharacters(in: .whitespaces)
        let minBytes = sizeFilter.rawValue
        let minAgeSeconds = TimeInterval(ageFilter.rawValue) * 86400
        var filtered = items.filter { item in
            guard item.size >= minBytes else { return false }
            if ageFilter != .any {
                let refDate = item.modified ?? item.accessed
                guard let refDate, now.timeIntervalSince(refDate) >= minAgeSeconds else { return false }
            }
            guard kindFilter.matches(item.fileKind) else { return false }
            if !text.isEmpty {
                let matchesPath = item.path.localizedCaseInsensitiveContains(text)
                let matchesLabel = item.label.localizedCaseInsensitiveContains(text)
                guard matchesPath || matchesLabel else { return false }
            }
            return true
        }
        switch sort {
        case .largest:
            filtered.sort { ($0.size, $1.path) > ($1.size, $0.path) }
        case .oldest:
            filtered.sort { ($0.modified ?? .distantFuture, $0.path) < ($1.modified ?? .distantFuture, $1.path) }
        case .name:
            filtered.sort { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
        }
        return LargeFilesSnapshot(
            files: filtered,
            visiblePaths: Set(filtered.map(\.path)),
            summary: Summary(count: filtered.count, freed: filtered.reduce(0) { $0 + $1.size })
        )
    }

    static func custom(
        result: CustomFolderScanResult?,
        roots: [String],
        currentPath: String?,
        query: String,
        filter: CustomFilter,
        sort: CustomSort
    ) -> CustomViewSnapshot {
        guard let result else { return CustomViewSnapshot(items: [], map: []) }
        let base: [Item]
        if let current = currentPath {
            base = result.childrenByDirectory[current] ?? []
        } else if roots.count == 1, let only = roots.first {
            base = result.childrenByDirectory[only] ?? result.items
        } else {
            base = result.items
        }

        let text = query.trimmingCharacters(in: .whitespaces)
        var filtered = base.filter { item in
            switch filter {
            case .all: true
            case .devGit: item.kind == .artifact || item.kind == .worktree || !item.repositories.isEmpty
            case .large: item.kind == .largeFile || item.size >= LargeSizeFilter.mb50.rawValue
            }
        }
        if !text.isEmpty {
            filtered = filtered.filter { $0.path.localizedCaseInsensitiveContains(text) || $0.label.localizedCaseInsensitiveContains(text) }
        }
        if filter == .devGit {
            let existing = Set(filtered.map(\.path))
            let nested = result.items.filter { item in
                guard !existing.contains(item.path) else { return false }
                let isSpecial = item.kind == .artifact || item.kind == .worktree || !item.repositories.isEmpty
                guard isSpecial else { return false }
                if !text.isEmpty && !item.path.localizedCaseInsensitiveContains(text) && !item.label.localizedCaseInsensitiveContains(text) {
                    return false
                }
                if let current = currentPath {
                    return item.path.hasPrefix(current + "/")
                }
                return true
            }
            filtered.append(contentsOf: nested)
        }

        switch sort {
        case .largest:
            filtered.sort { ($0.size, $1.path) > ($1.size, $0.path) }
        case .name:
            filtered.sort { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
        case .newest:
            filtered.sort { ($0.modified ?? .distantPast, $0.path) > ($1.modified ?? .distantPast, $1.path) }
        }

        let byVerdict = Dictionary(grouping: filtered, by: { $0.verdict ?? .review })
        let map = Verdict.allCases.map {
            MapBlock(id: "custom-" + $0.rawValue, verdict: $0, items: byVerdict[$0] ?? [], limit: 48, useTotalSize: true, tileTitle: Wording.customTitle)
        }.filter { $0.bytes > 0 }.sorted { $0.bytes > $1.bytes }
        return CustomViewSnapshot(items: filtered, map: map)
    }
}

/// Holds the live Dev item map and builds snapshots away from the main actor.
actor DevItemIndex {
    private var items: [String: Item] = [:]

    func replace(_ items: [String: Item]) {
        self.items = items
    }

    func merge(_ incoming: [Item]) {
        for item in incoming { items[item.path] = item }
    }

    func snapshot(result: ScanResult?, query: String, section: Verdict, filter: DevItemFilter = .all, sort: DevItemSort = .largest) -> DevViewSnapshot {
        ScanSnapshot.dev(items: items, result: result, query: query, section: section, filter: filter, sort: sort)
    }
}
