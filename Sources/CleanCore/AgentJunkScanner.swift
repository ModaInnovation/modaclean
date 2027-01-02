import Darwin
import Foundation
import Synchronization

/// Measured recursive inspection summary for controlled Agent and Updater directories.
struct AgentTreeInspection: Sendable {
    var size: Int64 = 0
    var freed: Int64 = 0
    var files: Int = 0
    var directories: Int = 0
    var maxModified: Date = .distantPast
    var unreadable: Int = 0
    var hasLocked: Bool = false
    var hasSymlinkEscape: Bool = false
    var containsDeniedExtension: Bool = false
    var containsProtectedLarkFile: Bool = false
}

/// Scans controlled AI / Coding Agent runtime junk (Orca/Antigravity & Codex) and
/// approved Application Support updater residuals (Lark dual-client & Docker installer).
///
/// Every candidate path is validated against `SafetyPolicy`'s controlled subpath whitelist,
/// symlink-ancestor + same-device checks, hard extension denylist, and recursive maximum `mtime`.
///
/// Explicit `.jsonl` boundary:
/// - `.db`, `.sqlite`, `.sqlite-wal`, and `.sqlite-shm` are ALWAYS forbidden everywhere.
/// - `.jsonl` is ALWAYS forbidden in all standard Agent/Updater paths.
/// - ONLY `~/.codex/archived_sessions` (opt-in `.review`, default unchecked, Trash-only,
///   recursive 48h `mtime` guard) is allowed to contain archived `.jsonl` session files.
public final class AgentJunkScanner: @unchecked Sendable {
    public static let defaultMinimumAge: TimeInterval = 48 * 3600
    public static let defaultOversizedLogBytes: Int64 = 50_000_000
    public static let defaultSQLiteAdvisoryBytes: Int64 = 500_000_000

    private let options: ScanOptions
    private let support: String
    private let now: Date
    private let minimumAge: TimeInterval
    private let oversizedLogBytes: Int64
    private let sqliteAdvisoryBytes: Int64
    private let onEvent: @Sendable (ScanEvent) -> Void
    private let cancelled = Atomic(false)
    private var nextID = 0
    private var stats = ScanStats()
    private let started = DispatchTime.now()

    public init(
        options: ScanOptions = ScanOptions(),
        support: URL = Cleaner.defaultSupport,
        now: Date = Date(),
        minimumAge: TimeInterval = AgentJunkScanner.defaultMinimumAge,
        oversizedLogBytes: Int64 = AgentJunkScanner.defaultOversizedLogBytes,
        sqliteAdvisoryBytes: Int64 = AgentJunkScanner.defaultSQLiteAdvisoryBytes,
        onEvent: @escaping @Sendable (ScanEvent) -> Void = { _ in }
    ) {
        self.options = options
        self.support = Scanner.canonicalFresh(support.path)
        self.now = now
        self.minimumAge = minimumAge
        self.oversizedLogBytes = oversizedLogBytes
        self.sqliteAdvisoryBytes = sqliteAdvisoryBytes
        self.onEvent = onEvent
    }

    public func cancel() {
        cancelled.store(true, ordering: .relaxed)
    }

    private var isCancelled: Bool { cancelled.load(ordering: .relaxed) }

    private func allocID() -> Int {
        defer { nextID += 1 }
        return nextID
    }

    public func run() -> ScanResult? {
        let activity = Activity.current(runningAppsOverride: options.runningAppsOverride)
        return run(activity: activity)
    }

    func run(activity: Activity) -> ScanResult? {
        setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_PROCESS, IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        let home = Scanner.canonicalFresh(options.home)
        guard let homeID = Identity(home), !homeID.isSymlink, homeID.isDirectory else {
            return ScanResult(items: [], bundles: [], stats: snapshot(), skippedFolders: [])
        }
        let reader = DirectoryReader()
        var items: [Item] = []
        var seen: Set<String> = []

        scanOrca(home: home, homeDevice: homeID.device, activity: activity, reader: reader, seen: &seen, into: &items)
        guard !isCancelled else { return nil }
        scanCodexPastYearLogs(home: home, homeDevice: homeID.device, activity: activity, reader: reader, seen: &seen, into: &items)
        guard !isCancelled else { return nil }
        scanCodexSparkleCache(home: home, homeDevice: homeID.device, activity: activity, reader: reader, seen: &seen, into: &items)
        guard !isCancelled else { return nil }
        scanCodexDaemonReleases(home: home, homeDevice: homeID.device, activity: activity, reader: reader, seen: &seen, into: &items)
        guard !isCancelled else { return nil }
        scanCodexArchivedSessions(home: home, homeDevice: homeID.device, activity: activity, reader: reader, seen: &seen, into: &items)
        guard !isCancelled else { return nil }
        scanCodexSQLiteAdvisories(home: home, homeDevice: homeID.device, reader: reader, seen: &seen, into: &items)
        guard !isCancelled else { return nil }

        let finalStats = snapshot()
        onEvent(.progress(finalStats))
        return ScanResult(items: items, bundles: [], stats: finalStats, skippedFolders: [])
    }

