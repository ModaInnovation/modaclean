import Darwin
import Foundation

/// Output returned by an injected or process-backed read-only command execution.
public struct CommandOutput: Equatable, Sendable {
    public var exitCode: Int32
    public var stdout: String
    public var stderr: String
    public var timedOut: Bool
    public var notFound: Bool

    public init(
        exitCode: Int32 = 0,
        stdout: String = "",
        stderr: String = "",
        timedOut: Bool = false,
        notFound: Bool = false
    ) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
        self.timedOut = timedOut
        self.notFound = notFound
    }
}

public typealias CommandRunner = @Sendable (_ executable: String, _ arguments: [String], _ timeout: TimeInterval) -> CommandOutput

/// Runs a fixed executable directly (never via a shell) with strict timeout and zombie reaping.
public enum ProcessCommandRunner {
    public static func run(executable: String, arguments: [String], timeout: TimeInterval = 3.0) -> CommandOutput {
        guard FileManager.default.isExecutableFile(atPath: executable) else {
            return CommandOutput(exitCode: -1, stdout: "", stderr: "", timedOut: false, notFound: true)
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice

        var env = ProcessInfo.processInfo.environment
        let binDir = (executable as NSString).deletingLastPathComponent
        let currentPath = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        let pathParts = currentPath.split(separator: ":").map(String.init)
        if !binDir.isEmpty && !pathParts.contains(binDir) {
            env["PATH"] = "\(binDir):\(currentPath)"
        }
        process.environment = env

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let exitSemaphore = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in
            exitSemaphore.signal()
        }

        do {
            try process.run()
        } catch {
            process.terminationHandler = nil
            return CommandOutput(exitCode: -1, stdout: "", stderr: error.localizedDescription, timedOut: false, notFound: false)
        }

        final class DataBox: @unchecked Sendable {
            private let lock = NSLock()
            private var data = Data()
            func set(_ value: Data) { lock.withLock { data = value } }
            func get() -> Data { lock.withLock { data } }
        }

        let outBox = DataBox()
        let errBox = DataBox()
        let drainGroup = DispatchGroup()

        drainGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            outBox.set(stdoutPipe.fileHandleForReading.readDataToEndOfFile())
            drainGroup.leave()
        }
        drainGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            errBox.set(stderrPipe.fileHandleForReading.readDataToEndOfFile())
            drainGroup.leave()
        }

        let clampedTimeout = max(0.05, timeout)
        if exitSemaphore.wait(timeout: .now() + clampedTimeout) == .timedOut {
            let pid = process.processIdentifier
            process.terminate()
            if exitSemaphore.wait(timeout: .now() + 0.2) == .timedOut {
                kill(pid, SIGKILL)
                _ = exitSemaphore.wait(timeout: .now() + 0.2)
            }
            _ = drainGroup.wait(timeout: .now() + 0.2)
            return CommandOutput(
                exitCode: -1,
                stdout: String(decoding: outBox.get(), as: UTF8.self),
                stderr: String(decoding: errBox.get(), as: UTF8.self),
                timedOut: true,
                notFound: false
            )
        }

        _ = drainGroup.wait(timeout: .now() + 0.5)
        return CommandOutput(
            exitCode: process.terminationStatus,
            stdout: String(decoding: outBox.get(), as: UTF8.self),
            stderr: String(decoding: errBox.get(), as: UTF8.self),
            timedOut: false,
            notFound: false
        )
    }
}

// MARK: - Docker Models & Parser

public enum DockerDFCategory: String, Codable, CaseIterable, Sendable {
    case images
    case containers
    case volumes
    case buildCache
}

public struct DockerDFEntry: Codable, Equatable, Identifiable, Sendable {
    public var category: DockerDFCategory
    public var totalCount: Int
    public var activeCount: Int
    public var sizeBytes: Int64
    public var reclaimableBytes: Int64
    public var reclaimablePercent: Int?

    public var id: DockerDFCategory { category }

    public init(
        category: DockerDFCategory,
        totalCount: Int,
        activeCount: Int,
        sizeBytes: Int64,
        reclaimableBytes: Int64,
        reclaimablePercent: Int? = nil
    ) {
        self.category = category
        self.totalCount = totalCount
        self.activeCount = activeCount
        self.sizeBytes = sizeBytes
        self.reclaimableBytes = reclaimableBytes
        self.reclaimablePercent = reclaimablePercent
    }
}

public struct DockerVMDisk: Codable, Equatable, Identifiable, Sendable {
    public enum Runtime: String, Codable, Sendable {
        case dockerDesktop
        case orbStack
        case colima
    }

    public var runtime: Runtime
    public var label: String
    public var path: String
    /// Actual allocated blocks on APFS (accurate for sparse VM disk images).
    public var allocatedBytes: Int64
    /// Logical maximum / apparent size reported by `lstat`.
    public var logicalBytes: Int64

    public var id: String { path }

    public init(runtime: Runtime, label: String, path: String, allocatedBytes: Int64, logicalBytes: Int64) {
        self.runtime = runtime
        self.label = label
        self.path = path
        self.allocatedBytes = allocatedBytes
        self.logicalBytes = logicalBytes
    }
}

public struct DockerDanglingVolume: Codable, Equatable, Identifiable, Sendable {
    public var name: String
    public var isAnonymous: Bool
    public var sizeBytes: Int64?

