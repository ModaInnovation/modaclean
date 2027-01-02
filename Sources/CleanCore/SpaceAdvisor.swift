import Darwin
import Foundation

// MARK: - iCloud Drive Local Downloads

public struct ICloudDriveDirectory: Codable, Equatable, Identifiable, Sendable {
    public var name: String
    public var path: String
    public var localBytes: Int64
    public var localFiles: Int
    public var modified: Date?

    public var id: String { path }

    public init(name: String, path: String, localBytes: Int64, localFiles: Int, modified: Date? = nil) {
        self.name = name
        self.path = path
        self.localBytes = localBytes
        self.localFiles = localFiles
        self.modified = modified
    }
}

public struct ICloudDriveAdvisory: Codable, Equatable, Sendable {
    public enum Status: String, Codable, Equatable, Sendable {
        case available
        case permissionRequired
        case notConfigured
        case error
    }

    public var status: Status
    public var rootPath: String
    public var totalLocalBytes: Int64
    public var topDirectories: [ICloudDriveDirectory]
    public var skippedDatalessCount: Int
    public var unreadableCount: Int

    public init(
        status: Status,
        rootPath: String,
        totalLocalBytes: Int64 = 0,
        topDirectories: [ICloudDriveDirectory] = [],
        skippedDatalessCount: Int = 0,
        unreadableCount: Int = 0
    ) {
        self.status = status
        self.rootPath = rootPath
        self.totalLocalBytes = totalLocalBytes
        self.topDirectories = topDirectories
        self.skippedDatalessCount = skippedDatalessCount
        self.unreadableCount = unreadableCount
    }
}

// MARK: - Swap Bloat Restart Reminder

public struct SwapUsageReading: Codable, Equatable, Sendable {
    public var totalBytes: Int64
    public var usedBytes: Int64
    public var freeBytes: Int64
    public var encrypted: Bool

    public init(totalBytes: Int64, usedBytes: Int64, freeBytes: Int64, encrypted: Bool = true) {
        self.totalBytes = max(0, totalBytes)
        self.usedBytes = max(0, usedBytes)
        self.freeBytes = max(0, freeBytes)
        self.encrypted = encrypted
    }
}

public struct SwapAdvisory: Codable, Equatable, Sendable {
    /// Threshold above which Space Advisor and Overview suggest restarting macOS to reclaim swap space.
    public static let restartReminderThresholdBytes: Int64 = 15_000_000_000

    public enum Source: String, Codable, Equatable, Sendable {
        case sysctl
        case swapfiles
        case both
        case unavailable
    }

    public var source: Source
    public var usedBytes: Int64
    public var allocatedBytes: Int64
    public var freeBytes: Int64
    public var swapfileCount: Int
    public var swapfileBytes: Int64
    public var encrypted: Bool

    public init(
        source: Source,
        usedBytes: Int64 = 0,
        allocatedBytes: Int64 = 0,
        freeBytes: Int64 = 0,
        swapfileCount: Int = 0,
        swapfileBytes: Int64 = 0,
        encrypted: Bool = true
    ) {
        self.source = source
        self.usedBytes = max(0, usedBytes)
        self.allocatedBytes = max(0, allocatedBytes)
        self.freeBytes = max(0, freeBytes)
        self.swapfileCount = max(0, swapfileCount)
        self.swapfileBytes = max(0, swapfileBytes)
        self.encrypted = encrypted
    }

    public var effectiveBytes: Int64 {
        switch source {
        case .sysctl, .both: usedBytes
        case .swapfiles: swapfileBytes
        case .unavailable: 0
        }
    }

    public var needsRestartReminder: Bool {
        source != .unavailable && effectiveBytes > Self.restartReminderThresholdBytes
    }
}

// MARK: - Tart Virtual Machines Checkup

public struct APFSDiskImageStats: Equatable, Sendable {
    public var logicalBytes: Int64
    public var allocatedBytes: Int64
    public var privateBytes: Int64?
    public var mayShareBlocks: Bool

