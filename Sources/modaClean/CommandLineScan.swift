import CleanCore
import Foundation

/// Read-only CLI entry point:
/// `modaClean scan [--mode dev|mac] [--folder <path>] [--large-min-mb <n>] [--json] [--all]`
func runCommandLineScan(_ arguments: [String]) {
    var options = ScanOptions()
    options.includeProtected = arguments.contains("--all")
    let outputJSON = arguments.contains("--json")
    var support = Cleaner.defaultSupport

    #if DEBUG
    if let folder = ProcessInfo.processInfo.environment["MODACLEAN_SANDBOX"].map(URL.init(fileURLWithPath:)) {
        options.home = folder.appendingPathComponent("home").path
        options.temporaryRoots = [folder.appendingPathComponent("tmp").path]
        options.userTemporary = nil
        support = folder.appendingPathComponent("support")
    }
    #endif

    var mode: CleanMode = .devAI
    var customFolder: String?
    var index = 1
    while index < arguments.count {
        let arg = arguments[index]
        switch arg {
        case "--json", "--all":
            break
        case "--mode":
            index += 1
            guard index < arguments.count else {
                fputs("Missing value for --mode (expected dev or mac)\n", stderr)
                exit(1)
            }
            switch arguments[index].lowercased() {
            case "dev", "devai": mode = .devAI
            case "mac": mode = .mac
            default:
                fputs("Invalid --mode '\(arguments[index])' (expected dev or mac)\n", stderr)
                exit(1)
            }
        case "--folder":
            index += 1
            guard index < arguments.count else {
                fputs("Missing value for --folder\n", stderr)
                exit(1)
            }
            customFolder = arguments[index]
        case "--large-min-mb":
            index += 1
            guard index < arguments.count, let mb = Int64(arguments[index]), mb > 0 else {
                fputs("Invalid value for --large-min-mb (expected positive integer)\n", stderr)
                exit(1)
            }
            options.largeMinBytes = mb * 1_000_000
        default:
            fputs("Unknown argument: \(arg)\n", stderr)
            exit(1)
        }
        index += 1
    }

    func writeJSON<T: Encodable>(_ value: T) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        FileHandle.standardOutput.write((try? encoder.encode(value)) ?? Data())
    }
    func format(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }

    if let customFolder {
        do {
            guard let result = try CustomFolderScanner(roots: [customFolder], options: options, support: support).run() else { exit(1) }
            if outputJSON {
                writeJSON(result)
                return
            }
            print(String(format: "%.1f s, %d files, %d folders, %d projects", result.stats.seconds, result.stats.files, result.stats.directories, result.stats.projects))
            for item in result.items.prefix(20) {
                print("  \(format(item.size))  \(item.kind.rawValue)  \(item.verdict?.rawValue ?? "nil")  \(item.path)")
            }
            return
        } catch {
            fputs("Custom folder scan refused: \(error)\n", stderr)
            exit(1)
        }
    }

    if mode == .mac {
        let started = DispatchTime.now()
        guard let junkOut = MacJunkScanner(options: options, support: support).run(),
              let large = LargeFileScanner(options: options, support: support).run() else {
            exit(1)
        }
        var combinedStats = ScanStats()
        combinedStats.files = junkOut.result.stats.files + large.stats.files
        combinedStats.directories = junkOut.result.stats.directories + large.stats.directories
        combinedStats.unreadable = junkOut.result.stats.unreadable + large.stats.unreadable
        combinedStats.seconds = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1e9
        let skipped = Array(Set(junkOut.result.skippedFolders + large.skippedFolders)).sorted()
        let result = MacScanResult(
            junk: junkOut.result,
            large: large,
            trashUnreadable: junkOut.trashUnreadable,
            stats: combinedStats,
            skippedFolders: skipped
        )
        if outputJSON {
            writeJSON(result)
            return
        }
        print(String(format: "Mac mode: %.1f s, %d files, %d folders (trashUnreadable=%@)", combinedStats.seconds, combinedStats.files, combinedStats.directories, junkOut.trashUnreadable ? "true" : "false"))
        for verdict in Verdict.allCases {
            let items = junkOut.result.items.filter { $0.verdict == verdict }
            let total = items.reduce(Int64(0)) { $0 + $1.freed }
            print("\njunk/\(verdict.rawValue)  \(items.count) items, \(format(total))")
            for item in items.sorted(by: { $0.freed > $1.freed }).prefix(12) {
                print("  \(format(item.freed))  \(item.kind.rawValue)  \(item.path)  \(item.reasons.map { "\($0)" }.joined(separator: " "))")
            }
        }
        print("\nlargeFiles  \(large.items.count) items, \(format(large.items.reduce(0) { $0 + $1.size }))")
        for item in large.items.prefix(12) {
            print("  \(format(item.size))  \(item.fileKind?.rawValue ?? "other")  \(item.path)")
        }
        if !skipped.isEmpty {
            print("\nskippedFolders: \(skipped.joined(separator: ", "))")
        }
        return
    }

    guard let result = CleanCore.Scanner(options: options).run() else { exit(1) }
    if outputJSON {
        writeJSON(result)
        return
    }
    let stats = result.stats
    print(String(format: "%.1f 秒，%d 个文件，%d 个目录，%d 个项目", stats.seconds, stats.files, stats.directories, stats.projects))
    for verdict in Verdict.allCases {
        let items = result.items.filter { $0.verdict == verdict }
        print("\n\(verdict.rawValue)  \(items.count) 项，可释放 \(format(result.reclaimable(Set(items.map(\.id)))))")
        for item in items.sorted(by: { $0.freed > $1.freed }).prefix(12) {
            print("  \(format(item.freed))  \(item.kind.rawValue)  \(item.path)  \(item.reasons.map { "\($0)" }.joined(separator: " "))")
        }
    }
}
