import CoreServices
import Darwin
import Foundation
import Synchronization

public typealias LastUsedDateLookup = @Sendable (_ appPath: String) -> Date?

/// Guidance for apps managed by Creative Cloud or accompanied by an official vendor uninstaller.
public struct OfficialUninstallerAdvice: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Equatable, Sendable {
        case adobeCreativeCloud
        case bundledUninstaller
    }

    public var kind: Kind
    public var uninstallerPath: String?
    public var managerName: String?

    public init(kind: Kind, uninstallerPath: String? = nil, managerName: String? = nil) {
        self.kind = kind
        self.uninstallerPath = uninstallerPath
        self.managerName = managerName
    }
}

/// Group of 2+ installed versions of the same product family, ranked strictly by `lastUsed` first.
public struct AppVersionFamily: Equatable, Identifiable, Sendable {
    public var id: String
    public var displayName: String
    public var apps: [InstalledApp]

    public var mostRecentlyUsedPath: String? {
        guard let first = apps.first, first.lastUsed != nil else { return nil }
        return first.path
    }

    public var hasActiveUsageLeader: Bool {
        mostRecentlyUsedPath != nil
    }

    public var totalBytes: Int64 {
        apps.reduce(0) { $0 + $1.size }
    }

    public init(id: String, displayName: String, apps: [InstalledApp]) {
        self.id = id
        self.displayName = displayName
        self.apps = apps
    }
}

/// An installed app with everything in the user’s Library that belongs to it.
public struct InstalledApp: Codable, Equatable, Identifiable, Sendable {
    public var path: String
    public var name: String
    public var bundleID: String
    public var version: String?
    /// Last opened date read from Spotlight `kMDItemLastUsedDate` (nil when unavailable).
    public var lastUsed: Date? = nil
    /// Official uninstaller / Creative Cloud guidance when detected for this app.
    public var officialUninstaller: OfficialUninstallerAdvice? = nil
    /// The app itself. No verdict, so it can’t be selected.
    public var body: Item
    /// Caches and logs. Only the ones System Junk also allows carry a verdict.
    public var caches: [Item]
    /// Settings, databases, and downloads. View only.
    public var data: [Item]
    /// Paths another installed app uses too. Listed, but left out of the total.
    public var shared: Set<String>
    /// Paths matched by name alone, which need a person to confirm.
    public var guessed: Set<String>
    /// Background services and helpers installed for the whole Mac. Never touched.
    public var systemParts: [String]
    /// Owned by another user, usually root, so moving it takes an administrator.
    public var needsAdmin: Bool

    public init(
        path: String,
        name: String,
        bundleID: String,
        version: String? = nil,
        lastUsed: Date? = nil,
        officialUninstaller: OfficialUninstallerAdvice? = nil,
        body: Item,
        caches: [Item] = [],
        data: [Item] = [],
        shared: Set<String> = [],
        guessed: Set<String> = [],
        systemParts: [String] = [],
        needsAdmin: Bool = false
    ) {
        self.path = path
        self.name = name
        self.bundleID = bundleID
        self.version = version
        self.lastUsed = lastUsed
        self.officialUninstaller = officialUninstaller
        self.body = body
        self.caches = caches
        self.data = data
        self.shared = shared
        self.guessed = guessed
        self.systemParts = systemParts
        self.needsAdmin = needsAdmin
    }

    public var id: String { path }
    public var cacheSize: Int64 { own(caches) }
    public var dataSize: Int64 { own(data) }
    public var size: Int64 { body.size + cacheSize + dataSize }
    /// Part of this app couldn’t be read, so the real total is larger.
    public var incomplete: Bool { (caches + data).contains { $0.reasons == [.notCounted] } }
    public var imMediaKind: IMMediaAppKind? { SpaceAdvisorScanner.imMediaKind(forBundleID: bundleID) }
    public var showsIMMediaGuidance: Bool {
        imMediaKind != nil && (dataSize >= 500_000_000 || incomplete)
    }

