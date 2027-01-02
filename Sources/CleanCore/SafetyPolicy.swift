import Darwin
import Foundation

/// Centralized non-negotiable safety denylist shared by all scanners and Cleaner.
public enum SafetyPolicy {
    /// System root directories that must never be scanned or cleaned directly.
    /// `/Volumes` itself is blocked, while specific subdirectories like `/Volumes/Drive/Folder` are allowed in Custom Folder.
    public static let forbiddenSystemRoots: [String] = [
        "/",
        "/System",
        "/Library",
        "/usr",
        "/bin",
        "/sbin",
        "/Applications",
        "/private/etc",
        "/cores",
        "/dev",
        "/Volumes",
    ]

    /// Sensitive subdirectories inside the user's home directory that must never be scanned or deleted.
    public static let protectedHomeRelativePaths: [String] = [
        "Library/Application Support",
        "Library/Preferences",
        "Library/Keychains",
        "Library/Mail",
        "Library/Messages",
        "Library/Calendars",
        "Library/Contacts",
        "Library/Photos",
        "Library/Mobile Documents",
        "Library/Group Containers",
        "Library/Containers",
        "Library/Application Support/modaClean",
    ]

    /// Narrow allowlist of Apple caches routed exclusively via `.browserCache` after readability checks.
    public static let allowedAppleCaches: Set<String> = [
        "com.apple.safari",
    ]

    /// Non-`com.apple.*` cache folder names inside `~/Library/Caches` that must never be touched (stored lowercase).
    public static let deniedCacheExact: Set<String> = [
        "cloudkit",
        "geoservices",
        "passkit",
        "familycircle",
        "com.modainnovation.modaclean",
        "modaclean",
        "drivefs",
        "google/drivefs",
        "dropbox",
        "onedrive",
        "icloud",
        "clouddocs",
        "nextcloud",
        "owncloud",
        "jetbrains",
        "homebrew",
        "pnpm",
        "pip",
        "pypoetry",
        "uv",
    ]

    /// Non-`com.apple.*` cache folder name prefixes inside `~/Library/Caches` that must never be touched (stored lowercase).
    public static let deniedCachePrefixes: [String] = [
        "com.modainnovation.modaclean",
        "com.jetbrains.",
        "com.google.drive",
        "com.dropbox.",
        "com.getdropbox.",
        "com.microsoft.onedrive",
        "com.box.desktop",
        "com.box.sync",
        "com.agilebits.",
        "com.1password.",
    ]

    private static let forbiddenCustomFolderPrefixes: [String] = ["/private", "/opt"]

    /// Bundle extensions treated as opaque packages so scanners never descend into their internals.
    public static let packageExtensions: [String] = [
        ".app",
        ".framework",
        ".kext",
        ".bundle",
        ".photoslibrary",
        ".musiclibrary",
        ".tvlibrary",
        ".fcpbundle",
        ".xcodeproj",
        ".xcworkspace",
        ".vmwarevm",
        ".utm",
        ".lproj",
        ".xcarchive",
        ".sparsebundle",
    ]

    /// Known browser cache definitions relative to `~/Library/Caches`.
    struct BrowserCacheSpec: Sendable {
        let relativePath: String
        let label: String
        let bundleIDs: [String]
        let names: [String]
    }

