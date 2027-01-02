import Foundation

/// Top-level scanning modes shown in the sidebar switcher.
public enum CleanMode: String, Codable, Sendable, CaseIterable, Hashable {
    case devAI
    case mac
}

/// Originating scanner recorded in unified cleaning history.
public enum CleanSource: String, Codable, Sendable, CaseIterable, Hashable {
    case devAI
    case macJunk
    case largeFiles
    case customFolder
    case apps
}

/// Coarse file category used for Large & Old filtering and display.
public enum FileCategory: String, Codable, Sendable, CaseIterable, Hashable {
    case video
    case diskImage
    case archive
    case audioImage
    case other

    private static let videoExtensions: Set<String> = [
        "mp4", "mov", "mkv", "m4v", "webm", "avi", "flv", "wmv", "ts", "m2ts", "mts", "prores",
    ]
    private static let diskImageExtensions: Set<String> = [
        "dmg", "iso", "img", "sparseimage", "sparsebundle", "cdr", "vmdk", "vdi", "qcow2",
    ]
    private static let archiveExtensions: Set<String> = [
        "zip", "tar", "gz", "tgz", "bz2", "xz", "zst", "7z", "rar", "pkg", "xip", "aar", "cpio", "cab",
    ]
    private static let audioImageExtensions: Set<String> = [
        "mp3", "wav", "m4a", "aac", "flac", "aiff", "ogg", "opus",
        "png", "jpg", "jpeg", "heic", "webp", "gif", "tiff", "tif", "psd", "raw", "dng", "cr2", "nef", "arw", "bmp", "svg",
    ]

    public static func categorize(extension ext: String) -> FileCategory {
        let lower = ext.lowercased()
        if videoExtensions.contains(lower) { return .video }
        if diskImageExtensions.contains(lower) { return .diskImage }
        if archiveExtensions.contains(lower) { return .archive }
        if audioImageExtensions.contains(lower) { return .audioImage }
        return .other
    }
}

public enum Kind: String, Codable, Sendable, CaseIterable {
    /// Folders inside scratch/tmp locations, potentially containing one or more Git repos.
    case temporary
    case worktree
    /// Rebuildable build outputs and dependencies.
    case artifact
    /// Download caches for package managers and toolchains.
    case cache
    /// Xcode Archives, DeviceSupport, Previews, CoreSimulator caches, and XCTestDevices.
    case xcodeData
    /// Local AI model repositories and hubs (Hugging Face, LM Studio, Ollama, PyTorch).
    case aiModel
    /// Code-signing clones left behind by browsers.
    case browserClone
    /// Mac System Junk: subdirectories inside ~/Library/Caches.
    case appCache
    /// Mac System Junk: strict cache-only browser directories.
    case browserCache
    /// Mac System Junk: files or subdirectories inside ~/Library/Logs.
    case appLog
    /// Mac System Junk: .dmg and .pkg installers inside ~/Downloads.
    case oldInstaller
    /// Mac System Junk: readable items inside ~/.Trash (permanent delete only).
    case trashItem
    /// Large & Old files discovered above the minimum scan floor.
    case largeFile
    /// Entries discovered inside a user-chosen Custom Folder.
    case folderItem
    /// An installed app. Only `Cleaner.uninstall` may move it.
    case app
    /// Something an app keeps in the user’s Library. Only `Cleaner.uninstall` may move it.
    case appData
    /// Controlled AI / Coding Agent runtime junk (Orca scratch/logs, Codex logs/Sparkle/daemon/archived sessions, read-only SQLite advisory).
    case agentJunk
    /// Controlled app updater residuals under Application Support (Lark dual-client, Docker installer).
    case updaterResidual
}

public enum Verdict: String, Codable, Sendable, CaseIterable {
    case safe, review, keep, inUse
}

public enum Agent: String, Codable, Sendable { case claude, codex, orca }

public enum Reason: Codable, Hashable, Sendable {
    // In use
    case usedBy(String)
    case appRunning(String)
    case recentlyModifiedAgent(Int)
    case recentlyModifiedUpdater(Int)
    // Unsaved work / held back
    case uncommitted(Int)
    case untracked(Int)
    case localCommits(Int)
    case stashes(Int)
    /// Files configured to hide local changes from git status.
    case hiddenChanges(Int)
    /// Another repository borrows objects from this one.
    case lendsObjects
    case noRemote
    case originMissing(String)
    case hasWorktrees(Int)
    /// Git failed to report status, so unsaved work cannot be ruled out.
    case unchecked
    /// Read-only advisory for large Codex SQLite databases (never deletable).
    case agentDatabaseAdvisory
    // Needs review
    case ignoredFiles([String])
    case notGit
    /// Files living outside any Git repository in the folder.
    case looseFiles(Int)
    case recentlyChanged
    case costly
    /// Build output folder contains Git-tracked files.
    case tracked
    case xcodeData
    /// Ollama stores models with shared content-addressed blobs under ~/.ollama/models.
    case sharedModelBlobs
    case unreadable(Int)
    /// Worktree is explicitly locked.
    case locked
    case recentInstaller
    case inTrash
    case largeFile
    case customFolderEntry
    /// Opt-in Trash-only cleanup for `~/.codex/archived_sessions` (sole `.jsonl` exception, default unchecked).
    case codexArchivedSessions
    /// Left out of Folder Sizes because macOS doesn’t allow reading it yet.
    case notCounted
    // Safe to clean
    case regenerable
    case everythingPushed
    case merged(Int)
    case leftover
    /// Part of the repository's objects live in another repository.
    case borrowsObjects
    case appCache
    case browserCache
    case appLog
    case oldInstaller(Int)
    case agentScratch
    case agentOversizedLog
    case codexPastYearLog
    case agentUpdaterCache
    case codexOldDaemonRelease
    case updaterResidual

