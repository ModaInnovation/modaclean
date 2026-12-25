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
}