    static let browserCaches: [BrowserCacheSpec] = [
        BrowserCacheSpec(relativePath: "Google/Chrome", label: "Google Chrome", bundleIDs: ["com.google.Chrome"], names: ["Google Chrome"]),
        BrowserCacheSpec(relativePath: "Google/Chrome Canary", label: "Google Chrome Canary", bundleIDs: ["com.google.Chrome.canary"], names: ["Google Chrome Canary"]),
        BrowserCacheSpec(relativePath: "Google/Chrome Beta", label: "Google Chrome Beta", bundleIDs: ["com.google.Chrome.beta"], names: ["Google Chrome Beta"]),
        BrowserCacheSpec(relativePath: "Chromium", label: "Chromium", bundleIDs: ["org.chromium.Chromium"], names: ["Chromium"]),
        BrowserCacheSpec(relativePath: "company.thebrowser.Browser", label: "Arc", bundleIDs: ["company.thebrowser.Browser"], names: ["Arc"]),
        BrowserCacheSpec(relativePath: "BraveSoftware/Brave-Browser", label: "Brave", bundleIDs: ["com.brave.Browser"], names: ["Brave Browser", "Brave"]),
        BrowserCacheSpec(relativePath: "Microsoft Edge", label: "Microsoft Edge", bundleIDs: ["com.microsoft.edgemac"], names: ["Microsoft Edge"]),
        BrowserCacheSpec(relativePath: "com.microsoft.edgemac", label: "Microsoft Edge", bundleIDs: ["com.microsoft.edgemac"], names: ["Microsoft Edge"]),
        BrowserCacheSpec(relativePath: "com.apple.Safari", label: "Safari", bundleIDs: ["com.apple.Safari"], names: ["Safari"]),
        BrowserCacheSpec(relativePath: "Vivaldi", label: "Vivaldi", bundleIDs: ["com.vivaldi.Vivaldi"], names: ["Vivaldi"]),
        BrowserCacheSpec(relativePath: "com.operasoftware.Opera", label: "Opera", bundleIDs: ["com.operasoftware.Opera"], names: ["Opera"]),
    ]

    static let browserContainerNames: Set<String> = ["Google", "BraveSoftware", "Firefox"]
    static let firefoxBundleIDs = ["org.mozilla.firefox", "org.mozilla.firefoxdeveloperedition", "org.mozilla.nightly"]
    static let firefoxNames = ["Firefox", "Firefox Developer Edition", "Firefox Nightly"]

    public static func isPackageName(_ name: String) -> Bool {
        let lower = name.lowercased()
        return packageExtensions.contains { lower.hasSuffix($0) }
    }

    public static func isDeniedCacheName(_ name: String) -> Bool {
        let lower = name.lowercased()
        if isDeniedCacheToken(lower) { return true }
        if lower.contains("/") {
            return lower.split(separator: "/").contains { isDeniedCacheToken(String($0)) }
        }
        return false
    }

    private static func isDeniedCacheToken(_ lower: String) -> Bool {
        if lower.hasPrefix("com.apple.") {
            return !allowedAppleCaches.contains(lower)
        }
        if deniedCacheExact.contains(lower) { return true }
        return deniedCachePrefixes.contains { lower.hasPrefix($0) }
    }

    /// True when `canonicalPath` is strictly inside `canonicalRoot` (and not equal to it).
    public static func isInsideRoot(_ canonicalPath: String, root canonicalRoot: String) -> Bool {
        if canonicalRoot == "/" { return canonicalPath.hasPrefix("/") && canonicalPath.count > 1 }
        return canonicalPath.hasPrefix(canonicalRoot + "/")
    }

    /// Returns true if `canonicalPath` matches or resides inside any hard-denied system/user data directory.
    public static func isDeniedPath(_ canonicalPath: String, home: String, support: String) -> Bool {
        let cleanHome = Scanner.canonical(home)
        let cleanSupport = Scanner.canonical(support)

        if canonicalPath == "/" || canonicalPath == "/Users" || canonicalPath == "/private/var" { return true }
        if canonicalPath == cleanSupport || isInsideRoot(canonicalPath, root: cleanSupport) {
            return true
        }
        for root in forbiddenSystemRoots where root != "/" {
            if canonicalPath == root { return true }
            if root != "/Volumes", isInsideRoot(canonicalPath, root: root) {
                return true
            }
        }
        for relative in protectedHomeRelativePaths {
            let protected = cleanHome + "/" + relative
            if canonicalPath == protected || isInsideRoot(canonicalPath, root: protected) {
                return true
            }
        }
        let cachesRoot = cleanHome + "/Library/Caches"
        if isInsideRoot(canonicalPath, root: cachesRoot) {
            let relative = String(canonicalPath.dropFirst(cachesRoot.count + 1))
            let parts = relative.split(separator: "/")
            if let first = parts.first, isDeniedCacheName(String(first)) {
                return true
            }
            if parts.count >= 2, isDeniedCacheName("\(parts[0])/\(parts[1])") {
                return true
            }
        }
        let logsRoot = cleanHome + "/Library/Logs"
        if isInsideRoot(canonicalPath, root: logsRoot) {
            let relative = String(canonicalPath.dropFirst(logsRoot.count + 1))
            if let first = relative.split(separator: "/").first {
                let lower = first.lowercased()
                if lower == "modaclean" || lower == "com.modainnovation.modaclean" { return true }
            }
        }
        return false
    }