    public var id: String { name }

    public init(name: String, isAnonymous: Bool? = nil, sizeBytes: Int64? = nil) {
        self.name = name
        self.isAnonymous = isAnonymous ?? DockerVolumeBreakdown.isAnonymousVolumeName(name)
        self.sizeBytes = sizeBytes
    }
}

public struct DockerVolumeBreakdown: Codable, Equatable, Sendable {
    public static let anonymousNameRegex = "^[0-9a-f]{64}$"
    public static let safeAnonymousVolumeCleanupCommand = #"docker volume ls -qf dangling=true | grep -E '^[0-9a-f]{64}$' | while IFS= read -r v; do docker volume rm "$v"; done"#

    public var anonymous: [DockerDanglingVolume]
    public var namedProtected: [DockerDanglingVolume]

    public init(anonymous: [DockerDanglingVolume] = [], namedProtected: [DockerDanglingVolume] = []) {
        self.anonymous = anonymous
        self.namedProtected = namedProtected
    }

    public var anonymousCount: Int { anonymous.count }
    public var namedProtectedCount: Int { namedProtected.count }
    public var totalDanglingCount: Int { anonymous.count + namedProtected.count }

    public var anonymousKnownSizeBytes: Int64? {
        Self.knownSizeTotal(anonymous)
    }

    public var namedProtectedKnownSizeBytes: Int64? {
        Self.knownSizeTotal(namedProtected)
    }

    public var hasCompleteAnonymousSizes: Bool {
        anonymous.isEmpty || anonymous.allSatisfy { $0.sizeBytes != nil }
    }

    public var hasCompleteNamedSizes: Bool {
        namedProtected.isEmpty || namedProtected.allSatisfy { $0.sizeBytes != nil }
    }

    /// Returns the macOS-portable anonymous-only cleanup command, or `nil` when there are 0 anonymous volumes.
    public var safeAnonymousCleanupCommand: String? {
        anonymous.isEmpty ? nil : Self.safeAnonymousVolumeCleanupCommand
    }

    private static func knownSizeTotal(_ volumes: [DockerDanglingVolume]) -> Int64? {
        guard !volumes.isEmpty else { return 0 }
        let known = volumes.compactMap(\.sizeBytes)
        guard !known.isEmpty else { return nil }
        return known.reduce(0, +)
    }

    /// Exact `^[0-9a-f]{64}$` check with no trailing-newline loophole.
    public static func isAnonymousVolumeName(_ name: String) -> Bool {
        guard name.utf8.count == 64 else { return false }
        return name.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }
    }

    public static func classify(danglingVolumeNames: [String], sizesByName: [String: Int64] = [:]) -> DockerVolumeBreakdown {
        var seen: Set<String> = []
        var anonymous: [DockerDanglingVolume] = []
        var named: [DockerDanglingVolume] = []

        for raw in danglingVolumeNames {
            let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, seen.insert(name).inserted else { continue }
            let volume = DockerDanglingVolume(
                name: name,
                isAnonymous: isAnonymousVolumeName(name),
                sizeBytes: sizesByName[name]
            )
            if volume.isAnonymous {
                anonymous.append(volume)
            } else {
                named.append(volume)
            }
        }

        let order: (DockerDanglingVolume, DockerDanglingVolume) -> Bool = { lhs, rhs in
            switch (lhs.sizeBytes, rhs.sizeBytes) {
            case let (l?, r?) where l != r: return l > r
            case (.some, .none): return true
            case (.none, .some): return false
            default: return lhs.name < rhs.name
            }
        }
        return DockerVolumeBreakdown(
            anonymous: anonymous.sorted(by: order),
            namedProtected: named.sorted(by: order)
        )
    }

    private struct RawVolumeLine: Decodable {
        let name: String?

        enum CodingKeys: String, CodingKey {
            case name = "Name"
        }
    }

    /// Parses `docker volume ls --filter dangling=true` output (quiet names, `--format '{{.Name}}'`, JSON lines, or tabular output).
    /// JSON lines without a `"Name"` field are ignored so unrelated mock payloads are never treated as volume names.
    public static func parseDanglingVolumeNames(_ output: String) -> [String] {
        let lines = output
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return [] }

        let decoder = JSONDecoder()
        let separator = try? NSRegularExpression(pattern: "\\s{2,}")
        var volumeColumnIndex: Int?
        var names: [String] = []

        for line in lines {
            if line.hasPrefix("{") {
                guard let data = line.data(using: .utf8),
                      let raw = try? decoder.decode(RawVolumeLine.self, from: data),
                      let name = raw.name?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !name.isEmpty else { continue }
                names.append(name)
                continue
            }

            if let separator {
                let range = NSRange(line.startIndex..., in: line)
                let replaced = separator.stringByReplacingMatches(in: line, range: range, withTemplate: "\t")
                let columns = replaced.split(separator: "\t").map { $0.trimmingCharacters(in: .whitespaces) }
                if columns.count >= 2 {
                    let upper = columns.map { $0.uppercased() }
                    if volumeColumnIndex == nil,
                       upper.contains("DRIVER"),
                       let idx = upper.firstIndex(of: "VOLUME NAME") {
                        volumeColumnIndex = idx
                        continue
                    }
                    if let idx = volumeColumnIndex, idx < columns.count {
                        if !columns[idx].isEmpty { names.append(columns[idx]) }
                        continue
                    }
                }
            }

            names.append(line)
        }
        return names
    }
}

