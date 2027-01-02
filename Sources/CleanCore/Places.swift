import Darwin
import Foundation

/// 去哪里找、哪些不碰。
enum Places {
    /// 用户目录下不进入的文件夹：系统数据、媒体库和废纸篓。
    static let skippedInHome: Set<String> = ["Library", "Pictures", "Music", "Movies", "Public", "Applications"]
    /// 系统会为这些文件夹单独弹出授权，默认不进入，由用户主动选择。
    static let protected = ["Desktop", "Documents", "Downloads"]
    /// 隐藏目录里只有这些会放项目或工作树，其余是工具自己的数据。
    static let agentFolders: Set<String> = [".codex", ".claude", ".cursor", ".gemini"]
    static let scratchNames: Set<String> = ["scratch", "tmp", "temp"]
    static let packages = [".app", ".photoslibrary", ".bundle", ".framework", ".xcarchive", ".sparsebundle"]

    struct Cache {
        var path: String
        var label: String
        var costly = false
    }

    struct Entry {
        var path: String
        var label: String
        var kind: Kind
        var costly = false
        var sharedModelBlobs = false
    }

    private static let xcodeSingleRoots: [(relative: String, label: String)] = [
        ("Library/Developer/Xcode/UserData/Previews", "Xcode Previews"),
        ("Library/Developer/CoreSimulator/Caches", "CoreSimulator Caches"),
        ("Library/Developer/XCTestDevices", "XCTest Devices"),
    ]
    private static let deviceSupportRoots: [(relative: String, label: String)] = [
        ("Library/Developer/Xcode/iOS DeviceSupport", "iOS DeviceSupport"),
        ("Library/Developer/Xcode/watchOS DeviceSupport", "watchOS DeviceSupport"),
        ("Library/Developer/Xcode/visionOS DeviceSupport", "visionOS DeviceSupport"),
        ("Library/Developer/Xcode/tvOS DeviceSupport", "tvOS DeviceSupport"),
    ]
    private static let xcodeArchivesRoot = "Library/Developer/Xcode/Archives"
    private static let huggingFaceHubRoot = ".cache/huggingface/hub"
    private static let lmStudioRoots = [".lmstudio/models", ".cache/lm-studio/models"]
    private static let ollamaModelsRoot = ".ollama/models"
    private static let pytorchHubRoot = ".cache/torch/hub"
    static let playwrightRoots = ["Library/Caches", ".cache"]
    static let playwrightPrefix = "ms-playwright"

    static func caches(home: String) -> [Cache] {
        [
            Cache(path: "Library/Caches/go-build", label: "Go"),
            Cache(path: "go/pkg/mod", label: "Go modules", costly: true),
            Cache(path: ".cache/go-mod", label: "Go modules (.cache)", costly: true),
            Cache(path: ".bun/install/cache", label: "Bun"),
            Cache(path: ".npm/_cacache", label: "npm"),
            Cache(path: "Library/pnpm/store", label: "pnpm", costly: true),
            Cache(path: "Library/Caches/pnpm", label: "pnpm metadata"),
            Cache(path: "Library/Caches/Yarn", label: "Yarn"),
            Cache(path: "Library/Caches/pip", label: "pip", costly: true),
            Cache(path: "Library/Caches/pypoetry", label: "Poetry", costly: true),
            Cache(path: ".cache/uv", label: "uv"),
            Cache(path: ".cargo/registry", label: "Cargo"),
            Cache(path: ".cargo/git", label: "Cargo git", costly: true),
            Cache(path: ".gradle/caches", label: "Gradle"),
            Cache(path: "Library/Caches/Homebrew", label: "Homebrew"),
            Cache(path: "Library/Caches/CocoaPods", label: "CocoaPods"),
            Cache(path: "Library/Caches/org.swift.swiftpm", label: "Swift packages"),
            Cache(path: "Library/Caches/golangci-lint", label: "golangci-lint"),
            Cache(path: "Library/Caches/node-gyp", label: "node-gyp"),
            Cache(path: "Library/Developer/Xcode/DerivedData", label: "Xcode DerivedData"),
            Cache(path: "Library/Caches/ms-playwright", label: "Playwright browsers", costly: true),
        ].map { Cache(path: home + "/" + $0.path, label: $0.label, costly: $0.costly) }
    }

    static func isPlaywrightCache(path: String, home: String) -> Bool {
        let cleanHome = Scanner.canonical(home)
        for relative in playwrightRoots {
            let root = cleanHome + "/" + relative
            if let parts = relativeComponents(of: path, under: root),
               parts.count == 1,
               parts[0].hasPrefix(playwrightPrefix) {
                return true
            }
        }
        return false
    }

    static func isCostlyCache(path: String, home: String) -> Bool {
        let canonical = Scanner.canonical(path)
        let cleanHome = Scanner.canonical(home)
        if isPlaywrightCache(path: canonical, home: cleanHome) { return true }
        let matched = caches(home: cleanHome).first { Scanner.canonical($0.path) == canonical }
        guard let cache = matched else { return false }
        return cache.costly || access(canonical + "/fuzz", F_OK) == 0 || Identity(canonical + "/fuzz") != nil
    }