    /// Apple’s own apps and modaClean itself are never offered for removal.
    public var canUninstall: Bool { !needsAdmin && !Cleaner.isProtectedApp(bundleID) }

    /// What uninstalling could move: the app first, then everything that is only its own and readable.
    public var uninstallItems: [Item] {
        [removable(body, .app)] + (caches + data)
            .filter { !shared.contains($0.path) && $0.reasons != [.notCounted] }
            .map { removable($0, .appData) }
    }

    private func removable(_ item: Item, _ kind: Kind) -> Item {
        var item = item
        item.kind = kind
        item.label = kind == .app ? name : item.label
        item.bundleID = bundleID
        item.verdict = .review
        item.reasons = []
        return item
    }

    private func own(_ items: [Item]) -> Int64 { items.reduce(0) { shared.contains($1.path) ? $0 : $0 + $1.size } }
}

public struct AppsResult: Codable, Sendable {
    /// Largest first.
    public var apps: [InstalledApp]
    /// Library folders no installed app could be matched to.
    public var unclaimed: [Item]
    public var stats: ScanStats
    public var fullDiskAccess: Bool

    public init(apps: [InstalledApp], unclaimed: [Item] = [], stats: ScanStats = ScanStats(), fullDiskAccess: Bool = true) {
        self.apps = apps
        self.unclaimed = unclaimed
        self.stats = stats
        self.fullDiskAccess = fullDiskAccess
    }

    /// Multi-version product families (2+ installed copies), with each family ranked strictly by `lastUsed` first.
    public var multiVersionFamilies: [AppVersionFamily] {
        AppsScanner.multiVersionFamilies(in: apps)
    }

    public mutating func remove(_ paths: Set<String>) {
        for index in apps.indices {
            apps[index].caches.removeAll { paths.contains($0.path) }
            apps[index].data.removeAll { paths.contains($0.path) }
        }
        apps.removeAll { paths.contains($0.path) }
        apps.sort { ($0.size, $1.path) > ($1.size, $0.path) }
        unclaimed.removeAll { paths.contains($0.path) }
    }
}

/// Finds installed apps and adds up what each one keeps in the user’s Library. Strictly read-only.
public final class AppsScanner: @unchecked Sendable {
    /// Smaller leftovers aren’t worth a row of their own.
    static let unclaimedFloor: Int64 = 10_000_000
    /// Unmatched entries here are listed. In the others they are tiny and mostly belong to macOS.
    private static let listed: Set<String> = ["Application Support", "Caches"]
    static let places = [
        "Application Support", "Caches", "Logs", "Containers", "Group Containers", "Preferences",
        "HTTPStorages", "WebKit", "Saved Application State", "Application Scripts", "LaunchAgents",
    ]
    /// Without Full Disk Access, looking inside these makes macOS ask for each app.
    static let guarded: Set<String> = ["Containers", "Group Containers"]
    /// Large folders outside the usual places.
    private static let extras: [(id: String, path: String)] = [
        ("com.apple.dt.xcode", "Developer/Xcode"),
        ("com.apple.dt.xcode", "Developer/CoreSimulator"),
    ]

    private struct Entry {
        var path: String
        var owners: [Int]
        var certain = true
        var cache: Bool
        var readable = true
        var item: Item?
    }

    private let options: ScanOptions
    private let fullDiskAccess: Bool
    private let lastUsedLookup: LastUsedDateLookup
    private let onEvent: @Sendable (ScanEvent) -> Void
    private let junk: MacJunkScanner
    private let cancelled = Atomic(false)
    private let lock = NSLock()
    private var stats = ScanStats()
    private let started = DispatchTime.now()

    public init(
        options: ScanOptions = ScanOptions(),
        support: URL = Cleaner.defaultSupport,
        fullDiskAccess: Bool? = nil,
        lastUsedLookup: @escaping LastUsedDateLookup = { AppsScanner.spotlightLastUsedDate(atPath: $0) },
        onEvent: @escaping @Sendable (ScanEvent) -> Void = { _ in }
    ) {
        self.options = options
        self.fullDiskAccess = fullDiskAccess ?? SpaceScanner.hasFullDiskAccess(home: options.home)
        self.lastUsedLookup = lastUsedLookup
        self.onEvent = onEvent
        junk = MacJunkScanner(options: options, support: support)
    }