    /// Scans controlled updater residual targets under `~/Library/Application Support`:
    /// - `LarkShell/update/{update.noindex,update_downloading}`
    /// - `LarkInternational/update/{update.noindex,update_downloading}`
    /// - `com.docker.install/in_progress`
    ///
    /// Hard-protects `darwin-updater`, `update.task`, and the parent `update/` / `com.docker.install/` directories.
    static func scanUpdaterResiduals(
        home: String,
        support: String,
        now: Date = Date(),
        activity: Activity,
        reader: DirectoryReader,
        isCancelled: () -> Bool = { false },
        allocID: () -> Int,
        stats: inout ScanStats,
        onEvent: (ScanEvent) -> Void = { _ in }
    ) -> [Item] {
        let cleanHome = Scanner.canonicalFresh(home)
        let cleanSupport = Scanner.canonicalFresh(support)
        guard let homeID = Identity(cleanHome), !homeID.isSymlink, homeID.isDirectory else { return [] }
        let appSupport = cleanHome + "/Library/Application Support"

        let specs: [(relative: String, label: String, target: SafetyPolicy.ControlledSubpathTarget)] = [
            ("LarkShell/update/update.noindex", "Feishu / LarkShell Update Cache", .larkShellUpdateNoindex),
            ("LarkShell/update/update_downloading", "Feishu / LarkShell Downloading Update", .larkShellUpdateDownloading),
            ("LarkInternational/update/update.noindex", "Lark International Update Cache", .larkInternationalUpdateNoindex),
            ("LarkInternational/update/update_downloading", "Lark International Downloading Update", .larkInternationalUpdateDownloading),
            ("com.docker.install/in_progress", "Docker Installer Residual", .dockerInstallInProgress),
        ]

        var items: [Item] = []
        for spec in specs {
            if isCancelled() { return items }
            let path = appSupport + "/" + spec.relative
            guard case .success(let rule) = SafetyPolicy.validateControlledSubpath(
                path,
                home: cleanHome,
                support: cleanSupport,
                expectedTarget: spec.target,
                now: now
            ) else { continue }
            guard let id = Identity(path), !id.isSymlink, id.isDirectory, id.device == homeID.device, !id.isLocked else { continue }
            let inspected = inspectDirectory(
                path,
                rootDevice: id.device,
                reader: reader,
                allowArchivedJSONL: false,
                checkProtectedLarkNames: rule.target.isLarkShell || rule.target.isLarkInternational,
                isCancelled: isCancelled
            )
            stats.files += inspected.files
            stats.directories += inspected.directories
            stats.unreadable += inspected.unreadable
            guard !isCancelled() else { return items }
            guard inspected.size > 0,
                  inspected.unreadable == 0,
                  !inspected.hasLocked,
                  !inspected.hasSymlinkEscape,
                  !inspected.containsDeniedExtension,
                  !inspected.containsProtectedLarkFile else { continue }

            let activeOwner: String? = {
                if rule.target.isLarkShell { return activity.runningLark(shell: true, path: path) }
                if rule.target.isLarkInternational { return activity.runningLark(shell: false, path: path) }
                if rule.target.isDockerInstaller { return activity.runningDockerInstaller(path: path) }
                return activity.user(of: path)
            }()
            let age = now.timeIntervalSince(inspected.maxModified)
            let reasons: [Reason]
            let verdict: Verdict
            if let activeOwner {
                reasons = [.appRunning(activeOwner)]
                verdict = .inUse
            } else if age < rule.minimumAgeSeconds {
                let hours = max(1, Int(ceil(rule.minimumAgeSeconds / 3600)))
                reasons = [.recentlyModifiedUpdater(hours)]
                verdict = .inUse
            } else {
                reasons = [.updaterResidual]
                verdict = .safe
            }

            let item = Item(
                id: allocID(),
                path: path,
                kind: .updaterResidual,
                label: spec.label,
                freed: inspected.freed,
                size: inspected.size,
                files: inspected.files,
                inode: id.inode,
                device: Int32(id.device),
                modified: inspected.maxModified,
                verdict: verdict,
                reasons: reasons
            )
            items.append(item)
            onEvent(.item(item))
        }
        return items
    }