    static func huggingFaceDisplayName(_ name: String) -> String? {
        guard name.hasPrefix("models--") else { return nil }
        let remainder = String(name.dropFirst(8))
        guard !remainder.isEmpty else { return nil }
        guard let sep = remainder.range(of: "--") else { return remainder }
        let org = remainder[..<sep.lowerBound]
        let model = remainder[sep.upperBound...]
        guard !org.isEmpty, !model.isEmpty else { return nil }
        return "\(org)/\(model)"
    }

    static func devEntries(home: String) -> [Entry] {
        let cleanHome = Scanner.canonical(home)
        guard let homeDevice = Identity(cleanHome)?.device else { return [] }
        let reader = DirectoryReader()
        var entries: [Entry] = []
        var seen: Set<String> = []

        func append(_ entry: Entry) {
            if seen.insert(entry.path).inserted { entries.append(entry) }
        }

        func safeDir(_ relative: String) -> String? {
            let full = cleanHome + "/" + relative
            guard Cleaner.verifyNoSymlinkAncestors(of: full) == 0,
                  let id = Identity(full), !id.isSymlink, id.isDirectory, id.device == homeDevice,
                  Scanner.canonical(full) == full,
                  SafetyPolicy.isInsideRoot(full, root: cleanHome) else {
                return nil
            }
            return full
        }

        func childEntries(in root: String) -> [(name: String, path: String, isDir: Bool, isFile: Bool)] {
            var found: [(name: String, path: String, isDir: Bool, isFile: Bool)] = []
            _ = reader.read(root) { namePtr, _ in
                let name = String(cString: namePtr)
                guard name != ".", name != "..", !name.hasPrefix(".") else { return }
                let child = root + "/" + name
                guard let id = Identity(child), !id.isSymlink, id.device == homeDevice,
                      id.isDirectory || id.isRegularFile else { return }
                found.append((name, child, id.isDirectory, id.isRegularFile))
            }
            return found.sorted { $0.name < $1.name }
        }

        func stripXCArchive(_ name: String) -> String {
            name.hasSuffix(".xcarchive") ? String(name.dropLast(10)) : name
        }

        for cache in caches(home: cleanHome) {
            let path = cache.path
            guard Cleaner.verifyNoSymlinkAncestors(of: path) == 0,
                  let id = Identity(path), !id.isSymlink, id.isDirectory, id.device == homeDevice,
                  Scanner.canonical(path) == path else { continue }
            append(Entry(path: path, label: cache.label, kind: .cache, costly: cache.costly))
        }

        // Discover `ms-playwright*` siblings (e.g. `ms-playwright-go`) under Library/Caches and .cache.
        // `seen` prevents double-counting `Library/Caches/ms-playwright`.
        for relative in playwrightRoots {
            guard let root = safeDir(relative) else { continue }
            for child in childEntries(in: root) where child.isDir && child.name.hasPrefix(playwrightPrefix) {
                let label = child.name == playwrightPrefix ? "Playwright browsers" : "Playwright (\(child.name))"
                append(Entry(path: child.path, label: label, kind: .cache, costly: true))
            }
        }

        for spec in xcodeSingleRoots {
            if let path = safeDir(spec.relative) {
                append(Entry(path: path, label: spec.label, kind: .xcodeData, costly: true))
            }
        }

        for spec in deviceSupportRoots {
            guard let root = safeDir(spec.relative) else { continue }
            for child in childEntries(in: root) where child.isDir {
                append(Entry(path: child.path, label: "\(spec.label) · \(child.name)", kind: .xcodeData, costly: true))
            }
        }

        if let archivesRoot = safeDir(xcodeArchivesRoot) {
            for child in childEntries(in: archivesRoot) where child.isDir {
                if child.name.hasSuffix(".xcarchive") {
                    append(Entry(path: child.path, label: "Xcode Archive · \(stripXCArchive(child.name))", kind: .xcodeData, costly: true))
                } else {
                    let subEntries = childEntries(in: child.path)
                    let subDirs = subEntries.filter(\.isDir)
                    if !subEntries.contains(where: \.isFile), !subDirs.isEmpty {
                        for sub in subDirs {
                            append(Entry(path: sub.path, label: "Xcode Archive · \(child.name)/\(stripXCArchive(sub.name))", kind: .xcodeData, costly: true))
                        }
                    } else {
                        append(Entry(path: child.path, label: "Xcode Archive · \(child.name)", kind: .xcodeData, costly: true))
                    }
                }
            }
        }

        if let hubRoot = safeDir(huggingFaceHubRoot) {
            for child in childEntries(in: hubRoot) where child.isDir {
                if let display = huggingFaceDisplayName(child.name) {
                    append(Entry(path: child.path, label: display, kind: .aiModel, costly: true))
                }
            }
        }

        for relative in lmStudioRoots {
            guard let root = safeDir(relative) else { continue }
            for child in childEntries(in: root) {
                if child.isFile {
                    append(Entry(path: child.path, label: child.name, kind: .aiModel, costly: true))
                } else if child.isDir {
                    let subEntries = childEntries(in: child.path)
                    let subDirs = subEntries.filter(\.isDir)
                    if !subEntries.contains(where: \.isFile), !subDirs.isEmpty {
                        for sub in subDirs {
                            append(Entry(path: sub.path, label: "\(child.name)/\(sub.name)", kind: .aiModel, costly: true))
                        }
                    } else {
                        append(Entry(path: child.path, label: child.name, kind: .aiModel, costly: true))
                    }
                }
            }
        }

        if let ollama = safeDir(ollamaModelsRoot) {
            append(Entry(path: ollama, label: "Ollama models", kind: .aiModel, costly: true, sharedModelBlobs: true))
        }
        if let torch = safeDir(pytorchHubRoot) {
            append(Entry(path: torch, label: "PyTorch Hub", kind: .aiModel, costly: true))
        }
        return entries
    }

