import CleanCore
import Foundation

// 开发期入口：modaClean scan [--json] [--all]。界面在下一批加入。
let arguments = CommandLine.arguments.dropFirst()
guard arguments.first == "scan" else {
    print("用法：modaClean scan [--json] [--all]\n只读扫描，不会修改或删除任何文件。--all 包括桌面、文稿和下载。")
    exit(arguments.isEmpty ? 0 : 2)
}
var options = ScanOptions()
options.includeProtected = arguments.contains("--all")
guard let result = Scanner(options: options).run() else { exit(1) }

if arguments.contains("--json") {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    encoder.dateEncodingStrategy = .iso8601
    FileHandle.standardOutput.write(try encoder.encode(result))
    exit(0)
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