    /// Dependency reasons that must propagate to the enclosing folder.
    var mattersOutside: Bool {
        switch self {
        case .ignoredFiles, .unreadable, .borrowsObjects: true
        default: verdict == .keep || verdict == .inUse
        }
    }

    var verdict: Verdict {
        switch self {
        case .usedBy, .appRunning, .recentlyModifiedAgent, .recentlyModifiedUpdater:
            .inUse
        case .uncommitted, .untracked, .localCommits, .stashes, .hiddenChanges, .lendsObjects, .noRemote, .originMissing, .hasWorktrees, .unchecked, .agentDatabaseAdvisory:
            .keep
        case .ignoredFiles, .notGit, .looseFiles, .recentlyChanged, .costly, .tracked, .xcodeData, .sharedModelBlobs, .unreadable, .locked, .recentInstaller, .inTrash, .largeFile, .customFolderEntry, .codexArchivedSessions, .notCounted:
            .review
        case .regenerable, .everythingPushed, .merged, .leftover, .borrowsObjects, .appCache, .browserCache, .appLog, .oldInstaller, .agentScratch, .agentOversizedLog, .codexPastYearLog, .agentUpdaterCache, .codexOldDaemonRelease, .updaterResidual:
            .safe
        }
    }
}

public enum ZombieWorktreeReason: Codable, Hashable, Sendable {
    case upstreamGone
    case staleDetachedHead(days: Int)
}

public struct Repository: Codable, Hashable, Sendable {
    enum Style { case standalone, linked, bare }

    public var path: String
    /// Linked worktree whose branches and commits remain stored in the parent repository.
    public var linked = false
    /// Sanitized host/owner/repo without credentials or query tokens.
    public var remote: String?
    public var branch: String?
    public var modified = 0
    public var untracked = 0
    public var stashes = 0
    public var hidden = 0
    public var locked = false
    public var borrows = false
    /// Commits unreachable from any remote that would be lost if removed.
    public var localCommits = 0
    /// Whether those local commits are already merged into upstream via rebase or squash.
    public var merged = false
    public var ignored: [String] = []
    public var worktrees = 0
    /// Local-path remote that no longer exists on disk.
    public var missingOrigin: String?
    /// True whenever Git could not produce a complete verdict.
    public var failed = false
    /// True when a linked worktree branch tracks a remote branch marked `[gone]`.
    public var upstreamGone: Bool? = nil
    /// True when a linked worktree is on a detached HEAD.
    public var detachedHead: Bool? = nil
    /// Last modification timestamp of the linked worktree gitdir `HEAD` file.
    public var headModified: Date? = nil
    /// True when `git status --show-stash` observed at least one stash in the repository.
    public var hasObservedStashes: Bool? = nil
    /// True when `HEAD` has unpushed commits that are not merged into upstream.
    public var hasUnpushedCommits: Bool? = nil

    public init(path: String) { self.path = path }
}

public struct Item: Codable, Identifiable, Equatable, Sendable {
    public var id: Int
    public var path: String
    public var kind: Kind
    /// Display name for the artifact, cache, file, or folder.
    public var label: String
    /// Enclosing worktree, temp folder, or custom folder item.
    public var parent: Int?
    /// Space reclaimed if deleted on its own, excluding shared clones/hard links.
    public var freed: Int64 = 0
    /// Finder-reported allocated size.
    public var size: Int64 = 0
    public var files = 0
    /// Inode checked immediately before cleaning to guard against path swaps.
    public var inode: UInt64 = 0
    /// Optional device ID (st_dev) checked before cleaning and for external volumes.
    public var device: Int32? = nil
    public var modified: Date?
    /// Last access date when recorded (used in Large & Old file details).
    public var accessed: Date? = nil
    /// Dominant extension (lowercase) inside temporary folders or for large files.
    public var mainType: String?
    /// Coarse file category for Large & Old files.
    public var fileKind: FileCategory? = nil
    public var agent: Agent?
    public var repositories: [Repository] = []
    /// Nil while scanning is still inspecting this item.
    public var verdict: Verdict?
    public var reasons: [Reason] = []
    /// Non-nil when a clean linked worktree has a `[gone]` upstream or detached HEAD untouched for > 14 days.
    public var zombieWorktree: ZombieWorktreeReason? = nil
    /// The app this belongs to, for `.app` and `.appData`.
    public var bundleID: String? = nil