    // MARK: - Orca / Antigravity

    private func scanOrca(
        home: String,
        homeDevice: dev_t,
        activity: Activity,
        reader: DirectoryReader,
        seen: inout Set<String>,
        into items: inout [Item]
    ) {
        let sessionsRoot = home + "/Library/Application Support/orca/agy-sessions"
        guard isSafeDirChain(sessionsRoot, within: home, expectedDevice: homeDevice) else { return }

        for session in listDirectories(in: sessionsRoot, device: homeDevice, reader: reader) {
            if isCancelled { return }
            let brainRoot = sessionsRoot + "/" + session + "/brain"
            guard isSafeDir(brainRoot, device: homeDevice) else { continue }
            for conv in listDirectories(in: brainRoot, device: homeDevice, reader: reader) {
                if isCancelled { return }
                let convPath = brainRoot + "/" + conv
                let shortID = String(conv.prefix(8))

                // 1. brain/<conv>/scratch/
                let scratchPath = convPath + "/scratch"
                if let item = buildDirectoryItem(
                    path: scratchPath,
                    label: "Orca Scratch (\(shortID))",
                    target: .orcaScratch,
                    home: home,
                    homeDevice: homeDevice,
                    activity: activity,
                    reader: reader,
                    agent: .orca,
                    safeReason: .agentScratch
                ), seen.insert(item.path).inserted {
                    items.append(item)
                    onEvent(.item(item))
                }

                // 2. Oversized task logs: .system_generated/tasks/*.log and direct tasks/*.log
                for tasksDir in [convPath + "/.system_generated/tasks", convPath + "/tasks"] {
                    if isCancelled { return }
                    guard isSafeDir(tasksDir, device: homeDevice) else { continue }
                    for fileName in listRegularFiles(in: tasksDir, device: homeDevice, reader: reader) {
                        if isCancelled { return }
                        let lower = fileName.lowercased()
                        guard lower.hasSuffix(".log"), !fileName.hasPrefix(".") else { continue }
                        let filePath = tasksDir + "/" + fileName
                        if let item = buildOversizedLogItem(
                            path: filePath,
                            label: "Orca Task Log (\(fileName))",
                            target: .orcaTaskLog,
                            home: home,
                            homeDevice: homeDevice,
                            activity: activity
                        ), seen.insert(item.path).inserted {
                            items.append(item)
                            onEvent(.item(item))
                        }
                    }
                }

                // 3. Oversized step outputs: .system_generated/steps/*/output.txt and direct steps/*/output.txt
                for stepsDir in [convPath + "/.system_generated/steps", convPath + "/steps"] {
                    if isCancelled { return }
                    guard isSafeDir(stepsDir, device: homeDevice) else { continue }
                    for stepName in listDirectories(in: stepsDir, device: homeDevice, reader: reader) {
                        if isCancelled { return }
                        guard !stepName.hasPrefix(".") else { continue }
                        let outputPath = stepsDir + "/" + stepName + "/output.txt"
                        if let item = buildOversizedLogItem(
                            path: outputPath,
                            label: "Orca Step Output (\(stepName))",
                            target: .orcaStepOutput,
                            home: home,
                            homeDevice: homeDevice,
                            activity: activity
                        ), seen.insert(item.path).inserted {
                            items.append(item)
                            onEvent(.item(item))
                        }
                    }
                }
            }
        }
    }

    // MARK: - Codex