    public init(logicalBytes: Int64, allocatedBytes: Int64, privateBytes: Int64?, mayShareBlocks: Bool) {
        self.logicalBytes = max(0, logicalBytes)
        self.allocatedBytes = max(0, allocatedBytes)
        self.privateBytes = privateBytes.map { max(0, $0) }
        self.mayShareBlocks = mayShareBlocks
    }
}

public struct TartVMInfo: Codable, Equatable, Identifiable, Sendable {
    public static let longUnusedThresholdDays = 30

    public var name: String
    public var path: String
    public var logicalBytes: Int64
    public var allocatedBytes: Int64
    public var privateBytes: Int64?
    public var sharesBlocks: Bool
    public var lastModified: Date?
    public var idleDays: Int?
    public var deleteCommand: String

    public var id: String { path }

    public var isLongUnused: Bool {
        (idleDays ?? 0) > Self.longUnusedThresholdDays
    }

    public var sharedBytes: Int64 {
        guard let privateBytes else { return 0 }
        return max(0, allocatedBytes - privateBytes)
    }

    public init(
        name: String,
        path: String,
        logicalBytes: Int64,
        allocatedBytes: Int64,
        privateBytes: Int64? = nil,
        sharesBlocks: Bool = false,
        lastModified: Date? = nil,
        idleDays: Int? = nil,
        deleteCommand: String
    ) {
        self.name = name
        self.path = path
        self.logicalBytes = max(0, logicalBytes)
        self.allocatedBytes = max(0, allocatedBytes)
        self.privateBytes = privateBytes.map { max(0, $0) }
        self.sharesBlocks = sharesBlocks
        self.lastModified = lastModified
        self.idleDays = idleDays
        self.deleteCommand = deleteCommand
    }
}

public struct TartVMAdvisory: Codable, Equatable, Sendable {
    public enum Status: String, Codable, Equatable, Sendable {
        case available
        case notInstalled
        case error
    }

    public var status: Status
    public var rootPath: String
    public var vms: [TartVMInfo]

    public init(status: Status, rootPath: String, vms: [TartVMInfo] = []) {
        self.status = status
        self.rootPath = rootPath
        self.vms = vms
    }

    public var totalAllocatedBytes: Int64 {
        vms.reduce(0) { $0 + $1.allocatedBytes }
    }

    public var totalPrivateBytes: Int64? {
        guard !vms.isEmpty else { return 0 }
        let known = vms.compactMap(\.privateBytes)
        guard !known.isEmpty else { return nil }
        return known.reduce(0, +)
    }

    public var longUnusedCount: Int {
        vms.reduce(0) { $0 + ($1.isLongUnused ? 1 : 0) }
    }
}

// MARK: - Feishu / Lark & WeChat Media Cache Guidance

public enum IMMediaAppKind: String, Codable, CaseIterable, Equatable, Sendable {
    case wechat
    case feishuLark
}

public struct IMMediaAppFootprint: Codable, Equatable, Identifiable, Sendable {
    public var kind: IMMediaAppKind
    public var paths: [String]
    public var totalBytes: Int64
    public var permissionRequired: Bool
    public var present: Bool

    public var id: IMMediaAppKind { kind }

    public init(
        kind: IMMediaAppKind,
        paths: [String],
        totalBytes: Int64 = 0,
        permissionRequired: Bool = false,
        present: Bool = false
    ) {
        self.kind = kind
        self.paths = paths
        self.totalBytes = max(0, totalBytes)
        self.permissionRequired = permissionRequired
        self.present = present
    }
}

public struct IMMediaAdvisory: Codable, Equatable, Sendable {
    public var apps: [IMMediaAppFootprint]

    public init(apps: [IMMediaAppFootprint] = []) {
        self.apps = apps
    }

    public var totalBytes: Int64 {
        apps.reduce(0) { $0 + $1.totalBytes }
    }
}

// MARK: - Combined Space Advisor Inventory

public struct SpaceAdvisorInventory: Codable, Equatable, Sendable {
    public static let notableBytesThreshold: Int64 = 1_000_000_000

    public var icloudDrive: ICloudDriveAdvisory
    public var swap: SwapAdvisory
    public var tartVMs: TartVMAdvisory
    public var imMedia: IMMediaAdvisory