public struct DockerImageEntry: Codable, Equatable, Identifiable, Sendable {
    public enum Classification: String, Codable, Sendable {
        case active
        case dangling
        case unusedTagged
    }

    public var repository: String
    public var tag: String
    public var imageID: String
    public var sizeBytes: Int64
    public var sharedSizeBytes: Int64
    public var uniqueSizeBytes: Int64
    public var containerCount: Int

    public var id: String {
        imageID.isEmpty ? "\(repository):\(tag)" : "\(imageID):\(repository):\(tag)"
    }

    public var isDangling: Bool {
        repository == "<none>" && tag == "<none>"
    }

    public var classification: Classification {
        if containerCount > 0 { return .active }
        return isDangling ? .dangling : .unusedTagged
    }

    public var displayName: String {
        if isDangling { return "<none>:<none>" }
        if tag.isEmpty || tag == "<none>" { return repository }
        return "\(repository):\(tag)"
    }

    public init(
        repository: String,
        tag: String,
        imageID: String,
        sizeBytes: Int64,
        sharedSizeBytes: Int64 = 0,
        uniqueSizeBytes: Int64 = 0,
        containerCount: Int = 0
    ) {
        self.repository = repository
        self.tag = tag
        self.imageID = imageID
        self.sizeBytes = sizeBytes
        self.sharedSizeBytes = sharedSizeBytes
        self.uniqueSizeBytes = uniqueSizeBytes
        self.containerCount = containerCount
    }
}

public struct DockerImageBreakdown: Codable, Equatable, Sendable {
    public var activeCount: Int
    public var activeSizeBytes: Int64
    public var danglingCount: Int
    public var danglingSizeBytes: Int64
    public var danglingUniqueSizeBytes: Int64
    public var unusedTaggedCount: Int
    public var unusedTaggedSizeBytes: Int64
    public var unusedTaggedUniqueSizeBytes: Int64
    public var unusedTaggedSamples: [String]

    public var totalCount: Int {
        activeCount + danglingCount + unusedTaggedCount
    }

    public init(
        activeCount: Int = 0,
        activeSizeBytes: Int64 = 0,
        danglingCount: Int = 0,
        danglingSizeBytes: Int64 = 0,
        danglingUniqueSizeBytes: Int64 = 0,
        unusedTaggedCount: Int = 0,
        unusedTaggedSizeBytes: Int64 = 0,
        unusedTaggedUniqueSizeBytes: Int64 = 0,
        unusedTaggedSamples: [String] = []
    ) {
        self.activeCount = activeCount
        self.activeSizeBytes = activeSizeBytes
        self.danglingCount = danglingCount
        self.danglingSizeBytes = danglingSizeBytes
        self.danglingUniqueSizeBytes = danglingUniqueSizeBytes
        self.unusedTaggedCount = unusedTaggedCount
        self.unusedTaggedSizeBytes = unusedTaggedSizeBytes
        self.unusedTaggedUniqueSizeBytes = unusedTaggedUniqueSizeBytes
        self.unusedTaggedSamples = unusedTaggedSamples
    }

    public static func from(entries: [DockerImageEntry]) -> DockerImageBreakdown {
        var breakdown = DockerImageBreakdown()
        var unusedTagged: [DockerImageEntry] = []

        for entry in entries {
            switch entry.classification {
            case .active:
                breakdown.activeCount += 1
                breakdown.activeSizeBytes += entry.sizeBytes
            case .dangling:
                breakdown.danglingCount += 1
                breakdown.danglingSizeBytes += entry.sizeBytes
                breakdown.danglingUniqueSizeBytes += entry.uniqueSizeBytes
            case .unusedTagged:
                breakdown.unusedTaggedCount += 1
                breakdown.unusedTaggedSizeBytes += entry.sizeBytes
                breakdown.unusedTaggedUniqueSizeBytes += entry.uniqueSizeBytes
                unusedTagged.append(entry)
            }
        }

        let sortedUnused = unusedTagged.sorted {
            if $0.sizeBytes != $1.sizeBytes { return $0.sizeBytes > $1.sizeBytes }
            return $0.displayName < $1.displayName
        }
        var seen: Set<String> = []
        breakdown.unusedTaggedSamples = sortedUnused.compactMap { entry in
            let name = entry.displayName
            return seen.insert(name).inserted ? name : nil
        }.prefix(5).map { $0 }
        return breakdown
    }
}

public struct DockerVerboseDF: Equatable, Sendable {
    public var images: [DockerImageEntry]
    public var hasImagesSection: Bool
    public var volumeSizesByName: [String: Int64]
    public var unlinkedVolumeNames: [String]
    public var hasVolumesSection: Bool

    public init(
        images: [DockerImageEntry] = [],
        hasImagesSection: Bool = false,
        volumeSizesByName: [String: Int64] = [:],
        unlinkedVolumeNames: [String] = [],
        hasVolumesSection: Bool = false
    ) {
        self.images = images
        self.hasImagesSection = hasImagesSection
        self.volumeSizesByName = volumeSizesByName
        self.unlinkedVolumeNames = unlinkedVolumeNames
        self.hasVolumesSection = hasVolumesSection
    }
}

