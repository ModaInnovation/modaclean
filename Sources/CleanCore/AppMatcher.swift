import Foundation

/// Decides which installed app a Library entry belongs to. Anything uncertain stays unclaimed.
struct AppMatcher {
    struct App {
        var bundleID: String
        /// File name, bundle name, display name, and executable.
        var names: [String]
    }

    /// Folder names that can’t be derived from the bundle ID or the app’s own names. Lowercased.
    private static let aliases: [String: String] = [
        "larkshell": "com.electron.lark",
        "larkinternational": "com.larksuite.larkapp",
        "google/chrome": "com.google.chrome",
        "google/chrome beta": "com.google.chrome.beta",
        "google/chrome dev": "com.google.chrome.dev",
        "google/chrome canary": "com.google.chrome.canary",
        "bravesoftware/brave-browser": "com.brave.browser",
        "docker desktop": "com.docker.docker",
        "com.docker.install": "com.docker.docker",
        "codex": "com.openai.codex",
        "cleanshot": "com.getcleanshot.app",
        "istat menus 7": "com.bjango.istatmenus",
        "istat menus 7 (setapp)": "com.bjango.istatmenus-setapp",
    ]
    /// Folders named after a vendor, holding one folder per product.
    static let vendors: Set<String> = ["Google", "BraveSoftware", "Microsoft", "Adobe"]
    /// Separate products that share a prefix with the stable release.
    private static let channels: Set<String> = ["canary", "beta", "dev", "nightly", "preview", "insiders", "snapshot", "rc", "for"]
    private static let suffixes = [".plist", ".savedstate", ".binarycookies", ".shipit", "-updater", ".helper"]

    private let apps: [App]
    private let byName: [String: [Int]]

    init(_ apps: [App]) {
        self.apps = apps.map { App(bundleID: $0.bundleID.lowercased(), names: $0.names) }
        var byName: [String: [Int]] = [:]
        for (index, app) in apps.enumerated() {
            for name in Set(app.names.map(Self.normalize)) where name.count >= 3 { byName[name, default: []].append(index) }
        }
        self.byName = byName
    }

    /// Indices of the apps that own `entry`, a path relative to its Library folder. Several only when they share a bundle ID or name.
    func owners(of entry: String) -> [Int] { match(entry).owners }

    /// `certain` is false when only the app’s name matches, which another product could share.
    func match(_ entry: String) -> (owners: [Int], certain: Bool) {
        let entry = entry.lowercased()
        // Every Firefox edition keeps its profiles in the same folder.
        if entry == "firefox" {
            let editions = SafetyPolicy.firefoxBundleIDs.map { $0.lowercased() }
            return (indices(editions.contains), true)
        }
        if let id = Self.aliases[entry] {
            let exact = indices { $0 == id }
            return (exact.isEmpty ? indices { Self.withoutStore($0) == id } : exact, true)
        }
        var name = entry.split(separator: "/").last.map(String.init) ?? entry
        let byID = owners(ofIdentifier: name)
        if !byID.isEmpty { return (byID, true) }
        while let suffix = Self.suffixes.first(where: { name.hasSuffix($0) }) { name.removeLast(suffix.count) }
        return (byName[Self.normalize(name)] ?? [], false)
    }

    private func owners(ofIdentifier raw: String) -> [Int] {
        var name = raw
        while let suffix = [".plist", ".savedstate", ".binarycookies"].first(where: { name.hasSuffix($0) }) { name.removeLast(suffix.count) }
        // Group containers start with a ten-character team ID, sometimes followed by “group.”
        let parts = name.split(separator: ".", omittingEmptySubsequences: false)
        if parts.count > 2, parts[0].count == 10, parts[0].allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) { name = parts.dropFirst().joined(separator: ".") }
        if name.hasPrefix("group.") { name.removeFirst(6) }

        func fits(_ id: String) -> Bool { id.contains(".") && Self.belongs(name, to: id) }
        for variant in [{ $0 }, Self.withoutStore] as [(String) -> String] {
            let longest = apps.map { variant($0.bundleID) }.filter(fits).max { $0.count < $1.count }
            if let longest { return indices { variant($0) == longest } }
        }
        return []
    }

    /// True for the bundle ID itself and its helpers, but not for another release channel. Both lowercased.
    static func belongs(_ name: String, to id: String) -> Bool {
        if name == id { return true }
        guard name.hasPrefix(id + ".") else { return false }
        return !channels.contains(name.dropFirst(id.count + 1).split(separator: ".").first.map(String.init) ?? "")
    }

    private func indices(_ matches: (String) -> Bool) -> [Int] { apps.indices.filter { matches(apps[$0].bundleID) } }

    /// Setapp editions add a suffix to the bundle ID but often keep the original folder names.
    private static func withoutStore(_ id: String) -> String { id.hasSuffix("-setapp") ? String(id.dropLast(7)) : id }

    private static func normalize(_ raw: String) -> String { raw.lowercased().filter { $0.isLetter || $0.isNumber } }
}