    public init(
        icloudDrive: ICloudDriveAdvisory,
        swap: SwapAdvisory,
        tartVMs: TartVMAdvisory,
        imMedia: IMMediaAdvisory
    ) {
        self.icloudDrive = icloudDrive
        self.swap = swap
        self.tartVMs = tartVMs
        self.imMedia = imMedia
    }

    public var needsFullDiskAccess: Bool {
        icloudDrive.status == .permissionRequired || imMedia.apps.contains(where: \.permissionRequired)
    }

    public var notableCount: Int {
        var count = 0
        if swap.needsRestartReminder { count += 1 }
        if icloudDrive.status == .available && icloudDrive.totalLocalBytes >= Self.notableBytesThreshold { count += 1 }
        if tartVMs.status == .available && (tartVMs.totalAllocatedBytes >= Self.notableBytesThreshold || tartVMs.longUnusedCount > 0) {
            count += 1
        }
        if imMedia.totalBytes >= Self.notableBytesThreshold { count += 1 }
        return count
    }

    public var hasNotableAdvisories: Bool {
        notableCount > 0
    }
}

// MARK: - Strictly Read-Only Space Advisor Scanner

/// Strictly read-only diagnostic scanner for iCloud Drive local downloads, Swap usage,
/// Tart VMs (with APFS `privateSize` shared-block inspection), and WeChat/Feishu media caches.
/// Never modifies files, never produces verdicts, and never enters `ErasePlan` or `Cleaner`.
public struct SpaceAdvisorScanner: Sendable {
    public typealias SwapUsageReader = @Sendable () -> SwapUsageReading?
    public typealias APFSImageInspector = @Sendable (_ path: String) -> APFSDiskImageStats?
    public typealias DatalessPredicate = @Sendable (_ path: String) -> Bool
    public typealias IOPolicyObserver = @Sendable (_ policyDuringScan: Int32) -> Void

    private let home: String
    private let fullDiskAccess: Bool?
    private let now: @Sendable () -> Date
    private let vmDirectory: String
    private let maxTopDirectories: Int
    private let swapUsageReader: SwapUsageReader
    private let apfsImageInspector: APFSImageInspector
    private let datalessPredicate: DatalessPredicate?
    private let onICloudScanPolicyChecked: IOPolicyObserver?

    public init(
        home: String = NSHomeDirectory(),
        fullDiskAccess: Bool? = nil,
        now: (@Sendable () -> Date)? = nil,
        vmDirectory: String = "/System/Volumes/VM",
        maxTopDirectories: Int = 8,
        swapUsageReader: SwapUsageReader? = nil,
        apfsImageInspector: APFSImageInspector? = nil,
        datalessPredicate: DatalessPredicate? = nil,
        onICloudScanPolicyChecked: IOPolicyObserver? = nil
    ) {
        self.home = Scanner.canonical(home)
        self.fullDiskAccess = fullDiskAccess
        self.now = now ?? { Date() }
        self.vmDirectory = vmDirectory
        self.maxTopDirectories = max(1, maxTopDirectories)
        self.swapUsageReader = swapUsageReader ?? { Self.readSysctlSwapUsage() }
        self.apfsImageInspector = apfsImageInspector ?? { Self.inspectAPFSDiskImage(atPath: $0) }
        self.datalessPredicate = datalessPredicate
        self.onICloudScanPolicyChecked = onICloudScanPolicyChecked
    }