public struct DockerInventory: Codable, Equatable, Sendable {
    public enum Status: Codable, Equatable, Sendable {
        case available
        case daemonStopped
        case notInstalled
        case timedOut
        case error(String)
    }

    public var status: Status
    public var entries: [DockerDFEntry]
    public var vmDisks: [DockerVMDisk]
    public var vmDisksNeedFullDiskAccess: Bool
    public var volumeBreakdown: DockerVolumeBreakdown?
    public var imageBreakdown: DockerImageBreakdown?

    public init(
        status: Status,
        entries: [DockerDFEntry] = [],
        vmDisks: [DockerVMDisk] = [],
        vmDisksNeedFullDiskAccess: Bool = false,
        volumeBreakdown: DockerVolumeBreakdown? = nil,
        imageBreakdown: DockerImageBreakdown? = nil
    ) {
        self.status = status
        self.entries = entries
        self.vmDisks = vmDisks
        self.vmDisksNeedFullDiskAccess = vmDisksNeedFullDiskAccess
        self.volumeBreakdown = volumeBreakdown
        self.imageBreakdown = imageBreakdown
    }

    public var totalSizeBytes: Int64 { entries.reduce(0) { $0 + $1.sizeBytes } }
    public var totalReclaimableBytes: Int64 { entries.reduce(0) { $0 + $1.reclaimableBytes } }
    public var totalVMDiskBytes: Int64 { vmDisks.reduce(0) { $0 + $1.allocatedBytes } }

    private struct RawDFLine: Decodable {
        let type: String?
        let totalCount: String?
        let active: String?
        let size: String?
        let reclaimable: String?

        enum CodingKeys: String, CodingKey {
            case type = "Type"
            case totalCount = "TotalCount"
            case active = "Active"
            case size = "Size"
            case reclaimable = "Reclaimable"
        }
    }

    /// Parses either `docker system df --format '{{json .}}'` NDJSON or plain tabular output.
    public static func parseSystemDF(_ output: String) -> [DockerDFEntry] {
        let lines = output
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return [] }

        var parsed: [DockerDFEntry] = []
        let decoder = JSONDecoder()

        for line in lines where line.hasPrefix("{") {
            guard let data = line.data(using: .utf8),
                  let raw = try? decoder.decode(RawDFLine.self, from: data),
                  let rawType = raw.type,
                  let category = category(for: rawType) else { continue }
            let total = Int((raw.totalCount ?? "").trimmingCharacters(in: .whitespaces)) ?? 0
            let active = Int((raw.active ?? "").trimmingCharacters(in: .whitespaces)) ?? 0
            let size = parseSize(raw.size ?? "")?.bytes ?? 0
            let reclaim = parseSize(raw.reclaimable ?? "")
            parsed.append(DockerDFEntry(
                category: category,
                totalCount: max(0, total),
                activeCount: max(0, active),
                sizeBytes: max(0, size),
                reclaimableBytes: max(0, reclaim?.bytes ?? 0),
                reclaimablePercent: reclaim?.percent
            ))
        }
        if !parsed.isEmpty { return orderEntries(parsed) }

