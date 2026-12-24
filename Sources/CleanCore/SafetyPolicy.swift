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

    /// Exact cache folder names inside `~/Library/Caches` that must never be touched (stored lowercase).
    public static let deniedCacheExact: Set<String> = [
        "com.apple.bird",
        "com.apple.cloudd",
        "com.apple.nsurlsessiond",
        "cloudkit",
        "geoservices",
        "passkit",
        "com.apple.accountsd",
        "com.apple.akd",
        "com.apple.apsd",
        "com.apple.assistantd",
        "com.apple.containermanagerd",
        "com.apple.finder",
        "com.apple.helpd",
        "com.apple.homed",
        "com.apple.photolibraryd",
        "com.apple.protectedcloudstorage",
        "com.apple.safari.safebrowsing",
        "com.apple.spotlight",
        "com.apple.syncdefaultsd",
        "familycircle",
        "com.modainnovation.modaclean",
        "modaclean",
    ]

    /// Cache folder name prefixes inside `~/Library/Caches` that must never be touched (stored lowercase).
    public static let deniedCachePrefixes: [String] = [
        "com.apple.launchservices",
        "com.apple.cloudkit",
        "com.apple.geoservices",
        "com.apple.passkit",
        "com.apple.iconservices",
        "com.apple.homekit",
        "com.apple.icloud",
        "com.apple.security",
        "com.apple.tcc",
        "com.apple.biome",
        "com.apple.metadata",
        "com.apple.proactive",
        "com.apple.siri",
        "com.apple.triald",
        "com.apple.addressbook",
        "com.apple.calendar",
        "com.apple.mail",
        "com.apple.messages",
        "com.apple.mobilesms",
        "com.apple.notes",
        "com.apple.ams",
        "com.apple.applemediaservices",
        "com.apple.amplibrary",
        "com.apple.ap.",
        "com.apple.appleaccount",
        "com.apple.appstore",
        "com.apple.askpermission",
        "com.apple.assistant_",
        "com.apple.authenticationservices",
        "com.apple.betaenrollment",
        "com.apple.cache_delete",
        "com.apple.cloudtelemetry",
        "com.apple.commerce",
        "com.apple.ctcategories",
        "com.apple.devicecheck",
        "com.apple.dictionaryservices",
        "com.apple.duetexpert",
        "com.apple.e5rt",
        "com.apple.family",
        "com.apple.featureaccess",
        "com.apple.feedbacklogger",
        "com.apple.fileprovider",
        "com.apple.findmy",
        "com.apple.frauddefense",
        "com.apple.gamed",
        "com.apple.geoanalytics",
        "com.apple.itunes",
        "com.apple.managedappdistribution",
        "com.apple.nbagent",
        "com.apple.newdeviceoutreach",
        "com.apple.parsecd",
        "com.apple.setupassistant",
        "com.apple.softwareupdate",
        "com.apple.storekit",
        "com.apple.systemprofiler",
        "com.apple.tipsd",
        "com.apple.videoconference",
        "com.apple.visualintelligence",
        "com.apple.xprotect",
        "com.modainnovation.modaclean",
    ]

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

        if canonicalPath == "/" { return true }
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
            if let first = relative.split(separator: "/").first, isDeniedCacheName(String(first)) {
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
        if canonicalPath.isEmpty || canonicalPath == "/" { return true }
        for root in forbiddenSystemRoots where root != "/" {
            if canonicalPath == root { return true }
            if root != "/Volumes", isInsideRoot(canonicalPath, root: root) {
                return true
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