    /// Disables dataless file materialization on the current thread and restores the previous policy on exit.
    @discardableResult
    public static func withDatalessMaterializationDisabled<T>(_ body: () -> T) -> T {
        let previous = getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
        setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        defer {
            if previous >= 0 {
                setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, previous)
            }
        }
        return body()
    }

    /// Maps known WeChat and Feishu/Lark bundle identifiers for read-only built-in cleanup guidance.
    public static func imMediaKind(forBundleID bundleID: String) -> IMMediaAppKind? {
        switch bundleID.lowercased() {
        case "com.tencent.xinwechat":
            return .wechat
        case "com.electron.lark", "com.larksuite.larkapp", "com.bytedance.lark":
            return .feishuLark
        default:
            return nil
        }
    }

    /// Parses macOS `sysctl vm.swapusage` text output using binary units (`K/M/G/T` = 1024-based).
    public static func parseSysctlSwapUsage(_ output: String) -> SwapUsageReading? {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        func extractBytes(label: String) -> Int64? {
            let pattern = "\(label)\\s*=\\s*([0-9]+(?:\\.[0-9]+)?)\\s*([BKMGT]?)"
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
                  let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
                  let valueRange = Range(match.range(at: 1), in: trimmed),
                  let unitRange = Range(match.range(at: 2), in: trimmed),
                  let value = Double(trimmed[valueRange]),
                  value.isFinite,
                  value >= 0 else { return nil }

            let multiplier: Double = switch trimmed[unitRange].uppercased() {
            case "", "B": 1
            case "K": 1_024
            case "M": 1_048_576
            case "G": 1_073_741_824
            case "T": 1_099_511_627_776
            default: 1
            }
            let scaled = value * multiplier
            guard scaled.isFinite, scaled <= Double(Int64.max) else { return nil }
            return Int64(scaled.rounded())
        }

        guard let total = extractBytes(label: "total"),
              let used = extractBytes(label: "used"),
              let free = extractBytes(label: "free") else { return nil }
        let encrypted = trimmed.lowercased().contains("encrypted")
        return SwapUsageReading(totalBytes: total, usedBytes: used, freeBytes: free, encrypted: encrypted)
    }

    /// Queries kernel swap usage directly via `sysctlbyname("vm.swapusage", ...)` (never APFS volume total-free).
    public static func readSysctlSwapUsage() -> SwapUsageReading? {
        var usage = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        guard sysctlbyname("vm.swapusage", &usage, &size, nil, 0) == 0, size >= MemoryLayout<xsw_usage>.size else {
            return nil
        }
        return SwapUsageReading(
            totalBytes: Int64(clamping: usage.xsu_total),
            usedBytes: Int64(clamping: usage.xsu_used),
            freeBytes: Int64(clamping: usage.xsu_avail),
            encrypted: usage.xsu_encrypted != 0
        )
    }

    /// Reads APFS disk image metrics (`lstat` + `ATTR_FILE_ALLOCSIZE` + `ATTR_CMNEXT_PRIVATESIZE` + `EF_MAY_SHARE_BLOCKS`).
    public static func inspectAPFSDiskImage(atPath path: String) -> APFSDiskImageStats? {
        var info = stat()
        guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        if DirectoryReader.isDatalessFlags(info.st_flags) { return nil }
        let logical = max(0, Int64(info.st_size))
        let blockBytes = max(0, Int64(info.st_blocks) * 512)
        let allocated = max(0, DirectoryReader.allocatedSize(path) ?? blockBytes)
        let mayShare = DirectoryReader.mayShareBlocks(path)
        let privateSize = DirectoryReader.privateSize(path).map { min(max(0, $0), allocated) }
        return APFSDiskImageStats(
            logicalBytes: logical,
            allocatedBytes: allocated,
            privateBytes: privateSize,
            mayShareBlocks: mayShare
        )
    }

    /// Quotes a VM name for safe manual copy-paste into a shell command.
    public static func shellQuoteIfNeeded(_ value: String) -> String {
        let safe = value.utf8.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39)
                || (byte >= 0x41 && byte <= 0x5A)
                || (byte >= 0x61 && byte <= 0x7A)
                || byte == 0x2D || byte == 0x5F || byte == 0x2E || byte == 0x2F || byte == 0x3A
        }
        if !value.isEmpty && safe { return value }
        return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Formats a safe copyable `tart delete` command, guarding VM names that start with `-`.
    public static func tartDeleteCommand(for name: String) -> String {
        let quoted = shellQuoteIfNeeded(name)
        return name.hasPrefix("-") ? "tart delete -- \(quoted)" : "tart delete \(quoted)"
    }

    public func inspect() -> SpaceAdvisorInventory {
        SpaceAdvisorInventory(
            icloudDrive: inspectICloudDrive(),
            swap: inspectSwap(),
            tartVMs: inspectTartVMs(),
            imMedia: inspectIMMedia()
        )
    }

    // MARK: - 1. iCloud Drive Local Downloads

    public func inspectICloudDrive() -> ICloudDriveAdvisory {
        let rootPath = home + "/Library/Mobile Documents/com~apple~CloudDocs"
        return Self.withDatalessMaterializationDisabled {
            let activePolicy = getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
            onICloudScanPolicyChecked?(activePolicy)

            let hasFDA = fullDiskAccess ?? SpaceScanner.hasFullDiskAccess(home: home)
            guard hasFDA else {
                return ICloudDriveAdvisory(status: .permissionRequired, rootPath: rootPath)
            }

            var rootInfo = stat()
            if lstat(rootPath, &rootInfo) != 0 {
                let code = errno
                if code == EPERM || code == EACCES {
                    return ICloudDriveAdvisory(status: .permissionRequired, rootPath: rootPath)
                }
                if code == ENOENT {
                    return ICloudDriveAdvisory(status: .notConfigured, rootPath: rootPath)
                }
                return ICloudDriveAdvisory(status: .error, rootPath: rootPath)
            }
            guard (rootInfo.st_mode & S_IFMT) == S_IFDIR else {
                return ICloudDriveAdvisory(status: .error, rootPath: rootPath)
            }

            let rootDevice = rootInfo.st_dev
            let reader = DirectoryReader()
            var topDirs: [(name: String, path: String, modified: Int)] = []
            var looseLocalBytes: Int64 = 0
            var skippedDataless = 0
            var unreadableCount = 0
            var linked: Set<UInt64> = []
            var clones: Set<UInt64> = []

            let complete = reader.read(rootPath) { namePtr, entry in
                let name = String(cString: namePtr)
                if name == "." || name == ".." || name.hasPrefix(".") { return }
                let childPath = rootPath + "/" + name
                if datalessPredicate?(childPath) == true {
                    skippedDataless += 1
                    return
                }
                switch entry.kind {
                case .directory:
                    topDirs.append((name: name, path: childPath, modified: entry.modified))
                case .file:
                    looseLocalBytes += Self.accountedBytes(
                        allocated: entry.allocated,
                        fileID: entry.fileID,
                        links: entry.links,
                        cloneID: entry.cloneID,
                        cloneRefs: entry.cloneRefs,
                        linked: &linked,
                        clones: &clones
                    )
                case .other:
                    break
                }
            }
            skippedDataless += reader.skippedDataless
            if !complete, let err = reader.readError {
                if err == EPERM || err == EACCES {
                    return ICloudDriveAdvisory(status: .permissionRequired, rootPath: rootPath)
                }
                return ICloudDriveAdvisory(status: .error, rootPath: rootPath)
            }

            var measuredDirs: [ICloudDriveDirectory] = []
            var totalBytes = looseLocalBytes

            for dir in topDirs {
                let walk = walkLocalDirectory(
                    at: dir.path,
                    rootDevice: rootDevice,
                    reader: reader,
                    linked: &linked,
                    clones: &clones
                )
                skippedDataless += walk.skippedDataless
                unreadableCount += walk.unreadable
                totalBytes += walk.bytes
                if walk.bytes > 0 {
                    let newestSec = max(dir.modified, walk.newest)
                    let modifiedDate = newestSec > 0 ? Date(timeIntervalSince1970: TimeInterval(newestSec)) : nil
                    measuredDirs.append(ICloudDriveDirectory(
                        name: dir.name,
                        path: dir.path,
                        localBytes: walk.bytes,
                        localFiles: walk.files,
                        modified: modifiedDate
                    ))
                }
            }

            if totalBytes == 0 && measuredDirs.isEmpty && unreadableCount > 0 {
                return ICloudDriveAdvisory(
                    status: .permissionRequired,
                    rootPath: rootPath,
                    skippedDatalessCount: skippedDataless,
                    unreadableCount: unreadableCount
                )
            }

            measuredDirs.sort { ($0.localBytes, $1.path) > ($1.localBytes, $0.path) }
            return ICloudDriveAdvisory(
                status: .available,
                rootPath: rootPath,
                totalLocalBytes: totalBytes,
                topDirectories: Array(measuredDirs.prefix(maxTopDirectories)),
                skippedDatalessCount: skippedDataless,
                unreadableCount: unreadableCount
            )
        }
    }

    // MARK: - 2. Swap Bloat Restart Reminder

    public func inspectSwap() -> SwapAdvisory {
        let sysctlReading = swapUsageReader()

        var swapfileCount = 0
        var swapfileBytes: Int64 = 0
        let reader = DirectoryReader()
        let ok = reader.read(vmDirectory) { namePtr, entry in
            guard entry.kind == .file else { return }
            let name = String(cString: namePtr)
            guard name.hasPrefix("swapfile") else { return }
            let filePath = vmDirectory + "/" + name
            var st = stat()
            guard lstat(filePath, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return }
            let fallbackBlocks = max(0, Int64(st.st_blocks) * 512)
            let physical = max(0, DirectoryReader.allocatedSize(filePath) ?? (entry.allocated > 0 ? entry.allocated : fallbackBlocks))
            swapfileCount += 1
            swapfileBytes += physical
        }
        let hasSwapfiles = swapfileCount > 0 && (ok || swapfileBytes > 0)

        if let reading = sysctlReading {
            let source: SwapAdvisory.Source = hasSwapfiles ? .both : .sysctl
            return SwapAdvisory(
                source: source,
                usedBytes: reading.usedBytes,
                allocatedBytes: max(reading.totalBytes, swapfileBytes),
                freeBytes: reading.freeBytes,
                swapfileCount: swapfileCount,
                swapfileBytes: swapfileBytes,
                encrypted: reading.encrypted
            )
        }

        if hasSwapfiles {
            return SwapAdvisory(
                source: .swapfiles,
                usedBytes: swapfileBytes,
                allocatedBytes: swapfileBytes,
                freeBytes: 0,
                swapfileCount: swapfileCount,
                swapfileBytes: swapfileBytes,
                encrypted: true
            )
        }

        return SwapAdvisory(source: .unavailable)
    }

    // MARK: - 3. Tart Virtual Machines Checkup

    public func inspectTartVMs() -> TartVMAdvisory {
        let rootPath = home + "/.tart/vms"
        var rootInfo = stat()
        if lstat(rootPath, &rootInfo) != 0 {
            return TartVMAdvisory(status: errno == ENOENT ? .notInstalled : .error, rootPath: rootPath)
        }
        guard (rootInfo.st_mode & S_IFMT) == S_IFDIR else {
            return TartVMAdvisory(status: .error, rootPath: rootPath)
        }

        let reader = DirectoryReader()
        var vmDirs: [(name: String, path: String, modified: Int)] = []
        let complete = reader.read(rootPath) { namePtr, entry in
            guard entry.kind == .directory else { return }
            let name = String(cString: namePtr)
            guard name != ".", name != "..", !name.hasPrefix(".") else { return }
            vmDirs.append((name: name, path: rootPath + "/" + name, modified: entry.modified))
        }
        if !complete, reader.readError != nil && vmDirs.isEmpty {
            return TartVMAdvisory(status: .error, rootPath: rootPath)
        }

        let currentDate = now()
        var vms: [TartVMInfo] = []

        for vmDir in vmDirs {
            var vmDirInfo = stat()
            guard lstat(vmDir.path, &vmDirInfo) == 0, (vmDirInfo.st_mode & S_IFMT) == S_IFDIR else { continue }
            let vmDevice = vmDirInfo.st_dev
            var logicalTotal: Int64 = 0
            var allocatedTotal: Int64 = 0
            var nonImageAllocated: Int64 = 0
            var imagePrivateTotal: Int64 = 0
            var sawDiskImage = false
            var allImagesHavePrivate = true
            var anySharedBlocks = false
            var newestSec = vmDir.modified

            var stack: [String] = [vmDir.path]
            while let folder = stack.popLast() {
                var folderInfo = stat()
                guard lstat(folder, &folderInfo) == 0,
                      (folderInfo.st_mode & S_IFMT) == S_IFDIR,
                      folderInfo.st_dev == vmDevice else { continue }
                newestSec = max(newestSec, folderInfo.st_mtimespec.tv_sec)

                var subdirs: [String] = []
                _ = reader.read(folder) { namePtr, entry in
                    let name = String(cString: namePtr)
                    guard name != ".", name != ".." else { return }
                    let childPath = folder + "/" + name
                    newestSec = max(newestSec, entry.modified)
                    switch entry.kind {
                    case .directory:
                        subdirs.append(childPath)
                    case .file:
                        let lowerName = name.lowercased()
                        let isDiskImage = lowerName == "disk.img" || lowerName.hasSuffix(".img")
                        if isDiskImage, let stats = apfsImageInspector(childPath) {
                            sawDiskImage = true
                            logicalTotal += stats.logicalBytes
                            allocatedTotal += stats.allocatedBytes
                            if stats.mayShareBlocks { anySharedBlocks = true }
                            if let priv = stats.privateBytes {
                                let clamped = min(priv, stats.allocatedBytes)
                                imagePrivateTotal += clamped
                                if clamped < stats.allocatedBytes { anySharedBlocks = true }
                            } else {
                                allImagesHavePrivate = false
                            }
                        } else {
                            var fileInfo = stat()
                            guard lstat(childPath, &fileInfo) == 0, (fileInfo.st_mode & S_IFMT) == S_IFREG else { return }
                            let logical = max(0, Int64(fileInfo.st_size))
                            let fallbackBlocks = max(0, Int64(fileInfo.st_blocks) * 512)
                            let allocated = max(0, DirectoryReader.allocatedSize(childPath) ?? (entry.allocated > 0 ? entry.allocated : fallbackBlocks))
                            logicalTotal += logical
                            allocatedTotal += allocated
                            nonImageAllocated += allocated
                        }
                    case .other:
                        break
                    }
                }
                stack.append(contentsOf: subdirs)
            }

            let privateTotal: Int64? = {
                if sawDiskImage {
                    return allImagesHavePrivate ? min(nonImageAllocated + imagePrivateTotal, allocatedTotal) : nil
                }
                return allocatedTotal
            }()
            let sharesBlocks = anySharedBlocks || (privateTotal.map { $0 < allocatedTotal } ?? false)
            let lastModified = newestSec > 0 ? Date(timeIntervalSince1970: TimeInterval(newestSec)) : nil
            let idleDays = lastModified.map { max(0, Int(currentDate.timeIntervalSince($0) / 86_400)) }

            vms.append(TartVMInfo(
                name: vmDir.name,
                path: vmDir.path,
                logicalBytes: logicalTotal,
                allocatedBytes: allocatedTotal,
                privateBytes: privateTotal,
                sharesBlocks: sharesBlocks,
                lastModified: lastModified,
                idleDays: idleDays,
                deleteCommand: Self.tartDeleteCommand(for: vmDir.name)
            ))
        }

        vms.sort { ($0.allocatedBytes, $1.name) > ($1.allocatedBytes, $0.name) }
        return TartVMAdvisory(status: .available, rootPath: rootPath, vms: vms)
    }

    // MARK: - 4. Feishu / Lark & WeChat Media Cache Guidance

    public func inspectIMMedia() -> IMMediaAdvisory {
        let hasFDA = fullDiskAccess ?? SpaceScanner.hasFullDiskAccess(home: home)
        let wechatPaths = [
            home + "/Library/Containers/com.tencent.xinWeChat/Data/Library/Application Support/com.tencent.xinWeChat",
            home + "/Library/Containers/com.tencent.xinWeChat/Data/Documents/xwechat_files",
        ]
        let larkPaths = [
            home + "/Library/Application Support/LarkShell",
            home + "/Library/Application Support/LarkInternational",
        ]

        let wechatFootprint: IMMediaAppFootprint = {
            guard hasFDA else {
                return IMMediaAppFootprint(kind: .wechat, paths: wechatPaths, totalBytes: 0, permissionRequired: true, present: false)
            }
            return measureIMFootprint(kind: .wechat, paths: wechatPaths)
        }()

        let larkFootprint = measureIMFootprint(kind: .feishuLark, paths: larkPaths)
        return IMMediaAdvisory(apps: [wechatFootprint, larkFootprint])
    }

    private func measureIMFootprint(kind: IMMediaAppKind, paths: [String]) -> IMMediaAppFootprint {
        let reader = DirectoryReader()
        var totalBytes: Int64 = 0
        var existingPaths: [String] = []
        var permissionRequired = false
        var linked: Set<UInt64> = []
        var clones: Set<UInt64> = []

        Self.withDatalessMaterializationDisabled {
            for path in paths {
                var info = stat()
                if lstat(path, &info) != 0 {
                    let code = errno
                    if code == EPERM || code == EACCES { permissionRequired = true }
                    continue
                }
                guard (info.st_mode & S_IFMT) == S_IFDIR else { continue }
                existingPaths.append(path)
                let walk = walkLocalDirectory(
                    at: path,
                    rootDevice: info.st_dev,
                    reader: reader,
                    linked: &linked,
                    clones: &clones
                )
                totalBytes += walk.bytes
                if walk.permissionDenied { permissionRequired = true }
            }
        }

        return IMMediaAppFootprint(
            kind: kind,
            paths: existingPaths.isEmpty ? paths : existingPaths,
            totalBytes: totalBytes,
            permissionRequired: permissionRequired && totalBytes == 0,
            present: !existingPaths.isEmpty
        )
    }

    // MARK: - Shared Local Physical Walk

    private struct LocalWalkResult {
        var bytes: Int64 = 0
        var files: Int = 0
        var newest: Int = 0
        var skippedDataless: Int = 0
        var unreadable: Int = 0
        var permissionDenied: Bool = false
    }

    private func walkLocalDirectory(
        at root: String,
        rootDevice: dev_t,
        reader: DirectoryReader,
        linked: inout Set<UInt64>,
        clones: inout Set<UInt64>
    ) -> LocalWalkResult {
        var result = LocalWalkResult()
        var stack: [String] = [root]

        while let folder = stack.popLast() {
            var folderInfo = stat()
            if lstat(folder, &folderInfo) != 0 {
                let code = errno
                if code == EPERM || code == EACCES {
                    result.permissionDenied = true
                    result.unreadable += 1
                }
                continue
            }
            guard (folderInfo.st_mode & S_IFMT) == S_IFDIR,
                  folderInfo.st_dev == rootDevice,
                  !DirectoryReader.isDatalessFlags(folderInfo.st_flags) else {
                if DirectoryReader.isDatalessFlags(folderInfo.st_flags) { result.skippedDataless += 1 }
                continue
            }

            var subdirs: [String] = []
            let complete = reader.read(folder) { namePtr, entry in
                let name = String(cString: namePtr)
                if name == "." || name == ".." { return }
                let childPath = folder + "/" + name
                if datalessPredicate?(childPath) == true {
                    result.skippedDataless += 1
                    return
                }
                result.newest = max(result.newest, entry.modified)
                switch entry.kind {
                case .directory:
                    subdirs.append(childPath)
                case .file:
                    result.files += 1
                    result.bytes += Self.accountedBytes(
                        allocated: entry.allocated,
                        fileID: entry.fileID,
                        links: entry.links,
                        cloneID: entry.cloneID,
                        cloneRefs: entry.cloneRefs,
                        linked: &linked,
                        clones: &clones
                    )
                case .other:
                    break
                }
            }
            result.skippedDataless += reader.skippedDataless
            if !complete, let err = reader.readError {
                result.unreadable += 1
                if err == EPERM || err == EACCES {
                    result.permissionDenied = true
                }
            }
            stack.append(contentsOf: subdirs)
        }
        return result
    }

    static func accountedBytes(
        allocated: Int64,
        fileID: UInt64,
        links: UInt32,
        cloneID: UInt64,
        cloneRefs: UInt32,
        linked: inout Set<UInt64>,
        clones: inout Set<UInt64>
    ) -> Int64 {
        let clamped = max(0, allocated)
        if links > 1 {
            guard linked.insert(fileID).inserted else { return 0 }
            if cloneRefs > 1 {
                return clones.insert(cloneID).inserted ? clamped : 0
            }
            return clamped
        }
        if cloneRefs > 1 {
            guard clones.insert(cloneID).inserted else { return 0 }
            return clamped
        }
        return clamped
    }
}