        // Fallback: tabular output split on runs of 2+ whitespace characters.
        guard let separator = try? NSRegularExpression(pattern: "\\s{2,}") else { return [] }
        for line in lines {
            let range = NSRange(line.startIndex..., in: line)
            let replaced = separator.stringByReplacingMatches(in: line, range: range, withTemplate: "\t")
            let columns = replaced.split(separator: "\t").map { $0.trimmingCharacters(in: .whitespaces) }
            guard columns.count >= 5, let category = category(for: columns[0]) else { continue }
            let total = Int(columns[1]) ?? 0
            let active = Int(columns[2]) ?? 0
            let size = parseSize(columns[3])?.bytes ?? 0
            let reclaim = parseSize(columns[4])
            parsed.append(DockerDFEntry(
                category: category,
                totalCount: max(0, total),
                activeCount: max(0, active),
                sizeBytes: max(0, size),
                reclaimableBytes: max(0, reclaim?.bytes ?? 0),
                reclaimablePercent: reclaim?.percent
            ))
        }
        return orderEntries(parsed)
    }

    private static func orderEntries(_ entries: [DockerDFEntry]) -> [DockerDFEntry] {
        let rank: [DockerDFCategory: Int] = [.images: 0, .containers: 1, .volumes: 2, .buildCache: 3]
        return entries.sorted { (rank[$0.category] ?? 99) < (rank[$1.category] ?? 99) }
    }

    private static func category(for rawType: String) -> DockerDFCategory? {
        switch rawType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "images": .images
        case "containers": .containers
        case "local volumes", "volumes": .volumes
        case "build cache": .buildCache
        default: nil
        }
    }

    /// Parses Docker size strings such as `12.4GB`, `512MiB`, `0B (0%)`, or `4.2GB (35%)`.
    public static func parseSize(_ raw: String) -> (bytes: Int64, percent: Int?)? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }

        var percent: Int?
        if let openParen = text.lastIndex(of: "("),
           let closeParen = text.lastIndex(of: ")"),
           openParen < closeParen {
            let inside = text[text.index(after: openParen)..<closeParen].trimmingCharacters(in: .whitespaces)
            if inside.hasSuffix("%"), let value = Int(inside.dropLast()) {
                percent = max(0, min(100, value))
            }
            text = text[..<openParen].trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let numChars = text.prefix { $0.isNumber || $0 == "." || $0 == "-" }
        guard !numChars.isEmpty,
              let value = Double(numChars),
              value.isFinite,
              value >= 0 else { return nil }

        let unit = text.dropFirst(numChars.count).trimmingCharacters(in: .whitespaces).lowercased()
        let multiplier: Double
        switch unit {
        case "", "b": multiplier = 1
        case "kb", "k": multiplier = 1_000
        case "mb", "m": multiplier = 1_000_000
        case "gb", "g": multiplier = 1_000_000_000
        case "tb", "t": multiplier = 1_000_000_000_000
        case "pb", "p": multiplier = 1_000_000_000_000_000
        case "kib": multiplier = 1_024
        case "mib": multiplier = 1_048_576
        case "gib": multiplier = 1_073_741_824
        case "tib": multiplier = 1_099_511_627_776
        case "pib": multiplier = 1_125_899_906_842_624
        default: return nil
        }

        let scaled = value * multiplier
        guard scaled.isFinite, scaled <= Double(Int64.max) else { return nil }
        return (Int64(scaled.rounded()), percent)
    }

    /// Parses `docker system df -v` output into image usage entries and local volume sizes/links.
    public static func parseVerboseDF(_ output: String) -> DockerVerboseDF {
        enum Section { case none, images, containers, volumes, buildCache }
        guard let separator = try? NSRegularExpression(pattern: "\\s{2,}") else {
            return DockerVerboseDF()
        }

        func splitColumns(_ line: String) -> [String] {
            let range = NSRange(line.startIndex..., in: line)
            let replaced = separator.stringByReplacingMatches(in: line, range: range, withTemplate: "\t")
            return replaced.split(separator: "\t").map { $0.trimmingCharacters(in: .whitespaces) }
        }

        var result = DockerVerboseDF()
        var section: Section = .none
        var imageColumns: [String: Int]?
        var volumeColumns: [String: Int]?

        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            let lower = line.lowercased()

            if lower.hasPrefix("images space usage:") {
                section = .images
                imageColumns = nil
                result.hasImagesSection = true
                continue
            }
            if lower.hasPrefix("containers space usage:") {
                section = .containers
                continue
            }
            if lower.hasPrefix("local volumes space usage:") {
                section = .volumes
                volumeColumns = nil
                result.hasVolumesSection = true
                continue
            }
            if lower.hasPrefix("build cache usage:") {
                section = .buildCache
                continue
            }

            switch section {
            case .images:
                let columns = splitColumns(line)
                if imageColumns == nil {
                    let upper = columns.map { $0.uppercased() }
                    if upper.contains("REPOSITORY") && upper.contains("SIZE") {
                        var map: [String: Int] = [:]
                        for (idx, title) in upper.enumerated() { map[title] = idx }
                        imageColumns = map
                    }
                    continue
                }
                guard let map = imageColumns,
                      let repoIdx = map["REPOSITORY"],
                      let tagIdx = map["TAG"],
                      let sizeIdx = map["SIZE"],
                      let containersIdx = map["CONTAINERS"],
                      repoIdx < columns.count,
                      tagIdx < columns.count,
                      sizeIdx < columns.count,
                      containersIdx < columns.count,
                      let size = parseSize(columns[sizeIdx])?.bytes,
                      let containerCount = Int(columns[containersIdx]) else { continue }

                let imageID = map["IMAGE ID"].flatMap { $0 < columns.count ? columns[$0] : nil } ?? ""
                let shared = map["SHARED SIZE"].flatMap { $0 < columns.count ? parseSize(columns[$0])?.bytes : nil } ?? 0
                let unique = map["UNIQUE SIZE"].flatMap { $0 < columns.count ? parseSize(columns[$0])?.bytes : nil } ?? 0
                result.images.append(DockerImageEntry(
                    repository: columns[repoIdx],
                    tag: columns[tagIdx],
                    imageID: imageID,
                    sizeBytes: max(0, size),
                    sharedSizeBytes: max(0, shared),
                    uniqueSizeBytes: max(0, unique),
                    containerCount: max(0, containerCount)
                ))

            case .volumes:
                let columns = splitColumns(line)
                if volumeColumns == nil {
                    let upper = columns.map { $0.uppercased() }
                    if upper.contains("VOLUME NAME") && upper.contains("SIZE") {
                        var map: [String: Int] = [:]
                        for (idx, title) in upper.enumerated() { map[title] = idx }
                        volumeColumns = map
                    }
                    continue
                }
                guard let map = volumeColumns,
                      let nameIdx = map["VOLUME NAME"],
                      let sizeIdx = map["SIZE"],
                      nameIdx < columns.count,
                      sizeIdx < columns.count else { continue }
                let name = columns[nameIdx]
                guard !name.isEmpty else { continue }
                if let size = parseSize(columns[sizeIdx])?.bytes {
                    result.volumeSizesByName[name] = max(0, size)
                }
                if let linksIdx = map["LINKS"], linksIdx < columns.count, Int(columns[linksIdx]) == 0 {
                    result.unlinkedVolumeNames.append(name)
                }

            case .none, .containers, .buildCache:
                continue
            }
        }
        return result
    }

    public static func isDaemonStoppedError(_ stderr: String) -> Bool {
        let lower = stderr.lowercased()
        let patterns = [
            "cannot connect to the docker daemon",
            "is the docker daemon running",
            "docker daemon is not running",
            "error during connect",
            "failed to connect to the docker api",
            "connection refused",
            "orbstack is not running",
            "orbstack is stopped",
            "colima is not running",
        ]
        if patterns.contains(where: { lower.contains($0) }) { return true }
        return lower.contains("no such file or directory") && (lower.contains(".sock") || lower.contains("socket") || lower.contains("docker"))
    }
}