    private func scanCodexPastYearLogs(
        home: String,
        homeDevice: dev_t,
        activity: Activity,
        reader: DirectoryReader,
        seen: inout Set<String>,
        into items: inout [Item]
    ) {
        let logsRoot = home + "/Library/Logs/com.openai.codex"
        guard isSafeDirChain(logsRoot, within: home, expectedDevice: homeDevice) else { return }

        for name in listDirectories(in: logsRoot, device: homeDevice, reader: reader) {
            if isCancelled { return }
            guard SafetyPolicy.isPastYearDirectory(name, now: now) else { continue }
            let path = logsRoot + "/" + name
            // Past-year logs remain cleanable even while Codex is running; only open FDs/CWD or recent writes (<48h) block them.
            if let item = buildDirectoryItem(
                path: path,
                label: "Codex Logs (\(name))",
                target: .codexPastYearLog,
                home: home,
                homeDevice: homeDevice,
                activity: activity,
                reader: reader,
                agent: .codex,
                safeReason: .codexPastYearLog
            ), seen.insert(item.path).inserted {
                items.append(item)
                onEvent(.item(item))
            }
        }
    }

    private func scanCodexSparkleCache(
        home: String,
        homeDevice: dev_t,
        activity: Activity,
        reader: DirectoryReader,
        seen: inout Set<String>,
        into items: inout [Item]
    ) {
        let sparklePath = home + "/Library/Caches/com.openai.codex/org.sparkle-project.Sparkle"
        if let item = buildDirectoryItem(
            path: sparklePath,
            label: "Codex Sparkle Updater Cache",
            target: .codexSparkleCache,
            home: home,
            homeDevice: homeDevice,
            activity: activity,
            reader: reader,
            agent: .codex,
            safeReason: .agentUpdaterCache
        ), seen.insert(item.path).inserted {
            items.append(item)
            onEvent(.item(item))
        }
    }

    private func scanCodexDaemonReleases(
        home: String,
        homeDevice: dev_t,
        activity: Activity,
        reader: DirectoryReader,
        seen: inout Set<String>,
        into items: inout [Item]
    ) {
        let releasesRoot = home + "/.codex/packages/app-server-daemon/releases"
        guard isSafeDirChain(releasesRoot, within: home, expectedDevice: homeDevice) else { return }

        let names = listDirectories(in: releasesRoot, device: homeDevice, reader: reader)
        guard names.count > 1 else { return }

        var candidates: [(name: String, path: String, id: Identity, inspection: AgentTreeInspection)] = []
        for name in names {
            if isCancelled { return }
            let path = releasesRoot + "/" + name
            guard let id = Identity(path), !id.isSymlink, id.isDirectory, id.device == homeDevice else { continue }
            let inspected = Self.inspectDirectory(path, rootDevice: homeDevice, reader: reader, allowArchivedJSONL: false) { isCancelled }
            stats.files += inspected.files
            stats.directories += inspected.directories
            stats.unreadable += inspected.unreadable
            candidates.append((name, path, id, inspected))
        }
        guard candidates.count > 1 else { return }

        let ordered = Self.sortReleasesNewestFirst(candidates.map { ($0.name, $0.inspection.maxModified) })
        let byName = Dictionary(uniqueKeysWithValues: candidates.map { ($0.name, $0) })

        // Always keep the latest 1 release (index 0).
        for entry in ordered.dropFirst() {
            if isCancelled { return }
            guard let candidate = byName[entry.name] else { continue }
            guard case .success = SafetyPolicy.validateControlledSubpath(
                candidate.path,
                home: home,
                support: support,
                expectedTarget: .codexDaemonRelease,
                now: now
            ) else { continue }
            let inspected = candidate.inspection
            guard inspected.size > 0,
                  inspected.unreadable == 0,
                  !inspected.hasLocked,
                  !inspected.hasSymlinkEscape,
                  !inspected.containsDeniedExtension else { continue }

            let age = now.timeIntervalSince(inspected.maxModified)
            let verdict: Verdict
            let reasons: [Reason]
            if let proc = activity.user(of: candidate.path) {
                verdict = .inUse
                reasons = [.usedBy(proc)]
            } else if age < minimumAge {
                verdict = .inUse
                reasons = [.recentlyModifiedAgent(max(1, Int(ceil(minimumAge / 3600))))]
            } else {
                verdict = .safe
                reasons = [.codexOldDaemonRelease]
            }

            let item = Item(
                id: allocID(),
                path: candidate.path,
                kind: .agentJunk,
                label: "Codex Daemon (\(candidate.name))",
                freed: inspected.freed,
                size: inspected.size,
                files: inspected.files,
                inode: candidate.id.inode,
                device: Int32(candidate.id.device),
                modified: inspected.maxModified,
                agent: .codex,
                verdict: verdict,
                reasons: reasons
            )
            if seen.insert(item.path).inserted {
                items.append(item)
                onEvent(.item(item))
            }
        }
    }

