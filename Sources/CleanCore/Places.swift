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

    static func caches(home: String) -> [Cache] {
        [
            Cache(path: "Library/Caches/go-build", label: "Go"),
            Cache(path: "go/pkg/mod", label: "Go modules", costly: true),
            Cache(path: ".bun/install/cache", label: "Bun"),
            Cache(path: ".npm/_cacache", label: "npm"),
            Cache(path: "Library/pnpm/store", label: "pnpm", costly: true),
            Cache(path: "Library/Caches/pnpm", label: "pnpm metadata"),
            Cache(path: "Library/Caches/Yarn", label: "Yarn"),
            Cache(path: "Library/Caches/pip", label: "pip"),
            Cache(path: ".cache/uv", label: "uv"),
            Cache(path: ".cargo/registry", label: "Cargo"),
            Cache(path: ".gradle/caches", label: "Gradle"),
            Cache(path: "Library/Caches/Homebrew", label: "Homebrew"),
            Cache(path: "Library/Caches/CocoaPods", label: "CocoaPods"),
            Cache(path: "Library/Caches/org.swift.swiftpm", label: "Swift packages"),
            Cache(path: "Library/Developer/Xcode/DerivedData", label: "Xcode DerivedData"),
            Cache(path: "Library/Caches/ms-playwright", label: "Playwright browsers", costly: true),
            Cache(path: ".cache/huggingface", label: "Hugging Face models", costly: true),
        ].map { Cache(path: home + "/" + $0.path, label: $0.label, costly: $0.costly) }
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
