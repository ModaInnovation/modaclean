import CleanCore
import Foundation
import ModaAppCore
import ModaPermissions

func combineMacScan(junkOut: (result: ScanResult, trashUnreadable: Bool), large: ScanResult, seconds: Double) -> MacScanResult {
    let dedupedLarge = MacScanResult.deduplicatingLarge(large, against: junkOut.result)
    var combinedStats = ScanStats()
    combinedStats.files = junkOut.result.stats.files + dedupedLarge.stats.files
    combinedStats.directories = junkOut.result.stats.directories + dedupedLarge.stats.directories
    combinedStats.unreadable = junkOut.result.stats.unreadable + dedupedLarge.stats.unreadable
    combinedStats.seconds = seconds
    let skipped = Array(Set(junkOut.result.skippedFolders + dedupedLarge.skippedFolders)).sorted()
    return MacScanResult(
        junk: junkOut.result,
        large: dedupedLarge,
        trashUnreadable: junkOut.trashUnreadable,
        stats: combinedStats,
        skippedFolders: skipped
    )
}

func executeMacScan(options: ScanOptions, support: URL) -> MacScanResult? {
    let started = DispatchTime.now()
    guard let junkOut = MacJunkScanner(options: options, support: support).run(),
          let large = LargeFileScanner(options: options, support: support).run() else {
        return nil
    }
    let seconds = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1e9
    return combineMacScan(junkOut: junkOut, large: large, seconds: seconds)
}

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
        guard let result = executeMacScan(options: options, support: support) else {
            exit(1)
        }
        if outputJSON {
            writeJSON(result)
            return
        }
        print(String(format: "Mac mode: %.1f s, %d files, %d folders (trashUnreadable=%@)", result.stats.seconds, result.stats.files, result.stats.directories, result.trashUnreadable ? "true" : "false"))
        if result.junk.trashReadIssue == .accessDenied, ModaPermissionKind.fullDiskAccess.currentStatus() != .granted {
            print(tr("查看废纸篓需要为运行此命令的应用打开完全磁盘访问权限。请在「\(DiskAccess.path())」中添加该应用，退出并重新打开后再扫描。",
                     "To view Trash, add the app running this command in \(DiskAccess.path()). Quit and reopen it, then scan again."))
        } else if result.trashUnreadable {
            print(tr("未能完整读取废纸篓。请在访达中检查废纸篓后重新扫描。", "Trash couldn’t be read in full. Check it in Finder and scan again."))
        }
        for verdict in Verdict.allCases {
            let items = result.junk.items.filter { $0.verdict == verdict }
            let total = items.reduce(Int64(0)) { $0 + $1.freed }
            print("\njunk/\(verdict.rawValue)  \(items.count) items, \(format(total))")
            for item in items.sorted(by: { $0.freed > $1.freed }).prefix(12) {
                print("  \(format(item.freed))  \(item.kind.rawValue)  \(item.path)  \(item.reasons.map { "\($0)" }.joined(separator: " "))")
            }
        }
        print("\nlargeFiles  \(result.large.items.count) items, \(format(result.large.items.reduce(0) { $0 + $1.size }))")
        for item in result.large.items.prefix(12) {
            print("  \(format(item.size))  \(item.fileKind?.rawValue ?? "other")  \(item.path)")
        }
        if !result.skippedFolders.isEmpty {
            print("\nskippedFolders: \(result.skippedFolders.joined(separator: ", "))")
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