    /// Returns true if a Custom Folder candidate must be refused outright.
    public static func isForbiddenCustomFolder(_ canonicalPath: String, home: String, support: String) -> Bool {
        let cleanHome = Scanner.canonical(home)
        let cleanSupport = Scanner.canonical(support)
        if canonicalPath.isEmpty || canonicalPath == "/" || canonicalPath == "/Users" || canonicalPath == cleanHome || canonicalPath == "/private/var" { return true }
        for root in forbiddenSystemRoots where root != "/" {
            if canonicalPath == root { return true }
            if root != "/Volumes", isInsideRoot(canonicalPath, root: root) {
                return true
            }
        }
        if !isInsideSandboxRoot(canonicalPath, cleanHome: cleanHome, cleanSupport: cleanSupport) {
            for prefix in forbiddenCustomFolderPrefixes {
                if canonicalPath == prefix || isInsideRoot(canonicalPath, root: prefix) {
                    return true
                }
            }
        }
        // Refuse system Library, user Library, user Trash, and app support (or any ancestor containing support).
        let library = cleanHome + "/Library"
        let trash = cleanHome + "/.Trash"
        if canonicalPath == library || isInsideRoot(canonicalPath, root: library) { return true }
        if canonicalPath == trash || isInsideRoot(canonicalPath, root: trash) { return true }
        if canonicalPath == cleanSupport || isInsideRoot(canonicalPath, root: cleanSupport) || isInsideRoot(cleanSupport, root: canonicalPath) {
            return true
        }
        if isDeniedPath(canonicalPath, home: cleanHome, support: cleanSupport) { return true }
        return false
    }

    private static func isInsideSandboxRoot(_ canonicalPath: String, cleanHome: String, cleanSupport: String) -> Bool {
        #if DEBUG
        if let raw = ProcessInfo.processInfo.environment["MODACLEAN_SANDBOX"], !raw.isEmpty {
            let sandbox = Scanner.canonical(raw)
            if (isInsideRoot(sandbox, root: "/private/tmp") || isInsideRoot(sandbox, root: "/private/var/folders")),
               isInsideRoot(canonicalPath, root: sandbox) {
                return true
            }
        }
        #endif
        let homeParent = (cleanHome as NSString).deletingLastPathComponent
        let supportParent = (cleanSupport as NSString).deletingLastPathComponent
        if homeParent == supportParent,
           isInsideRoot(homeParent, root: "/private/tmp") || isInsideRoot(homeParent, root: "/private/var/folders"),
           isInsideRoot(canonicalPath, root: homeParent) {
            return true
        }
        if (isInsideRoot(cleanHome, root: "/private/tmp") || isInsideRoot(cleanHome, root: "/private/var/folders")),
           isInsideRoot(canonicalPath, root: cleanHome) {
            return true
        }
        return false
    }

    /// True if `canonicalPath` matches one of our strict browser cache targets inside `cachesRoot`.
    static func isAllowedBrowserCachePath(_ canonicalPath: String, cachesRoot: String) -> Bool {
        for spec in browserCaches {
            if canonicalPath == cachesRoot + "/" + spec.relativePath { return true }
        }
        let firefoxProfiles = cachesRoot + "/Firefox/Profiles/"
        if canonicalPath.hasPrefix(firefoxProfiles) {
            let remainder = String(canonicalPath.dropFirst(firefoxProfiles.count))
            let parts = remainder.split(separator: "/")
            if parts.count == 2, parts[1] == "cache2" { return true }
        }
        return false
    }