// MARK: - APFS Local Snapshots Models & Parser

public struct APFSSnapshot: Codable, Equatable, Identifiable, Sendable {
    public var name: String
    public var dateToken: String?
    public var date: Date?
    public var isTimeMachine: Bool

    public var id: String { name }

    public init(name: String, dateToken: String? = nil, date: Date? = nil, isTimeMachine: Bool = false) {
        self.name = name
        self.dateToken = dateToken
        self.date = date
        self.isTimeMachine = isTimeMachine
    }
}

public struct APFSSnapshotsInventory: Codable, Equatable, Sendable {
    public enum Status: Codable, Equatable, Sendable {
        case available
        case timedOut
        case unavailable(String)
    }

    public var status: Status
    public var snapshots: [APFSSnapshot]

    public init(status: Status, snapshots: [APFSSnapshot] = []) {
        self.status = status
        self.snapshots = snapshots
    }

    public var count: Int { snapshots.count }
    public var oldestDate: Date? { snapshots.compactMap(\.date).min() }
    public var newestDate: Date? { snapshots.compactMap(\.date).max() }
    public var oldestDateToken: String? {
        snapshots
            .filter { $0.isTimeMachine && $0.dateToken != nil }
            .min { ($0.date ?? .distantFuture) < ($1.date ?? .distantFuture) }?
            .dateToken
    }

    public static func parseLocalSnapshots(_ output: String, timeZone: TimeZone = .current) -> [APFSSnapshot] {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"

        let tokenRegex = try? NSRegularExpression(pattern: "\\d{4}-\\d{2}-\\d{2}-\\d{6}")
        var parsed: [APFSSnapshot] = []

        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            let lower = line.lowercased()
            if lower.hasPrefix("snapshots for disk") || lower.hasPrefix("snapshots for volume") {
                continue
            }

            let range = NSRange(line.startIndex..., in: line)
            let token: String? = tokenRegex?.firstMatch(in: line, range: range).flatMap { match in
                Range(match.range, in: line).map { String(line[$0]) }
            }
            let date = token.flatMap { formatter.date(from: $0) }
            let isTimeMachine = lower.hasPrefix("com.apple.timemachine.")
            parsed.append(APFSSnapshot(name: line, dateToken: token, date: date, isTimeMachine: isTimeMachine))
        }

        return parsed.sorted { left, right in
            switch (left.date, right.date) {
            case let (l?, r?) where l != r:
                return l > r
            case (.some, .none):
                return true
            case (.none, .some):
                return false
            default:
                return left.name < right.name
            }
        }
    }
}

// MARK: - Combined Inventory & Scanner

public struct SystemInventory: Codable, Equatable, Sendable {
    public var docker: DockerInventory
    public var apfs: APFSSnapshotsInventory
    public var advisor: SpaceAdvisorInventory? = nil
    public var scannedAt: Date

    public init(
        docker: DockerInventory,
        apfs: APFSSnapshotsInventory,
        advisor: SpaceAdvisorInventory? = nil,
        scannedAt: Date = Date()
    ) {
        self.docker = docker
        self.apfs = apfs
        self.advisor = advisor
        self.scannedAt = scannedAt
    }
}

/// Strictly read-only inspector for Docker storage/VM disks, APFS local snapshots, and Space Advisor diagnostics.
public struct SystemInventoryScanner: Sendable {
    private let home: String
    private let timeout: TimeInterval
    private let fullDiskAccess: Bool?
    private let tmutilPath: String
    private let dockerBinaryLookup: @Sendable () -> String?
    private let commandRunner: CommandRunner
    private let spaceAdvisorScanner: SpaceAdvisorScanner

    public init(
        home: String = NSHomeDirectory(),
        timeout: TimeInterval = 3.0,
        fullDiskAccess: Bool? = nil,
        tmutilPath: String = "/usr/bin/tmutil",
        dockerBinaryLookup: (@Sendable () -> String?)? = nil,
        commandRunner: CommandRunner? = nil,
        spaceAdvisorScanner: SpaceAdvisorScanner? = nil
    ) {
        self.home = Scanner.canonical(home)
        self.timeout = max(0.05, timeout)
        self.fullDiskAccess = fullDiskAccess
        self.tmutilPath = tmutilPath
        let resolvedHome = self.home
        self.dockerBinaryLookup = dockerBinaryLookup ?? { Self.defaultDockerBinary(home: resolvedHome) }
        self.commandRunner = commandRunner ?? { ProcessCommandRunner.run(executable: $0, arguments: $1, timeout: $2) }
        self.spaceAdvisorScanner = spaceAdvisorScanner ?? SpaceAdvisorScanner(home: resolvedHome, fullDiskAccess: fullDiskAccess)
    }