    public func cancel() {
        cancelled.store(true, ordering: .relaxed)
        junk.cancel()
    }

    private var isCancelled: Bool { cancelled.load(ordering: .relaxed) }

    /// Reads Spotlight `kMDItemLastUsedDate` safely, returning `nil` when unavailable or unindexed.
    public static func spotlightLastUsedDate(atPath path: String) -> Date? {
        let url = URL(fileURLWithPath: path) as CFURL
        guard let item = MDItemCreateWithURL(kCFAllocatorDefault, url),
              let value = MDItemCopyAttribute(item, kMDItemLastUsedDate) else { return nil }
        return value as? Date
    }

    /// Returns nil when cancelled.
    public func run() -> AppsResult? {
        setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_PROCESS, IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        var apps = Self.installed(options, lastUsedLookup: lastUsedLookup)
        let matcher = Self.matcher(apps)
        let library = Scanner.canonical(options.home) + "/Library"

        // System Junk’s own pass decides what may be cleaned. It runs alongside the measuring.
        let judged = Box<[Item]?>(nil), group = DispatchGroup()
        DispatchQueue.global(qos: .userInitiated).async(group: group) { [junk] in judged.value = junk.cachesAndLogs() }

        var entries = entries(in: library, matcher: matcher, apps: apps.map(\.app))
        let queue = OperationQueue(), results = Box<[Int: Item]>([:])
        queue.maxConcurrentOperationCount = options.threads
        queue.qualityOfService = .userInitiated
        for (index, app) in apps.enumerated() {
            queue.addOperation { [self] in
                let item = measure(app.app.path)
                lock.withLock { results.value[-1 - index] = item }
            }
        }
        for (index, entry) in entries.enumerated() where !entry.cache {
            queue.addOperation { [self] in
                let item = entry.readable ? measure(entry.path) : uncounted(entry.path)
                lock.withLock { results.value[index] = item }
            }
        }
        while group.wait(timeout: .now() + .milliseconds(100)) == .timedOut { onEvent(.progress(snapshot())) }
        guard !isCancelled, let cleanable = judged.value else { return nil }

        // Whatever System Junk leaves alone still takes up space, so measure it for display only.
        let judgedPaths = Set(cleanable.map(\.path))
        for (index, entry) in entries.enumerated() where entry.cache {
            // Skip what is already counted: the entry itself, its vendor folder, or something inside it.
            guard !judgedPaths.contains(entry.path), !judgedPaths.contains((entry.path as NSString).deletingLastPathComponent),
                  !judgedPaths.contains(where: { $0.hasPrefix(entry.path + "/") }) else { continue }
            queue.addOperation { [self] in
                let item = measure(entry.path)
                lock.withLock { results.value[index] = item }
            }
        }
        while queue.operationCount > 0 {
            onEvent(.progress(snapshot()))
            Thread.sleep(forTimeInterval: 0.05)
        }
        queue.waitUntilAllOperationsAreFinished()
        guard !isCancelled else { return nil }

        for index in entries.indices { entries[index].item = results.value[index] }
        for item in cleanable {
            let match = Self.entry(of: item.path, library: library).map { matcher.match($0.name) }
            var entry = Entry(path: item.path, owners: match?.owners ?? [], certain: match?.certain ?? false, cache: true)
            entry.item = item
            entries.append(entry)
        }

        var unclaimed: [Item] = []
        for index in apps.indices { if let body = results.value[-1 - index] { apps[index].app.body = body } }
        for entry in entries {
            guard let item = entry.item, item.size > 0 || item.reasons == [.notCounted] else { continue }
            if entry.owners.isEmpty {
                let place = entry.path.dropFirst(library.count + 1).split(separator: "/").first.map(String.init) ?? ""
                if Self.listed.contains(place), item.size >= Self.unclaimedFloor, !item.label.lowercased().hasPrefix("com.apple.") {
                    var plain = item
                    (plain.verdict, plain.reasons) = (nil, [])
                    unclaimed.append(plain)
                }
                continue
            }
            for owner in entry.owners {
                if entry.cache { apps[owner].app.caches.append(item) } else { apps[owner].app.data.append(item) }
                if entry.owners.count > 1 { apps[owner].app.shared.insert(entry.path) }
                if !entry.certain { apps[owner].app.guessed.insert(entry.path) }
            }
        }
        for (owner, path) in systemParts(matcher) { apps[owner].app.systemParts.append(path) }
        for index in apps.indices {
            apps[index].app.caches.sort { ($0.size, $1.path) > ($1.size, $0.path) }
            apps[index].app.data.sort { ($0.size, $1.path) > ($1.size, $0.path) }
        }
        return AppsResult(
            apps: apps.map(\.app).sorted { ($0.size, $1.path) > ($1.size, $0.path) },
            unclaimed: unclaimed.sorted { ($0.size, $1.path) > ($1.size, $0.path) },
            stats: snapshot(),
            fullDiskAccess: fullDiskAccess
        )
    }