    // MARK: - Hard Agent Extension Denylist & Controlled Subpath Whitelist

    /// Database extensions that are 100% forbidden in ALL Agent and Updater cleanup paths.
    public static let deniedAgentDatabaseExtensions: Set<String> = [
        ".db",
        ".sqlite",
        ".sqlite-wal",
        ".sqlite-shm",
    ]

    /// Extensions forbidden in all standard Agent and Updater cleanup paths (case-insensitive).
    /// Only the opt-in Trash-only `~/.codex/archived_sessions` rule allows `.jsonl`.
    public static let deniedAgentExtensions: Set<String> = deniedAgentDatabaseExtensions.union([".jsonl"])

    /// Files inside Lark updater directories that must never be deleted.
    public static let protectedLarkUpdateNames: Set<String> = [
        "darwin-updater",
        "update.task",
    ]

    /// Returns true if `pathOrName` ends with a hard-denied Agent extension (case-insensitive).
    /// `.db`, `.sqlite`, `.sqlite-wal`, and `.sqlite-shm` are always denied everywhere; `.jsonl`
    /// is denied unless `allowArchivedJSONL` is explicitly true for `~/.codex/archived_sessions`.
    public static func hasDeniedAgentExtension(_ pathOrName: String, allowArchivedJSONL: Bool = false) -> Bool {
        let leaf = (pathOrName as NSString).lastPathComponent.lowercased()
        if deniedAgentDatabaseExtensions.contains(where: { leaf.hasSuffix($0) }) {
            return true
        }
        if !allowArchivedJSONL && leaf.hasSuffix(".jsonl") {
            return true
        }
        return false
    }

    /// True for a 4-digit directory name representing a calendar year strictly before `now`'s year.
    public static func isPastYearDirectory(_ name: String, now: Date = Date(), calendar: Calendar = .current) -> Bool {
        guard name.count == 4, name.allSatisfy({ $0.isASCII && $0.isNumber }), let year = Int(name) else {
            return false
        }
        let currentYear = calendar.component(.year, from: now)
        return year >= 1970 && year < currentYear
    }

    /// Root anchor for a controlled subpath whitelist entry.
    public enum ControlledSubpathAnchor: String, Sendable, CaseIterable {
        case applicationSupport
        case home
        case libraryLogs
        case libraryCaches

        public func rootPath(home cleanHome: String) -> String {
            switch self {
            case .applicationSupport: cleanHome + "/Library/Application Support"
            case .home: cleanHome
            case .libraryLogs: cleanHome + "/Library/Logs"
            case .libraryCaches: cleanHome + "/Library/Caches"
            }
        }
    }

    /// Explicitly approved controlled subpath targets.
    /// `Library/Application Support` itself remains permanently protected in `protectedHomeRelativePaths`.
    public enum ControlledSubpathTarget: String, Sendable, CaseIterable {
        case orcaScratch
        case orcaTaskLog
        case orcaStepOutput
        case codexPastYearLog
        case codexSparkleCache
        case codexDaemonRelease
        case codexArchivedSessions
        case larkShellUpdateNoindex
        case larkShellUpdateDownloading
        case larkInternationalUpdateNoindex
        case larkInternationalUpdateDownloading
        case dockerInstallInProgress

        public var isAgentTarget: Bool {
            switch self {
            case .orcaScratch, .orcaTaskLog, .orcaStepOutput,
                 .codexPastYearLog, .codexSparkleCache, .codexDaemonRelease, .codexArchivedSessions:
                true
            case .larkShellUpdateNoindex, .larkShellUpdateDownloading,
                 .larkInternationalUpdateNoindex, .larkInternationalUpdateDownloading,
                 .dockerInstallInProgress:
                false
            }
        }

        public var isUpdaterTarget: Bool { !isAgentTarget }