    public static func defaultDockerBinary(home: String = NSHomeDirectory(), environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        var candidates: [String] = []
        if let pathEnv = environment["PATH"] {
            for dir in pathEnv.split(separator: ":") where !dir.isEmpty {
                candidates.append(String(dir) + "/docker")
            }
        }
        candidates.append(contentsOf: [
            "/opt/homebrew/bin/docker",
            "/usr/local/bin/docker",
            "/Applications/Docker.app/Contents/Resources/bin/docker",
            home + "/.orbstack/bin/docker",
            "/Applications/OrbStack.app/Contents/MacOS/xbin/docker",
            home + "/.rd/bin/docker",
        ])
        var seen: Set<String> = []
        for candidate in candidates where seen.insert(candidate).inserted {
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }

    public func inspect() -> SystemInventory {
        final class ResultBox<T>: @unchecked Sendable {
            var value: T?
        }
        let dockerBox = ResultBox<DockerInventory>()
        let apfsBox = ResultBox<APFSSnapshotsInventory>()
        let advisorBox = ResultBox<SpaceAdvisorInventory>()
        let group = DispatchGroup()

        group.enter()
        DispatchQueue.global(qos: .utility).async {
            dockerBox.value = inspectDocker()
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            apfsBox.value = inspectAPFSSnapshots()
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            advisorBox.value = spaceAdvisorScanner.inspect()
            group.leave()
        }
        group.wait()

        return SystemInventory(
            docker: dockerBox.value ?? DockerInventory(status: .error("Unavailable")),
            apfs: apfsBox.value ?? APFSSnapshotsInventory(status: .unavailable("Unavailable")),
            advisor: advisorBox.value,
            scannedAt: Date()
        )
    }

    public func inspectDocker() -> DockerInventory {
        let vmResult = findDockerVMDisks()
        guard let dockerPath = dockerBinaryLookup() else {
            return DockerInventory(
                status: .notInstalled,
                entries: [],
                vmDisks: vmResult.disks,
                vmDisksNeedFullDiskAccess: vmResult.needsFullDiskAccess
            )
        }

        let output = commandRunner(dockerPath, ["system", "df", "--format", "{{json .}}"], timeout)
        if output.timedOut {
            return DockerInventory(
                status: .timedOut,
                entries: [],
                vmDisks: vmResult.disks,
                vmDisksNeedFullDiskAccess: vmResult.needsFullDiskAccess
            )
        }
        if output.notFound {
            return DockerInventory(
                status: .notInstalled,
                entries: [],
                vmDisks: vmResult.disks,
                vmDisksNeedFullDiskAccess: vmResult.needsFullDiskAccess
            )
        }
        if output.exitCode != 0 {
            let combined = (output.stderr + "\n" + output.stdout).trimmingCharacters(in: .whitespacesAndNewlines)
            if DockerInventory.isDaemonStoppedError(combined) {
                return DockerInventory(
                    status: .daemonStopped,
                    entries: [],
                    vmDisks: vmResult.disks,
                    vmDisksNeedFullDiskAccess: vmResult.needsFullDiskAccess
                )
            }
            let message = combined.isEmpty ? "exit \(output.exitCode)" : combined
            return DockerInventory(
                status: .error(message),
                entries: [],
                vmDisks: vmResult.disks,
                vmDisksNeedFullDiskAccess: vmResult.needsFullDiskAccess
            )
        }

        let entries = DockerInventory.parseSystemDF(output.stdout)

        final class OutputBox: @unchecked Sendable {
            var output: CommandOutput?
        }
        let volumesBox = OutputBox()
        let verboseBox = OutputBox()
        let detailGroup = DispatchGroup()
        let runner = commandRunner
        let cmdTimeout = timeout

        detailGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            volumesBox.output = runner(dockerPath, ["volume", "ls", "--filter", "dangling=true", "--format", "{{.Name}}"], cmdTimeout)
            detailGroup.leave()
        }
        detailGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            verboseBox.output = runner(dockerPath, ["system", "df", "-v"], cmdTimeout)
            detailGroup.leave()
        }
        detailGroup.wait()

        let verbose: DockerVerboseDF? = {
            guard let out = verboseBox.output, out.exitCode == 0, !out.timedOut, !out.notFound else { return nil }
            return DockerInventory.parseVerboseDF(out.stdout)
        }()
        let imageBreakdown: DockerImageBreakdown? = {
            guard let verbose, verbose.hasImagesSection else { return nil }
            return DockerImageBreakdown.from(entries: verbose.images)
        }()
        let volumeBreakdown: DockerVolumeBreakdown? = {
            let sizesByName = verbose?.volumeSizesByName ?? [:]
            if let volOut = volumesBox.output, volOut.exitCode == 0, !volOut.timedOut, !volOut.notFound {
                let parsedNames = DockerVolumeBreakdown.parseDanglingVolumeNames(volOut.stdout)
                let nonEmptyLines = volOut.stdout
                    .split(whereSeparator: \.isNewline)
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                let unrelatedJSON = !nonEmptyLines.isEmpty
                    && nonEmptyLines.allSatisfy { $0.hasPrefix("{") }
                    && parsedNames.isEmpty
                if unrelatedJSON {
                    guard let verbose, verbose.hasVolumesSection else { return nil }
                    return DockerVolumeBreakdown.classify(
                        danglingVolumeNames: verbose.unlinkedVolumeNames,
                        sizesByName: sizesByName
                    )
                }
                return DockerVolumeBreakdown.classify(
                    danglingVolumeNames: parsedNames,
                    sizesByName: sizesByName
                )
            }
            if let verbose, verbose.hasVolumesSection {
                return DockerVolumeBreakdown.classify(
                    danglingVolumeNames: verbose.unlinkedVolumeNames,
                    sizesByName: sizesByName
                )
            }
            return nil
        }()