    public var isZombieWorktree: Bool {
        zombieWorktree != nil
    }

    /// True when this item is strictly a read-only advisory and must never be selected or deleted.
    public var isReadOnlyAdvisory: Bool {
        reasons.contains(.agentDatabaseAdvisory)
    }

    public init(
        id: Int,
        path: String,
        kind: Kind,
        label: String,
        parent: Int? = nil,
        freed: Int64 = 0,
        size: Int64 = 0,
        files: Int = 0,
        inode: UInt64 = 0,
        device: Int32? = nil,
        modified: Date? = nil,
        accessed: Date? = nil,
        mainType: String? = nil,
        fileKind: FileCategory? = nil,
        agent: Agent? = nil,
        repositories: [Repository] = [],
        verdict: Verdict? = nil,
        reasons: [Reason] = [],
        zombieWorktree: ZombieWorktreeReason? = nil
    ) {
        self.id = id
        self.path = path
        self.kind = kind
        self.label = label
        self.parent = parent
        self.freed = freed
        self.size = size
        self.files = files
        self.inode = inode
        self.device = device
        self.modified = modified
        self.accessed = accessed
        self.mainType = mainType
        self.fileKind = fileKind
        self.agent = agent
        self.repositories = repositories
        self.verdict = verdict
        self.reasons = reasons
        self.zombieWorktree = zombieWorktree
    }
}

/// Space freed only when all listed items are removed together.
public struct SharedBundle: Codable, Hashable, Sendable {
    public var items: [Int]
    public var bytes: Int64

    public init(items: [Int], bytes: Int64) {
        self.items = items
        self.bytes = bytes
    }
}

public struct ScanStats: Codable, Sendable {
    public var files = 0
    public var directories = 0
    public var projects = 0
    public var unreadable = 0
    public var seconds = 0.0

    public init() {}
}

public enum TrashReadIssue: String, Codable, Sendable {
    case accessDenied
    case incomplete
}

public struct ScanResult: Codable, Sendable {
    public var items: [Item]
    public var bundles: [SharedBundle]
    public var stats: ScanStats
    public var skippedFolders: [String]
    /// Only present for an incomplete System Junk scan. Older caches have just the combined flag.
    public var trashReadIssue: TrashReadIssue?

    public init(items: [Item], bundles: [SharedBundle], stats: ScanStats, skippedFolders: [String]) {
        self.items = items
        self.bundles = bundles
        self.stats = stats
        self.skippedFolders = skippedFolders
    }

    /// Actual space reclaimed when removing the selected item IDs.
    public func reclaimable(_ selection: Set<Int>) -> Int64 {
        var all = selection
        for item in items where item.parent.map(selection.contains) == true { all.insert(item.id) }
        var total = items.reduce(Int64(0)) { all.contains($1.id) ? $0 + $1.freed : $0 }
        for bundle in bundles where bundle.items.allSatisfy(all.contains) { total += bundle.bytes }
        return total
    }
}

/// Combined scan output for Mac mode (System Junk + Large & Old Files).
public struct MacScanResult: Codable, Sendable {
    public var junk: ScanResult
    public var large: ScanResult
    public var trashUnreadable: Bool
    public var stats: ScanStats
    public var skippedFolders: [String]

    public init(junk: ScanResult, large: ScanResult, trashUnreadable: Bool, stats: ScanStats, skippedFolders: [String]) {
        self.junk = junk
        self.large = large
        self.trashUnreadable = trashUnreadable
        self.stats = stats
        self.skippedFolders = skippedFolders
    }

    /// Removes items from `large` that are already reported in `junk` (e.g. old installers in `~/Downloads`).
    public static func deduplicatingLarge(_ large: ScanResult, against junk: ScanResult) -> ScanResult {
        let junkPaths = Set(junk.items.map(\.path))
        var deduped = large
        deduped.items = large.items.filter { !junkPaths.contains($0.path) }
        return deduped
    }
}

/// Scan output for one or more user-selected Custom Folders, including drill-down children.
public struct CustomFolderScanResult: Codable, Sendable {
    public var roots: [String]
    public var items: [Item]
    public var childrenByDirectory: [String: [Item]]
    public var bundles: [SharedBundle]
    public var stats: ScanStats

    public init(roots: [String], items: [Item], childrenByDirectory: [String: [Item]], bundles: [SharedBundle], stats: ScanStats) {
        self.roots = roots
        self.items = items
        self.childrenByDirectory = childrenByDirectory
        self.bundles = bundles
        self.stats = stats
    }
}

public enum CustomFolderError: Error, Equatable, Sendable {
    case systemProtected(String)
    case notFound(String)
    case notDirectory(String)
    case unreadable(String)
}