        public var isLarkShell: Bool {
            self == .larkShellUpdateNoindex || self == .larkShellUpdateDownloading
        }

        public var isLarkInternational: Bool {
            self == .larkInternationalUpdateNoindex || self == .larkInternationalUpdateDownloading
        }

        public var isDockerInstaller: Bool {
            self == .dockerInstallInProgress
        }
    }

    public struct ControlledSubpathRule: Sendable, Equatable {
        public let target: ControlledSubpathTarget
        public let anchor: ControlledSubpathAnchor
        public let allowsDirectory: Bool
        public let allowsRegularFile: Bool
        public let trashOnly: Bool
        /// True ONLY for `.codexArchivedSessions` (opt-in, default unchecked, Trash-only).
        public let allowsArchivedJSONL: Bool
        public let minimumAgeSeconds: TimeInterval
    }

    public enum ControlledSubpathRejection: Error, Equatable, Sendable {
        case notWhitelisted
        case invalidPath
        case symlinkEscape
        case crossDevice
        case targetTypeMismatch
        case deniedExtension
        case insideProtectedSupport
        case missing
    }

    public static let controlledSubpathRules: [ControlledSubpathRule] = [
        ControlledSubpathRule(target: .orcaScratch, anchor: .applicationSupport, allowsDirectory: true, allowsRegularFile: false, trashOnly: true, allowsArchivedJSONL: false, minimumAgeSeconds: 48 * 3600),
        ControlledSubpathRule(target: .orcaTaskLog, anchor: .applicationSupport, allowsDirectory: false, allowsRegularFile: true, trashOnly: true, allowsArchivedJSONL: false, minimumAgeSeconds: 48 * 3600),
        ControlledSubpathRule(target: .orcaStepOutput, anchor: .applicationSupport, allowsDirectory: false, allowsRegularFile: true, trashOnly: true, allowsArchivedJSONL: false, minimumAgeSeconds: 48 * 3600),
        ControlledSubpathRule(target: .codexPastYearLog, anchor: .libraryLogs, allowsDirectory: true, allowsRegularFile: false, trashOnly: true, allowsArchivedJSONL: false, minimumAgeSeconds: 48 * 3600),
        ControlledSubpathRule(target: .codexSparkleCache, anchor: .libraryCaches, allowsDirectory: true, allowsRegularFile: false, trashOnly: true, allowsArchivedJSONL: false, minimumAgeSeconds: 48 * 3600),
        ControlledSubpathRule(target: .codexDaemonRelease, anchor: .home, allowsDirectory: true, allowsRegularFile: false, trashOnly: true, allowsArchivedJSONL: false, minimumAgeSeconds: 48 * 3600),
        // Sole opt-in exception allowing `.jsonl` session archives (Trash-only, default unchecked, 48h recursive mtime guard).
        // `.db`, `.sqlite`, `.sqlite-wal`, and `.sqlite-shm` remain 100% forbidden even here.
        ControlledSubpathRule(target: .codexArchivedSessions, anchor: .home, allowsDirectory: true, allowsRegularFile: false, trashOnly: true, allowsArchivedJSONL: true, minimumAgeSeconds: 48 * 3600),
        ControlledSubpathRule(target: .larkShellUpdateNoindex, anchor: .applicationSupport, allowsDirectory: true, allowsRegularFile: false, trashOnly: true, allowsArchivedJSONL: false, minimumAgeSeconds: 48 * 3600),
        ControlledSubpathRule(target: .larkShellUpdateDownloading, anchor: .applicationSupport, allowsDirectory: true, allowsRegularFile: false, trashOnly: true, allowsArchivedJSONL: false, minimumAgeSeconds: 48 * 3600),
        ControlledSubpathRule(target: .larkInternationalUpdateNoindex, anchor: .applicationSupport, allowsDirectory: true, allowsRegularFile: false, trashOnly: true, allowsArchivedJSONL: false, minimumAgeSeconds: 48 * 3600),
        ControlledSubpathRule(target: .larkInternationalUpdateDownloading, anchor: .applicationSupport, allowsDirectory: true, allowsRegularFile: false, trashOnly: true, allowsArchivedJSONL: false, minimumAgeSeconds: 48 * 3600),
        ControlledSubpathRule(target: .dockerInstallInProgress, anchor: .applicationSupport, allowsDirectory: true, allowsRegularFile: false, trashOnly: true, allowsArchivedJSONL: false, minimumAgeSeconds: 24 * 3600),
    ]