    private func snapshot() -> ScanStats {
        lock.withLock {
            var copy = stats
            copy.seconds = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1e9
            return copy
        }
    }

    // MARK: - Finding apps

    /// Apps directly in the folder or one level down, like `/Applications/Setapp`. Symlinks such as Safari are skipped.
    static func installed(
        _ options: ScanOptions,
        lastUsedLookup: @escaping LastUsedDateLookup = { AppsScanner.spotlightLastUsedDate(atPath: $0) }
    ) -> [(app: InstalledApp, names: [String])] {
        let roots = (options.applicationFolders + [options.home + "/Applications"]).map(Scanner.canonical)
        let rootSet = Set(roots)
        var found: [(app: InstalledApp, names: [String])] = []
        for folder in roots {
            for name in names(in: folder) {
                let path = folder + "/" + name
                if name.lowercased().hasSuffix(".app") {
                    if let app = readBundle(path, lastUsedLookup: lastUsedLookup, applicationRoots: rootSet) { found.append(app) }
                } else {
                    for inner in names(in: path) where inner.lowercased().hasSuffix(".app") {
                        if let app = readBundle(path + "/" + inner, lastUsedLookup: lastUsedLookup, applicationRoots: rootSet) { found.append(app) }
                    }
                }
            }
        }
        return found
    }

    static func matcher(_ apps: [(app: InstalledApp, names: [String])]) -> AppMatcher {
        AppMatcher(apps.map { .init(bundleID: $0.app.bundleID, names: $0.names) })
    }