        return DockerInventory(
            status: .available,
            entries: entries,
            vmDisks: vmResult.disks,
            vmDisksNeedFullDiskAccess: vmResult.needsFullDiskAccess,
            volumeBreakdown: volumeBreakdown,
            imageBreakdown: imageBreakdown
        )
    }

    public func inspectAPFSSnapshots() -> APFSSnapshotsInventory {
        let output = commandRunner(tmutilPath, ["listlocalsnapshots", "/"], timeout)
        if output.timedOut {
            return APFSSnapshotsInventory(status: .timedOut, snapshots: [])
        }
        if output.notFound {
            return APFSSnapshotsInventory(status: .unavailable("notFound"), snapshots: [])
        }
        if output.exitCode != 0 {
            let message = (output.stderr + "\n" + output.stdout).trimmingCharacters(in: .whitespacesAndNewlines)
            return APFSSnapshotsInventory(status: .unavailable(message.isEmpty ? "exit \(output.exitCode)" : message), snapshots: [])
        }
        return APFSSnapshotsInventory(
            status: .available,
            snapshots: APFSSnapshotsInventory.parseLocalSnapshots(output.stdout)
        )
    }

    public func findDockerVMDisks() -> (disks: [DockerVMDisk], needsFullDiskAccess: Bool) {
        let hasFDA = fullDiskAccess ?? SpaceScanner.hasFullDiskAccess(home: home)
        var disks: [DockerVMDisk] = []
        var seen: Set<String> = []

        func addIfPresent(path: String, runtime: DockerVMDisk.Runtime, label: String) {
            guard Cleaner.verifyNoSymlinkAncestors(of: path) == 0 else { return }
            var info = stat()
            guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return }
            let fileKey = "\(info.st_dev):\(info.st_ino)"
            guard seen.insert(fileKey).inserted else { return }
            let logical = max(0, Int64(info.st_size))
            let allocated = max(0, DirectoryReader.allocatedSize(path) ?? logical)
            disks.append(DockerVMDisk(
                runtime: runtime,
                label: label,
                path: path,
                allocatedBytes: allocated,
                logicalBytes: logical
            ))
        }

        if hasFDA {
            let guardedCandidates: [(relative: String, runtime: DockerVMDisk.Runtime, label: String)] = [
                ("Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw", .dockerDesktop, "Docker Desktop"),
                ("Library/Containers/com.docker.docker/Data/vms/0/data/Docker.qcow2", .dockerDesktop, "Docker Desktop"),
                ("Library/Containers/com.docker.docker/Data/vms/0/Docker.raw", .dockerDesktop, "Docker Desktop"),
                ("Library/Containers/com.docker.docker/Data/vms/0/Docker.qcow2", .dockerDesktop, "Docker Desktop"),
                ("Library/Group Containers/HUAQ24HBR6.dev.orbstack/data/data.img", .orbStack, "OrbStack"),
                ("Library/Group Containers/HUAQ24HBR6.dev.orbstack/data/docker/data.img", .orbStack, "OrbStack"),
            ]
            for candidate in guardedCandidates {
                addIfPresent(path: home + "/" + candidate.relative, runtime: candidate.runtime, label: candidate.label)
            }
        }

        // Colima stores Lima disks directly inside ~/.colima (no Full Disk Access needed).
        let colimaLimaRoot = home + "/.colima/_lima"
        let colimaDisksRoot = colimaLimaRoot + "/_disks"
        let reader = DirectoryReader()
        var profiles: [String] = []
        _ = reader.read(colimaDisksRoot) { namePtr, entry in
            guard entry.kind == .directory else { return }
            let name = String(cString: namePtr)
            guard name != ".", name != "..", !name.hasPrefix(".") else { return }
            profiles.append(name)
        }
        for profile in profiles.sorted() {
            let label = (profile == "colima" || profile == "default") ? "Colima" : "Colima (\(profile))"
            for image in ["datadisk", "diffdisk"] {
                addIfPresent(path: "\(colimaDisksRoot)/\(profile)/\(image)", runtime: .colima, label: label)
            }
        }
        var vmProfiles: [String] = []
        _ = reader.read(colimaLimaRoot) { namePtr, entry in
            guard entry.kind == .directory else { return }
            let name = String(cString: namePtr)
            guard name != ".", name != "..", !name.hasPrefix("."), !name.hasPrefix("_") else { return }
            vmProfiles.append(name)
        }
        for profile in vmProfiles.sorted() {
            let label = (profile == "colima" || profile == "default") ? "Colima" : "Colima (\(profile))"
            addIfPresent(path: "\(colimaLimaRoot)/\(profile)/diffdisk", runtime: .colima, label: label)
        }

        disks.sort { ($0.allocatedBytes, $1.path) > ($1.allocatedBytes, $0.path) }
        return (disks, !hasFDA)
    }
}