    private static let rulesByTarget: [ControlledSubpathTarget: ControlledSubpathRule] = Dictionary(
        uniqueKeysWithValues: controlledSubpathRules.map { ($0.target, $0) }
    )

    /// Matches a path purely against the controlled subpath grammar without opening the target.
    public static func matchingControlledRule(
        for rawPath: String,
        home: String,
        support: String,
        now: Date = Date()
    ) -> ControlledSubpathRule? {
        let cleanHome = Scanner.canonicalFresh(home)
        let cleanSupport = Scanner.canonicalFresh(support)
        guard let normalized = normalizeControlledPath(rawPath, home: home, cleanHome: cleanHome) else {
            return nil
        }
        if normalized == cleanSupport || isInsideRoot(normalized, root: cleanSupport) || isInsideRoot(cleanSupport, root: normalized) {
            return nil
        }
        return matchRule(normalizedPath: normalized, cleanHome: cleanHome, now: now)
    }

    /// Validates a controlled subpath candidate against the whitelist, extension hard-deny,
    /// `O_NOFOLLOW` symlink ancestor walk from `home`, and same-device checks.
    public static func validateControlledSubpath(
        _ rawPath: String,
        home: String,
        support: String,
        expectedTarget: ControlledSubpathTarget? = nil,
        now: Date = Date()
    ) -> Result<ControlledSubpathRule, ControlledSubpathRejection> {
        validateControlledSubpath(
            rawPath,
            home: home,
            support: support,
            expectedTarget: expectedTarget,
            now: now,
            deviceComparator: ==
        )
    }