    static func readBundle(
        _ path: String,
        preferBundleDisplayName: Bool = false,
        lastUsedLookup: ((String) -> Date?)? = nil,
        applicationRoots: Set<String> = []
    ) -> (app: InstalledApp, names: [String])? {
        guard let id = Identity(path), id.isDirectory,
              let data = try? Data(contentsOf: URL(fileURLWithPath: path + "/Contents/Info.plist")),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let bundleID = info["CFBundleIdentifier"] as? String, !bundleID.isEmpty else { return nil }
        let file = String((path as NSString).lastPathComponent.dropLast(4))
        let bundleDisplay = (info["CFBundleDisplayName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let bundleName = (info["CFBundleName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        var shown: String
        if preferBundleDisplayName, let preferred = bundleDisplay ?? bundleName {
            shown = preferred
        } else {
            shown = FileManager.default.displayName(atPath: path)
            if shown.lowercased().hasSuffix(".app") { shown.removeLast(4) }
        }
        let displayName = shown.isEmpty ? file : shown
        let names = [file, info["CFBundleName"], info["CFBundleDisplayName"], info["CFBundleExecutable"]].compactMap { $0 as? String }
        let lastUsed = lastUsedLookup?(path)
        let uninstaller = detectOfficialUninstaller(
            forAppAt: path,
            bundleID: bundleID,
            displayName: displayName,
            applicationRoots: applicationRoots
        )
        let app = InstalledApp(
            path: path,
            name: displayName,
            bundleID: bundleID,
            version: info["CFBundleShortVersionString"] as? String,
            lastUsed: lastUsed,
            officialUninstaller: uninstaller,
            body: Item(id: 0, path: path, kind: .folderItem, label: file),
            needsAdmin: id.owner != getuid()
        )
        return (app, names)
    }

    // MARK: - Multi-Version Family Grouping & Official Uninstaller Guidance

    /// Normalizes a product name by stripping trailing year (`20xx`) or version suffixes without merging distinct products.
    public static func normalizedProductFamily(name: String) -> (displayName: String, key: String) {
        var cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.lowercased().hasSuffix(".app") {
            cleaned.removeLast(4)
        }
        cleaned = cleaned.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return ("", "") }

        let patterns: [(regex: String, isYear: Bool)] = [
            ("(?i)(?:\\s+|[-_.])v?\\d+(?:\\.\\d+){1,3}$", false),
            ("(?:\\s+|[-_.])20\\d{2}$", true),
            ("(?i)(?:\\s+|[-_.])v\\d+$", false),
            ("\\s+\\d{1,2}$", false),
        ]

        var strippedYear = false
        for _ in 0..<2 {
            var changed = false
            for (pattern, isYear) in patterns {
                guard let regex = try? NSRegularExpression(pattern: pattern),
                      let match = regex.firstMatch(in: cleaned, range: NSRange(cleaned.startIndex..., in: cleaned)),
                      let range = Range(match.range, in: cleaned) else { continue }
                let candidate = cleaned[..<range.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
                if candidate.contains(where: { $0.isLetter }) {
                    cleaned = candidate
                    if isYear { strippedYear = true }
                    changed = true
                    break
                }
            }
            if !changed { break }
        }

        if strippedYear, let ccRegex = try? NSRegularExpression(pattern: "(?i)\\s+CC$"),
           let match = ccRegex.firstMatch(in: cleaned, range: NSRange(cleaned.startIndex..., in: cleaned)),
           let range = Range(match.range, in: cleaned) {
            let candidate = cleaned[..<range.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            if candidate.contains(where: { $0.isLetter }) {
                cleaned = candidate
            }
        }

        let display = cleaned.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let key = display.lowercased()
        return (display, key)
    }

    public static func vendorPrefix(forBundleID bundleID: String) -> String {
        let parts = bundleID.lowercased().split(separator: ".")
        if parts.count >= 2 {
            return parts.prefix(2).joined(separator: ".")
        }
        return bundleID.lowercased()
    }

    /// Groups families with 2+ installed versions of the same product, ranking copies strictly by `lastUsed` first.
    public static func multiVersionFamilies(in apps: [InstalledApp]) -> [AppVersionFamily] {
        var buckets: [String: (displayName: String, members: [InstalledApp])] = [:]
        for app in apps where !isUninstallerName(app.name) && !isUninstallerName((app.path as NSString).lastPathComponent) {
            let family = normalizedProductFamily(name: app.name)
            guard !family.key.isEmpty else { continue }
            let id = "\(vendorPrefix(forBundleID: app.bundleID))|\(family.key)"
            if buckets[id] == nil {
                buckets[id] = (displayName: family.displayName, members: [app])
            } else {
                buckets[id]?.members.append(app)
            }
        }

        return buckets.compactMap { id, entry -> AppVersionFamily? in
            guard entry.members.count >= 2 else { return nil }
            let sorted = entry.members.sorted { lhs, rhs in
                switch (lhs.lastUsed, rhs.lastUsed) {
                case let (l?, r?) where l != r:
                    return l > r
                case (.some, .none):
                    return true
                case (.none, .some):
                    return false
                default:
                    let lm = lhs.body.modified ?? .distantPast
                    let rm = rhs.body.modified ?? .distantPast
                    if lm != rm { return lm > rm }
                    if lhs.size != rhs.size { return lhs.size > rhs.size }
                    return lhs.path < rhs.path
                }
            }
            let displayName = normalizedProductFamily(name: sorted[0].name).displayName
            return AppVersionFamily(
                id: id,
                displayName: displayName.isEmpty ? entry.displayName : displayName,
                apps: sorted
            )
        }
        .sorted { ($0.totalBytes, $1.displayName) > ($1.totalBytes, $0.displayName) }
    }

    private static let sharedAppContainers: Set<String> = ["utilities", "setapp"]

    /// Detects Adobe Creative Cloud managed apps or official sibling `Uninstall*.app` / `Uninstaller.app` helpers.
    public static func detectOfficialUninstaller(
        forAppAt appPath: String,
        bundleID: String,
        displayName: String,
        applicationRoots: Set<String>
    ) -> OfficialUninstallerAdvice? {
        let appLeaf = (appPath as NSString).lastPathComponent
        let appFileBase = appLeaf.lowercased().hasSuffix(".app") ? String(appLeaf.dropLast(4)) : appLeaf
        guard !isUninstallerName(appFileBase), !isUninstallerName(displayName) else { return nil }

        let parentDir = (appPath as NSString).deletingLastPathComponent
        let parentName = (parentDir as NSString).lastPathComponent
        let inRootFolder = applicationRoots.contains(parentDir)
        let isSharedContainer = inRootFolder || sharedAppContainers.contains(parentName.lowercased())
        let normalizedAppBase = compactToken(appFileBase)
        let normalizedFamilyBase = compactToken(normalizedProductFamily(name: displayName).key)

        var siblingPath: String?
        var siblingDisplayName: String?
        if let entries = try? FileManager.default.contentsOfDirectory(atPath: parentDir) {
            for entry in entries.sorted() {
                let candidatePath = parentDir + "/" + entry
                guard candidatePath != appPath else { continue }
                let lower = entry.lowercased()
                let isUninstallerEntry = isUninstallerName(lower)
                    && (lower.hasSuffix(".app") || lower == "uninstall \(appFileBase.lowercased())")
                guard isUninstallerEntry else { continue }

                let entryBase = lower.hasSuffix(".app") ? String(entry.dropLast(4)) : entry
                let stripped = compactToken(
                    entryBase
                        .replacingOccurrences(of: "uninstaller", with: "", options: .caseInsensitive)
                        .replacingOccurrences(of: "uninstall", with: "", options: .caseInsensitive)
                )
                if stripped.isEmpty {
                    guard !isSharedContainer else { continue }
                } else {
                    guard (normalizedAppBase.count >= 3 && stripped.contains(normalizedAppBase))
                        || (normalizedFamilyBase.count >= 3 && stripped.contains(normalizedFamilyBase)) else {
                        continue
                    }
                }

                siblingPath = candidatePath
                siblingDisplayName = entry.lowercased().hasSuffix(".app") ? String(entry.dropLast(4)) : entry
                break
            }
        }

        let isAdobeManaged = bundleID.lowercased().hasPrefix("com.adobe.")
            || parentName.lowercased().hasPrefix("adobe ")
            || appFileBase.lowercased().hasPrefix("adobe ")
        if isAdobeManaged {
            return OfficialUninstallerAdvice(
                kind: .adobeCreativeCloud,
                uninstallerPath: siblingPath,
                managerName: "Adobe Creative Cloud"
            )
        }
        if let siblingPath {
            return OfficialUninstallerAdvice(
                kind: .bundledUninstaller,
                uninstallerPath: siblingPath,
                managerName: siblingDisplayName
            )
        }
        return nil
    }

    private static func isUninstallerName(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower.hasPrefix("uninstall") || lower.contains("uninstaller")
    }

    private static func compactToken(_ raw: String) -> String {
        raw.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    /// Real folder and file names, without following symlinks.
    static func names(in folder: String) -> [String] {
        var names: [String] = []
        _ = DirectoryReader().read(folder) { ptr, entry in
            let name = String(cString: ptr)
            if entry.kind != .other, name != ".", name != "..", name != ".DS_Store" { names.append(name) }
        }
        return names.sorted()
    }

    // MARK: - Matching Library entries

    private func entries(in library: String, matcher: AppMatcher, apps: [InstalledApp]) -> [Entry] {
        var entries: [Entry] = []
        for place in Self.places {
            let folder = library + "/" + place
            let cache = place == "Caches" || place == "Logs"
            let readable = fullDiskAccess || !Self.guarded.contains(place)
            for name in Self.names(in: folder) {
                if AppMatcher.vendors.contains(name), place == "Application Support" || cache {
                    for product in Self.names(in: folder + "/" + name) {
                        let match = matcher.match(name + "/" + product)
                        entries.append(Entry(path: "\(folder)/\(name)/\(product)", owners: match.owners, certain: match.certain, cache: cache))
                    }
                    continue
                }
                let (owners, certain) = matcher.match(name)
                // Only the big places are worth measuring when nobody owns the entry.
                guard !owners.isEmpty || Self.listed.contains(place) && !name.lowercased().hasPrefix("com.apple.") else { continue }
                entries.append(Entry(path: folder + "/" + name, owners: owners, certain: certain, cache: cache, readable: readable))
            }
        }
        for extra in Self.extras where Identity(library + "/" + extra.path)?.isDirectory == true {
            let owners = apps.indices.filter { apps[$0].bundleID.lowercased() == extra.id }
            if !owners.isEmpty { entries.append(Entry(path: library + "/" + extra.path, owners: owners, cache: false)) }
        }
        return entries
    }

    /// The Library entry `path` belongs to: `Library/Caches/<name>`, or `Library/Caches/<vendor>/<product>`.
    /// Nil outside the known places, and for a vendor folder itself, since that holds several products.
    static func entry(of path: String, library: String) -> (place: String, name: String)? {
        guard path.hasPrefix(library + "/") else { return nil }
        let parts = path.dropFirst(library.count + 1).split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 2, places.contains(parts[0]), !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else { return nil }
        guard AppMatcher.vendors.contains(parts[1]), ["Application Support", "Caches", "Logs"].contains(parts[0]) else { return (parts[0], parts[1]) }
        return parts.count >= 3 ? (parts[0], parts[1] + "/" + parts[2]) : nil
    }

    private func systemParts(_ matcher: AppMatcher) -> [(owner: Int, path: String)] {
        ["LaunchAgents", "LaunchDaemons", "PrivilegedHelperTools"].flatMap { place in
            Self.names(in: "/Library/" + place).flatMap { name in
                matcher.owners(of: name).map { ($0, "/Library/\(place)/\(name)") }
            }
        }
    }

    // MARK: - Measuring

    private func measure(_ path: String) -> Item? {
        guard !isCancelled, let id = Identity(path), !id.isSymlink else { return nil }
        var item = plain(path)
        item.inode = id.inode
        item.device = Int32(id.device)
        guard id.isDirectory else {
            item.size = DirectoryReader.allocatedSize(path) ?? 0
            item.files = 1
            item.modified = id.modified
            lock.withLock { stats.files += 1 }
            return item
        }
        let tree = MacJunkScanner.measureTree(path, rootDevice: id.device, reader: DirectoryReader()) { isCancelled }
        lock.withLock {
            stats.files += tree.files
            stats.directories += tree.directories
            stats.unreadable += tree.unreadable
        }
        if tree.files == 0, tree.unreadable > 0 { return uncounted(path) }
        item.size = tree.size
        item.freed = tree.freed
        item.files = tree.files
        item.modified = tree.newest > 0 ? Date(timeIntervalSince1970: TimeInterval(tree.newest)) : id.modified
        return item
    }

    private func plain(_ path: String) -> Item { Item(id: 0, path: path, kind: .folderItem, label: (path as NSString).lastPathComponent) }

    private func uncounted(_ path: String) -> Item {
        var item = plain(path)
        item.reasons = [.notCounted]
        return item
    }
}

/// Shared between the worker threads of one scan. Callers do the locking.
private final class Box<Value>: @unchecked Sendable {
    var value: Value
    init(_ value: Value) { self.value = value }
}