    private func scanCodexArchivedSessions(
        home: String,
        homeDevice: dev_t,
        activity: Activity,
        reader: DirectoryReader,
        seen: inout Set<String>,
        into items: inout [Item]
    ) {
        let archivedPath = home + "/.codex/archived_sessions"
        guard case .success(let rule) = SafetyPolicy.validateControlledSubpath(
            archivedPath,
            home: home,
            support: support,
            expectedTarget: .codexArchivedSessions,
            now: now
        ) else { return }
        guard let id = Identity(archivedPath), !id.isSymlink, id.isDirectory, id.device == homeDevice, !id.isLocked else { return }
        // Sole opt-in exception allowing `.jsonl`; `.db`/`.sqlite*` remain 100% forbidden.
        let inspected = Self.inspectDirectory(
            archivedPath,
            rootDevice: id.device,
            reader: reader,
            allowArchivedJSONL: true
        ) { isCancelled }
        stats.files += inspected.files
        stats.directories += inspected.directories
        stats.unreadable += inspected.unreadable
        guard !isCancelled,
              inspected.size > 0,
              inspected.unreadable == 0,
              !inspected.hasLocked,
              !inspected.hasSymlinkEscape,
              !inspected.containsDeniedExtension else { return }

        let minAge = max(minimumAge, rule.minimumAgeSeconds)
        let age = now.timeIntervalSince(inspected.maxModified)
        let verdict: Verdict
        let reasons: [Reason]
        if let proc = activity.user(of: archivedPath) {
            verdict = .inUse
            reasons = [.usedBy(proc)]
        } else if age < minAge {
            verdict = .inUse
            reasons = [.recentlyModifiedAgent(max(1, Int(ceil(minAge / 3600))))]
        } else {
            // Default unchecked, manual opt-in, Trash-only.
            verdict = .review
            reasons = [.codexArchivedSessions]
        }

        let item = Item(
            id: allocID(),
            path: archivedPath,
            kind: .agentJunk,
            label: "Codex Archived Sessions",
            freed: inspected.freed,
            size: inspected.size,
            files: inspected.files,
            inode: id.inode,
            device: Int32(id.device),
            modified: inspected.maxModified,
            agent: .codex,
            verdict: verdict,
            reasons: reasons
        )
        if seen.insert(item.path).inserted {
            items.append(item)
            onEvent(.item(item))
        }
    }

    private func scanCodexSQLiteAdvisories(
        home: String,
        homeDevice: dev_t,
        reader: DirectoryReader,
        seen: inout Set<String>,
        into items: inout [Item]
    ) {
        let codexRoot = home + "/.codex"
        guard isSafeDirChain(codexRoot, within: home, expectedDevice: homeDevice) else { return }

        for name in listRegularFiles(in: codexRoot, device: homeDevice, reader: reader) {
            if isCancelled { return }
            let lower = name.lowercased()
            guard lower.hasPrefix("thread_history_"), lower.hasSuffix(".sqlite") else { continue }
            let dbPath = codexRoot + "/" + name
            guard let id = Identity(dbPath), !id.isSymlink, id.isRegularFile, id.device == homeDevice else { continue }

            var totalBytes = DirectoryReader.allocatedSize(dbPath) ?? 0
            var fileCount = 1
            var latestMod = id.modified
            for suffix in ["-wal", "-shm"] {
                let siblingPath = dbPath + suffix
                if let siblingID = Identity(siblingPath), !siblingID.isSymlink, siblingID.isRegularFile, siblingID.device == homeDevice {
                    totalBytes += DirectoryReader.allocatedSize(siblingPath) ?? 0
                    fileCount += 1
                    latestMod = max(latestMod, siblingID.modified)
                }
            }
            stats.files += fileCount
            guard totalBytes >= sqliteAdvisoryBytes else { continue }

            let item = Item(
                id: allocID(),
                path: dbPath,
                kind: .agentJunk,
                label: name,
                freed: 0,
                size: totalBytes,
                files: fileCount,
                inode: id.inode,
                device: Int32(id.device),
                modified: latestMod,
                agent: .codex,
                verdict: .keep,
                reasons: [.agentDatabaseAdvisory]
            )
            if seen.insert(item.path).inserted {
                items.append(item)
                onEvent(.item(item))
            }
        }
    }