    static func validateControlledSubpath(
        _ rawPath: String,
        home: String,
        support: String,
        expectedTarget: ControlledSubpathTarget? = nil,
        now: Date = Date(),
        deviceComparator: (dev_t, dev_t) -> Bool
    ) -> Result<ControlledSubpathRule, ControlledSubpathRejection> {
        let cleanHome = Scanner.canonicalFresh(home)
        let cleanSupport = Scanner.canonicalFresh(support)
        guard !cleanHome.isEmpty,
              let normalized = normalizeControlledPath(rawPath, home: home, cleanHome: cleanHome) else {
            return .failure(.invalidPath)
        }
        if normalized == cleanSupport || isInsideRoot(normalized, root: cleanSupport) || isInsideRoot(cleanSupport, root: normalized) {
            return .failure(.insideProtectedSupport)
        }
        guard let rule = matchRule(normalizedPath: normalized, cleanHome: cleanHome, now: now) else {
            return .failure(.notWhitelisted)
        }
        if let expectedTarget, rule.target != expectedTarget {
            return .failure(.notWhitelisted)
        }
        if hasDeniedAgentExtension(normalized, allowArchivedJSONL: rule.allowsArchivedJSONL) {
            return .failure(.deniedExtension)
        }
        guard isInsideRoot(normalized, root: cleanHome) else {
            return .failure(.notWhitelisted)
        }
        // Reject any symlink in `cleanHome` itself or its ancestors (without stripping `/private`).
        let homeAncestorCode = Cleaner.verifyNoSymlinkAncestors(of: cleanHome)
        guard homeAncestorCode == 0 else {
            return .failure(homeAncestorCode == ENOENT ? .missing : .symlinkEscape)
        }
        let homeFD = open(cleanHome, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard homeFD >= 0 else {
            let code = errno
            return .failure(code == ENOENT ? .missing : (code == ELOOP || code == ENOTDIR ? .symlinkEscape : .invalidPath))
        }
        defer { close(homeFD) }
        var homeSt = stat()
        guard fstat(homeFD, &homeSt) == 0 else {
            return .failure(.invalidPath)
        }
        let homeDevice = homeSt.st_dev

        let relative = String(normalized.dropFirst(cleanHome.count + 1))
        let components = relative.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard let leaf = components.last, !components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else {
            return .failure(.invalidPath)
        }

        let anchorRoot = rule.anchor.rootPath(home: cleanHome)
        let anchorDepth = anchorRoot == cleanHome ? 0 : String(anchorRoot.dropFirst(cleanHome.count + 1)).split(separator: "/").count
        var anchorDevice = homeDevice

        var dirFD = dup(homeFD)
        guard dirFD >= 0 else { return .failure(.invalidPath) }
        defer { close(dirFD) }

        for (index, comp) in components.dropLast().enumerated() {
            let nextFD = openat(dirFD, comp, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if nextFD < 0 {
                let code = errno
                if code == ENOENT { return .failure(.missing) }
                if code == ELOOP || code == ENOTDIR { return .failure(.symlinkEscape) }
                return .failure(.invalidPath)
            }
            var stepSt = stat()
            guard fstat(nextFD, &stepSt) == 0 else {
                close(nextFD)
                return .failure(.invalidPath)
            }
            guard deviceComparator(homeDevice, stepSt.st_dev) else {
                close(nextFD)
                return .failure(.crossDevice)
            }
            if index + 1 == anchorDepth {
                anchorDevice = stepSt.st_dev
            }
            close(dirFD)
            dirFD = nextFD
        }

        var leafSt = stat()
        if fstatat(dirFD, leaf, &leafSt, AT_SYMLINK_NOFOLLOW) != 0 {
            let code = errno
            if code == ENOENT { return .failure(.missing) }
            if code == ELOOP || code == ENOTDIR { return .failure(.symlinkEscape) }
            return .failure(.invalidPath)
        }
        let fileType = leafSt.st_mode & S_IFMT
        guard fileType != S_IFLNK else {
            return .failure(.symlinkEscape)
        }
        guard deviceComparator(anchorDevice, leafSt.st_dev), deviceComparator(homeDevice, leafSt.st_dev) else {
            return .failure(.crossDevice)
        }
        let isDir = fileType == S_IFDIR
        let isReg = fileType == S_IFREG
        guard (isDir && rule.allowsDirectory) || (isReg && rule.allowsRegularFile) else {
            return .failure(.targetTypeMismatch)
        }
        guard Scanner.canonicalFresh(normalized) == normalized else {
            return .failure(.symlinkEscape)
        }
        return .success(rule)
    }

    /// Normalizes `/tmp/...` or uncanonicalized `home/...` prefixes to `cleanHome/...` while keeping
    /// `/private` intact (never stripping `/private` with `URL.standardizedFileURL`).
    private static func normalizeControlledPath(_ rawPath: String, home: String, cleanHome: String) -> String? {
        guard !rawPath.isEmpty, rawPath.hasPrefix("/"), !rawPath.hasSuffix("/") else { return nil }
        let candidate: String
        if rawPath.hasPrefix(cleanHome + "/") {
            candidate = rawPath
        } else if !home.isEmpty, rawPath.hasPrefix(home + "/") {
            candidate = cleanHome + String(rawPath.dropFirst(home.count))
        } else if cleanHome.hasPrefix("/private/tmp/") || cleanHome.hasPrefix("/private/var/") {
            let macOSAliasHome = String(cleanHome.dropFirst("/private".count))
            if rawPath.hasPrefix(macOSAliasHome + "/") {
                candidate = cleanHome + String(rawPath.dropFirst(macOSAliasHome.count))
            } else {
                return nil
            }
        } else {
            return nil
        }
        let parts = candidate.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
        guard !parts.isEmpty, !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else {
            return nil
        }
        return candidate
    }

    private static func matchRule(normalizedPath: String, cleanHome: String, now: Date) -> ControlledSubpathRule? {
        let appSupport = ControlledSubpathAnchor.applicationSupport.rootPath(home: cleanHome)
        if isInsideRoot(normalizedPath, root: appSupport) {
            let parts = String(normalizedPath.dropFirst(appSupport.count + 1)).split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            if parts == ["LarkShell", "update", "update.noindex"] { return rulesByTarget[.larkShellUpdateNoindex] }
            if parts == ["LarkShell", "update", "update_downloading"] { return rulesByTarget[.larkShellUpdateDownloading] }
            if parts == ["LarkInternational", "update", "update.noindex"] { return rulesByTarget[.larkInternationalUpdateNoindex] }
            if parts == ["LarkInternational", "update", "update_downloading"] { return rulesByTarget[.larkInternationalUpdateDownloading] }
            if parts == ["com.docker.install", "in_progress"] { return rulesByTarget[.dockerInstallInProgress] }
            if parts.count >= 6,
               parts[0] == "orca",
               parts[1] == "agy-sessions",
               isSafeWildcardSegment(parts[2]),
               parts[3] == "brain",
               isSafeWildcardSegment(parts[4]) {
                if parts.count == 6, parts[5] == "scratch" {
                    return rulesByTarget[.orcaScratch]
                }
                if parts.count == 8,
                   parts[5] == ".system_generated",
                   parts[6] == "tasks",
                   isSafeWildcardSegment(parts[7]),
                   parts[7].lowercased().hasSuffix(".log") {
                    return rulesByTarget[.orcaTaskLog]
                }
                if parts.count == 7,
                   parts[5] == "tasks",
                   isSafeWildcardSegment(parts[6]),
                   parts[6].lowercased().hasSuffix(".log") {
                    return rulesByTarget[.orcaTaskLog]
                }
                if parts.count == 9,
                   parts[5] == ".system_generated",
                   parts[6] == "steps",
                   isSafeWildcardSegment(parts[7]),
                   parts[8] == "output.txt" {
                    return rulesByTarget[.orcaStepOutput]
                }
                if parts.count == 8,
                   parts[5] == "steps",
                   isSafeWildcardSegment(parts[6]),
                   parts[7] == "output.txt" {
                    return rulesByTarget[.orcaStepOutput]
                }
            }
            return nil
        }

        let logsRoot = ControlledSubpathAnchor.libraryLogs.rootPath(home: cleanHome)
        if isInsideRoot(normalizedPath, root: logsRoot) {
            let parts = String(normalizedPath.dropFirst(logsRoot.count + 1)).split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            if parts.count == 2,
               parts[0].lowercased() == "com.openai.codex",
               isPastYearDirectory(parts[1], now: now) {
                return rulesByTarget[.codexPastYearLog]
            }
            return nil
        }

        let cachesRoot = ControlledSubpathAnchor.libraryCaches.rootPath(home: cleanHome)
        if isInsideRoot(normalizedPath, root: cachesRoot) {
            let parts = String(normalizedPath.dropFirst(cachesRoot.count + 1)).split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            if parts.count == 2,
               parts[0].lowercased() == "com.openai.codex",
               parts[1].lowercased() == "org.sparkle-project.sparkle" {
                return rulesByTarget[.codexSparkleCache]
            }
            return nil
        }

        if isInsideRoot(normalizedPath, root: cleanHome) {
            let parts = String(normalizedPath.dropFirst(cleanHome.count + 1)).split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            if parts == [".codex", "archived_sessions"] {
                return rulesByTarget[.codexArchivedSessions]
            }
            if parts.count == 5,
               parts[0] == ".codex",
               parts[1] == "packages",
               parts[2] == "app-server-daemon",
               parts[3] == "releases",
               isSafeWildcardSegment(parts[4]) {
                return rulesByTarget[.codexDaemonRelease]
            }
        }
        return nil
    }

    private static func isSafeWildcardSegment(_ segment: String) -> Bool {
        !segment.isEmpty && !segment.hasPrefix(".") && segment != ".." && !segment.contains("/")
    }
}