    static func isAllowedDevEntry(path: String, kind: Kind, isDirectory: Bool, isRegularFile: Bool, home: String) -> Bool {
        let cleanHome = Scanner.canonical(home)
        switch kind {
        case .cache:
            return isDirectory && (caches(home: cleanHome).contains { $0.path == path } || isPlaywrightCache(path: path, home: cleanHome))
        case .xcodeData:
            guard isDirectory else { return false }
            if xcodeSingleRoots.contains(where: { cleanHome + "/" + $0.relative == path }) { return true }
            if deviceSupportRoots.contains(where: { relativeComponents(of: path, under: cleanHome + "/" + $0.relative)?.count == 1 }) { return true }
            if let parts = relativeComponents(of: path, under: cleanHome + "/" + xcodeArchivesRoot) {
                return parts.count == 1 || (parts.count == 2 && !parts[0].lowercased().hasSuffix(".xcarchive"))
            }
            return false
        case .aiModel:
            if isDirectory && (path == cleanHome + "/" + ollamaModelsRoot || path == cleanHome + "/" + pytorchHubRoot) {
                return true
            }
            if isDirectory,
               let parts = relativeComponents(of: path, under: cleanHome + "/" + huggingFaceHubRoot),
               parts.count == 1,
               huggingFaceDisplayName(parts[0]) != nil {
                return true
            }
            for relative in lmStudioRoots {
                if let parts = relativeComponents(of: path, under: cleanHome + "/" + relative) {
                    if parts.count == 1 && (isDirectory || isRegularFile) { return true }
                    if parts.count == 2 && isDirectory { return true }
                }
            }
            return false
        default:
            return false
        }
    }

    private static func relativeComponents(of path: String, under root: String) -> [String]? {
        guard SafetyPolicy.isInsideRoot(path, root: root) else { return nil }
        let parts = String(path.dropFirst(root.count + 1)).split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !parts.isEmpty, !parts.contains(where: { $0.isEmpty || $0.hasPrefix(".") }) else { return nil }
        return parts
    }

    /// 名字不够作证，旁边必须有能重新生成它的项目文件。
    static func isArtifact(_ name: String, markers: Markers) -> Bool {
        switch name {
        case "node_modules", ".next", ".nuxt", ".turbo", ".svelte-kit", ".parcel-cache": markers.contains(.node)
        case "target": markers.contains(.cargo)
        case ".build": markers.contains(.swift)
        case ".venv", "venv": markers.contains(.python)
        case ".gradle": markers.contains(.gradle)
        default: false
        }
    }

    /// 系统临时目录里还有正在运行的应用的数据，只认得出名字的才处理。
    static func isKnownTemporary(_ name: String) -> Bool {
        ["go-build", "bunx-", "TemporaryDirectory.", "tmp."].contains(where: name.hasPrefix)
    }

    static func isToolLeftover(_ name: String) -> Bool {
        name.hasPrefix("go-build") || name.hasPrefix("bunx-")
    }
}

struct Markers: OptionSet {
    let rawValue: Int
    static let node = Markers(rawValue: 1)
    static let cargo = Markers(rawValue: 2)
    static let swift = Markers(rawValue: 4)
    static let python = Markers(rawValue: 8)
    static let gradle = Markers(rawValue: 16)

    init(rawValue: Int) { self.rawValue = rawValue }

    init(file name: UnsafePointer<CChar>) {
        // 每个文件都会走到这里，先看首字母，避免逐个建字符串。
        switch UInt8(bitPattern: name.pointee) {
        case UInt8(ascii: "p"): self = strcmp(name, "package.json") == 0 ? .node : strcmp(name, "pyproject.toml") == 0 ? .python : []
        case UInt8(ascii: "C"): self = strcmp(name, "Cargo.toml") == 0 ? .cargo : []
        case UInt8(ascii: "P"): self = strcmp(name, "Package.swift") == 0 ? .swift : []
        case UInt8(ascii: "r"): self = strcmp(name, "requirements.txt") == 0 ? .python : []
        case UInt8(ascii: "s"): self = strcmp(name, "setup.py") == 0 ? .python : []
        case UInt8(ascii: "b"): self = strncmp(name, "build.gradle", 12) == 0 ? .gradle : []
        default: self = []
        }
    }
}
