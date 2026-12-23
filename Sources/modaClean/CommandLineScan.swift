import CleanCore
import Foundation

/// 开发期入口：modaClean scan [--json] [--all]。只读扫描，--all 包括桌面、文稿和下载。
func runCommandLineScan(_ arguments: [String]) {
    var options = ScanOptions()
    options.includeProtected = arguments.contains("--all")
    guard let result = CleanCore.Scanner(options: options).run() else { exit(1) }

    if arguments.contains("--json") {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        FileHandle.standardOutput.write((try? encoder.encode(result)) ?? Data())
        return
    }

    func format(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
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