    // MARK: - Item Builders

    private func buildDirectoryItem(
        path: String,
        label: String,
        target: SafetyPolicy.ControlledSubpathTarget,
        home: String,
        homeDevice: dev_t,
        activity: Activity,
        reader: DirectoryReader,
        agent: Agent,
        safeReason: Reason
    ) -> Item? {
        guard case .success(let rule) = SafetyPolicy.validateControlledSubpath(
            path,
            home: home,
            support: support,
            expectedTarget: target,
            now: now
        ) else { return nil }
        guard let id = Identity(path), !id.isSymlink, id.isDirectory, id.device == homeDevice, !id.isLocked else { return nil }
        let inspected = Self.inspectDirectory(path, rootDevice: id.device, reader: reader, allowArchivedJSONL: false) { isCancelled }
        stats.files += inspected.files
        stats.directories += inspected.directories
        stats.unreadable += inspected.unreadable
        guard !isCancelled,
              inspected.size > 0,
              inspected.unreadable == 0,
              !inspected.hasLocked,
              !inspected.hasSymlinkEscape,
              !inspected.containsDeniedExtension else { return nil }

        let minAge = max(minimumAge, rule.minimumAgeSeconds)
        let age = now.timeIntervalSince(inspected.maxModified)
        let verdict: Verdict
        let reasons: [Reason]
        if let proc = activity.user(of: path) {
            verdict = .inUse
            reasons = [.usedBy(proc)]
        } else if age < minAge {
            verdict = .inUse
            reasons = [.recentlyModifiedAgent(max(1, Int(ceil(minAge / 3600))))]
        } else {
            verdict = .safe
            reasons = [safeReason]
        }

        return Item(
            id: allocID(),
            path: path,
            kind: .agentJunk,
            label: label,
            freed: inspected.freed,
            size: inspected.size,
            files: inspected.files,
            inode: id.inode,
            device: Int32(id.device),
            modified: inspected.maxModified,
            agent: agent,
            verdict: verdict,
            reasons: reasons
        )
    }

    private func buildOversizedLogItem(
        path: String,
        label: String,
        target: SafetyPolicy.ControlledSubpathTarget,
        home: String,
        homeDevice: dev_t,
        activity: Activity
    ) -> Item? {
        guard !SafetyPolicy.hasDeniedAgentExtension(path, allowArchivedJSONL: false) else { return nil }
        guard case .success(let rule) = SafetyPolicy.validateControlledSubpath(
            path,
            home: home,
            support: support,
            expectedTarget: target,
            now: now
        ) else { return nil }
        guard let id = Identity(path), !id.isSymlink, id.isRegularFile, id.device == homeDevice, !id.isLocked else { return nil }
        guard access(path, R_OK) == 0 else { return nil }
        let allocated = DirectoryReader.allocatedSize(path) ?? 0
        stats.files += 1
        guard allocated > oversizedLogBytes else { return nil }

        let minAge = max(minimumAge, rule.minimumAgeSeconds)
        let age = now.timeIntervalSince(id.modified)
        let verdict: Verdict
        let reasons: [Reason]
        if let proc = activity.user(of: path) {
            verdict = .inUse
            reasons = [.usedBy(proc)]
        } else if age < minAge {
            verdict = .inUse
            reasons = [.recentlyModifiedAgent(max(1, Int(ceil(minAge / 3600))))]
        } else {
            verdict = .safe
            reasons = [.agentOversizedLog]
        }

        return Item(
            id: allocID(),
            path: path,
            kind: .agentJunk,
            label: label,
            freed: allocated,
            size: allocated,
            files: 1,
            inode: id.inode,
            device: Int32(id.device),
            modified: id.modified,
            mainType: (path as NSString).pathExtension.lowercased(),
            agent: .orca,
            verdict: verdict,
            reasons: reasons
        )
    }

    // MARK: - Semver & Release Ordering

    static func parseSemverPrefix(_ raw: String) -> (numbers: [Int], isPrerelease: Bool)? {
        var trimmed = raw.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            trimmed.removeFirst()
        }
        guard !trimmed.isEmpty else { return nil }
        var prefix = ""
        var index = trimmed.startIndex
        while index < trimmed.endIndex {
            let ch = trimmed[index]
            if ch.isASCII && (ch.isNumber || ch == ".") {
                prefix.append(ch)
                index = trimmed.index(after: index)
            } else {
                break
            }
        }
        let parts = prefix.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 2 else { return nil }
        var numbers: [Int] = []
        for part in parts {
            guard !part.isEmpty, let value = Int(part) else { return nil }
            numbers.append(value)
        }
        let remainder = String(trimmed[index...])
        let isPrerelease = remainder.hasPrefix("-")
        return (numbers, isPrerelease)
    }

    static func sortReleasesNewestFirst(_ releases: [(name: String, maxModified: Date)]) -> [(name: String, maxModified: Date)] {
        releases.sorted { lhs, rhs in
            let lv = parseSemverPrefix(lhs.name)
            let rv = parseSemverPrefix(rhs.name)
            switch (lv, rv) {
            case (let l?, let r?):
                let count = max(l.numbers.count, r.numbers.count)
                for idx in 0..<count {
                    let a = idx < l.numbers.count ? l.numbers[idx] : 0
                    let b = idx < r.numbers.count ? r.numbers[idx] : 0
                    if a != b { return a > b }
                }
                if l.isPrerelease != r.isPrerelease { return !l.isPrerelease }
            case (.some, .none):
                return true
            case (.none, .some):
                return false
            case (.none, .none):
                break
            }
            if lhs.maxModified != rhs.maxModified { return lhs.maxModified > rhs.maxModified }
            return lhs.name > rhs.name
        }
    }

    /// Re-computes the newest daemon release path on disk for Cleaner preflight TOCTOU protection.
    static func newestDaemonReleasePath(in releasesRoot: String, homeDevice: dev_t, reader: DirectoryReader) -> String? {
        guard let rootID = Identity(releasesRoot), !rootID.isSymlink, rootID.isDirectory, rootID.device == homeDevice else {
            return nil
        }
        var names: [String] = []
        _ = reader.read(releasesRoot) { ptr, entry in
            guard entry.kind == .directory else { return }
            let name = String(cString: ptr)
            if name == "." || name == ".." || name.hasPrefix(".") { return }
            names.append(name)
        }
        guard !names.isEmpty else { return nil }
        var candidates: [(name: String, maxModified: Date)] = []
        for name in names {
            let child = releasesRoot + "/" + name
            guard let id = Identity(child), !id.isSymlink, id.isDirectory, id.device == homeDevice else { continue }
            let inspected = inspectDirectory(child, rootDevice: homeDevice, reader: reader, allowArchivedJSONL: false)
            candidates.append((name, inspected.maxModified))
        }
        guard let newest = sortReleasesNewestFirst(candidates).first else { return nil }
        return releasesRoot + "/" + newest.name
    }

    // MARK: - Recursive Tree Inspection

    static func inspectDirectory(
        _ root: String,
        rootDevice: dev_t,
        reader: DirectoryReader,
        allowArchivedJSONL: Bool,
        checkProtectedLarkNames: Bool = false,
        isCancelled: () -> Bool = { false }
    ) -> AgentTreeInspection {
        var result = AgentTreeInspection()
        guard let rootID = Identity(root), !rootID.isSymlink, rootID.isDirectory, rootID.device == rootDevice else {
            result.hasSymlinkEscape = true
            return result
        }
        result.maxModified = rootID.modified
        if rootID.isLocked { result.hasLocked = true }

        var shareCounts: [ShareKey: (bytes: Int64, count: UInt32, total: UInt32)] = [:]
        var stack: [(path: String, expected: Int?)] = [(root, nil)]

        while let current = stack.popLast() {
            if isCancelled() { return result }
            guard let id = Identity(current.path), !id.isSymlink, id.isDirectory, id.device == rootDevice else {
                result.hasSymlinkEscape = true
                continue
            }
            if id.isLocked { result.hasLocked = true }
            if id.modified > result.maxModified { result.maxModified = id.modified }
            result.directories += 1

            var subdirs: [(String, Int?)] = []
            let complete = reader.read(current.path, expecting: current.expected) { ptr, entry in
                let name = String(cString: ptr)
                if name == "." || name == ".." { return }
                let entryModified = Date(timeIntervalSince1970: TimeInterval(entry.modified) + TimeInterval(entry.modifiedNS) / 1e9)
                if entryModified > result.maxModified { result.maxModified = entryModified }
                if checkProtectedLarkNames, SafetyPolicy.protectedLarkUpdateNames.contains(name.lowercased()) {
                    result.containsProtectedLarkFile = true
                }
                switch entry.kind {
                case .directory:
                    subdirs.append((current.path + "/" + name, entry.children))
                case .file:
                    if SafetyPolicy.hasDeniedAgentExtension(name, allowArchivedJSONL: allowArchivedJSONL) {
                        result.containsDeniedExtension = true
                    }
                    result.files += 1
                    result.size += entry.allocated
                    let filePath = current.path + "/" + name
                    if let fileID = Identity(filePath), fileID.isLocked {
                        result.hasLocked = true
                    }
                    if entry.links > 1 {
                        let bytes = entry.cloneRefs > 1 ? 0 : entry.allocated
                        shareCounts[ShareKey(id: entry.fileID, hardLink: true), default: (bytes, 0, entry.links)].count += 1
                    } else if entry.cloneRefs > 1 {
                        shareCounts[ShareKey(id: entry.cloneID, hardLink: false), default: (entry.allocated, 0, entry.cloneRefs)].count += 1
                    } else if entry.mayShare && entry.allocated >= 1 << 20 {
                        result.freed += DirectoryReader.privateSize(filePath) ?? 0
                    } else {
                        result.freed += entry.allocated
                    }
                case .other:
                    // Benign intra-tree relative symlinks (e.g. Apple .framework Versions/Current -> A,
                    // scratch node_modules/.bin/*) are never followed by DirectoryReader and move atomically
                    // at the root via trashItem. Ancestor/root/subdir symlinks remain strictly rejected.
                    if SafetyPolicy.hasDeniedAgentExtension(name, allowArchivedJSONL: allowArchivedJSONL) {
                        result.containsDeniedExtension = true
                    }
                }
            }
            if !complete { result.unreadable += 1 }
            stack.append(contentsOf: subdirs)
        }

        for share in shareCounts.values where share.count >= share.total {
            result.freed += share.bytes
        }
        return result
    }

    // MARK: - Filesystem Helpers

    private func isSafeDirChain(_ path: String, within home: String, expectedDevice: dev_t) -> Bool {
        guard Cleaner.verifyNoSymlinkAncestors(of: path) == 0,
              let id = Identity(path),
              !id.isSymlink,
              id.isDirectory,
              id.device == expectedDevice,
              Scanner.canonicalFresh(path) == path,
              SafetyPolicy.isInsideRoot(path, root: home) else {
            return false
        }
        return true
    }

    private func isSafeDir(_ path: String, device: dev_t) -> Bool {
        guard let id = Identity(path), !id.isSymlink, id.isDirectory, id.device == device else { return false }
        return true
    }

    private func listDirectories(in root: String, device: dev_t, reader: DirectoryReader) -> [String] {
        var names: [String] = []
        _ = reader.read(root) { ptr, entry in
            guard entry.kind == .directory else { return }
            let name = String(cString: ptr)
            if name == "." || name == ".." || name.hasPrefix(".") { return }
            let child = root + "/" + name
            guard let id = Identity(child), !id.isSymlink, id.isDirectory, id.device == device else { return }
            names.append(name)
        }
        return names.sorted()
    }

    private func listRegularFiles(in root: String, device: dev_t, reader: DirectoryReader) -> [String] {
        var names: [String] = []
        _ = reader.read(root) { ptr, entry in
            guard entry.kind == .file else { return }
            let name = String(cString: ptr)
            if name == "." || name == ".." { return }
            let child = root + "/" + name
            guard let id = Identity(child), !id.isSymlink, id.isRegularFile, id.device == device else { return }
            names.append(name)
        }
        return names.sorted()
    }

    private func snapshot() -> ScanStats {
        var copy = stats
        copy.seconds = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1e9
        return copy
    }

    private struct ShareKey: Hashable {
        var id: UInt64
        var hardLink: Bool
    }
}
