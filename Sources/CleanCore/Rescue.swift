import CryptoKit
import Darwin
import Foundation
import Synchronization

/// 保全：把只存在这里的内容打包，解出来逐字节核对无误，才把原文件夹移到废纸篓。
///
/// 打包的是整个文件夹（含 .git），只略过能重新生成的依赖和构建产物，因此不需要逐种情况判断哪些算未保存。
extension Cleaner {
    /// Blocks until rescue finishes; call off the main thread.
    public func rescue(_ item: Item, customRoots: [String] = [], onStage: @escaping @Sendable (RescueStage) -> Void = { _ in }) -> CleanOutcome {
        guard operationLock.try() else { return .failed("busy") }
        defer { operationLock.unlock() }
        stopped.store(false, ordering: .sequentiallyConsistent)
        guard !Task.isCancelled else { return .failed("cancelled") }
        gitSession.reset()
        return GitSessions.bind(gitSession) {
            rescueBound(item, customRoots: customRoots, onStage: onStage)
        }
    }

    private func rescueBound(_ item: Item, customRoots: [String], onStage: @escaping @Sendable (RescueStage) -> Void) -> CleanOutcome {
        let effectiveRoots = Array(Set(options.customRoots + customRoots)).map(Scanner.canonical)
        guard let identity = Identity(item.path) else { return .skipped(.missing) }
        guard item.inode != 0, identity.inode == item.inode else { return .skipped(.changed) }
        let rescuableKind = item.kind == .temporary || item.kind == .worktree || (item.kind == .folderItem && !item.repositories.isEmpty)
        guard rescuableKind, isAllowed(item, identity, customRoots: effectiveRoots) else { return .skipped(.notAllowed) }
        if isStopped { return .failed("cancelled") }
        guard let before = rescan(item, cancellable: true) else {
            return isStopped ? .failed("cancelled") : .skipped(.changed)
        }
        guard let fresh = before.items.first(where: { $0.path == item.path }) else { return .skipped(.changed) }
        if isStopped { return .failed("cancelled") }
        if case .usedBy(let name)? = fresh.reasons.first { return .skipped(.usedBy(name)) }
        let blockers = (fresh.reasons + item.reasons.filter { $0 == .lendsObjects }).filter { !$0.canBeRescued }
        guard blockers.isEmpty, !Self.hasMount(inside: item.path) else { return .skipped(.cannotRescue(blockers)) }

        let skipped = before.items.filter { $0.kind == .artifact && $0.verdict == .safe && !$0.path.contains("\n") }.map { String($0.path.dropFirst(item.path.count + 1)) }
        let packedItems = Self.packed(before, item.path), bytes = packedItems.reduce(0) { $0 + $1.size }
        guard Self.freeSpace(support) > bytes * 2 + 500_000_000 else { return .skipped(.notEnoughSpace) }

        let source: CleanSource = item.kind == .folderItem || !effectiveRoots.isEmpty ? .customFolder : .devAI
        let work = support.appendingPathComponent("Working/" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: work) }
        do {
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            if isStopped { return .failed("cancelled") }
            onStage(.packing)
            if isStopped { return .failed("cancelled") }
            let packed = work.appendingPathComponent("backup.aar"), list = work.appendingPathComponent("skip.txt")
            try Data(skipped.joined(separator: "\n").utf8).write(to: list)
            try runArchiver(["archive", "-d", item.path, "-o", packed.path, "-a", "lzfse"] + (skipped.isEmpty ? [] : ["-exclude-path-list", list.path]))

            if isStopped { return .failed("cancelled") }
            onStage(.verifying)
            if isStopped { return .failed("cancelled") }
            let copy = work.appendingPathComponent("copy")
            try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true)
            try runArchiver(["extract", "-i", packed.path, "-d", copy.path])
            guard try Manifest(item.path, skipping: Set(skipped), isCancelled: { self.isStopped })
                    == Manifest(copy.path, skipping: [], isCancelled: { self.isStopped }) else {
                throw CleanFailure(message: "verify")
            }

            if isStopped { return .failed("cancelled") }
            onStage(.moving)
            if isStopped { return .failed("cancelled") }
            guard let again = rescan(item, cancellable: true) else {
                return isStopped ? .failed("cancelled") : .skipped(.changed)
            }
            guard let after = again.items.first(where: { $0.path == item.path }), after.inode == fresh.inode, after.verdict != .inUse,
                  zip(Self.packed(again, item.path), packedItems).allSatisfy({ $0.path == $1.path && $0.files == $1.files && $0.size == $1.size && $0.modified == $1.modified }),
                  Self.packed(again, item.path).count == packedItems.count else { return .skipped(.changed) }
            if isStopped { return .failed("cancelled") }

            let folder = support.appendingPathComponent("Rescued")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let backup = folder.appendingPathComponent("\(item.label.replacingOccurrences(of: ":", with: "-"))-\(UUID().uuidString.prefix(8)).aar")
            try Self.flush(packed.path)
            if isStopped { return .failed("cancelled") }
            try Self.move(packed.path, backup.path)
            chmod(backup.path, 0o600)
            var record = CleanRecord(path: item.path, kind: item.kind, label: item.label, freed: 0, method: .trashed, inode: fresh.inode, archive: backup.path, source: source)
            guard History(support).append(record) else {
                try? FileManager.default.removeItem(at: backup)
                throw CleanFailure(message: "history")
            }
            do {
                var target = fresh
                target.kind = item.kind
                record = try discard(target, archive: backup.path, id: record.id, source: source)
            } catch {
                History(support).remove(record.id)
                try? FileManager.default.removeItem(at: backup)
                throw error
            }
            record.freed = max(0, fresh.freed - Int64((try? backup.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?.totalFileAllocatedSize ?? 0))
            History(support).append(record)
            return .done(record)
        } catch let error as CleanFailure {
            return .failed(error.message)
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    private static func packed(_ result: ScanResult, _ path: String) -> [Item] {
        result.items.filter { $0.path == path || $0.kind == .artifact && $0.verdict != .safe }.sorted { $0.path < $1.path }
    }

    /// Forces restore unpacking into a sibling staging folder on the destination volume (for testing).
    var forceSiblingStageForRestore: Bool {
        get { siblingStageOverride }
        set { siblingStageOverride = newValue }
    }

    func unpack(_ archive: String, to path: String) throws {
        guard Self.verifyNoSymlinkAncestors(of: path) == 0 else { throw RestoreFailure.denied }
        let destinationParent = (path as NSString).deletingLastPathComponent
        let destDevice = Identity(destinationParent)?.device
        let supportDevice = Identity(support.path)?.device ?? Identity(support.deletingLastPathComponent().path)?.device
        let useSiblingStage = forceSiblingStageForRestore || (destDevice != nil && supportDevice != nil && destDevice != supportDevice)
        let work: URL
        if useSiblingStage {
            work = URL(fileURLWithPath: destinationParent).appendingPathComponent(".modaclean-restore-" + UUID().uuidString)
        } else {
            work = support.appendingPathComponent("Working/" + UUID().uuidString)
        }
        defer { try? FileManager.default.removeItem(at: work) }
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let copy = work.appendingPathComponent("copy").path
        try FileManager.default.createDirectory(atPath: copy, withIntermediateDirectories: true)
        try runArchiver(["extract", "-i", archive, "-d", copy], cancellable: false)
        do {
            try Self.move(copy, path)
        } catch {
            if Self.verifyNoSymlinkAncestors(of: path) == ELOOP {
                throw RestoreFailure.denied
            }
            throw error
        }
    }

    static func freeSpace(_ url: URL) -> Int64 {
        var info = statfs()
        guard statfs(url.deletingLastPathComponent().path, &info) == 0 else { return 0 }
        return Int64(info.f_bavail) * Int64(info.f_bsize)
    }

    /// 等数据真正落盘，再去动原文件。
    private static func flush(_ path: String) throws {
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { throw CleanFailure(message: "flush") }
        defer { close(fd) }
        guard fcntl(fd, F_FULLFSYNC) != -1 else { throw CleanFailure(message: "flush") }
    }

    private func runArchiver(_ arguments: [String], cancellable: Bool = true) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: archiver)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        if cancellable {
            try activeLock.withLock {
                if isStopped { throw CleanFailure(message: "cancelled") }
                try process.run()
                activeProcess = process
            }
        } else {
            try process.run()
        }
        defer {
            if cancellable {
                activeLock.withLock {
                    if activeProcess === process { activeProcess = nil }
                }
            }
        }
        process.waitUntilExit()
        if cancellable, isStopped {
            throw CleanFailure(message: "cancelled")
        }
        guard process.terminationReason == .exit, process.terminationStatus == 0 else { throw CleanFailure(message: "archive") }
    }
}

extension Reason {
    /// 打包能不能保住它。
    public var canBeRescued: Bool {
        switch self {
        // 别的工作树依赖它的 .git，搬走就都坏了；读不全的内容也无从保全。
        case .usedBy, .hasWorktrees, .unchecked, .unreadable, .lendsObjects, .borrowsObjects, .agentDatabaseAdvisory, .recentlyModifiedAgent, .recentlyModifiedUpdater: false
        default: true
        }
    }
}

/// 文件夹内容的清单：路径、类型、权限和内容摘要。
struct Manifest: Equatable {
    private var entries: [String: String] = [:]

    init(_ root: String, skipping: Set<String>, isCancelled: @escaping @Sendable () -> Bool = { false }) throws {
        var files: [(String, mode_t)] = []
        var pending = [""]
        while let folder = pending.popLast() {
            if isCancelled() { throw CleanFailure(message: "cancelled") }
            for name in try FileManager.default.contentsOfDirectory(atPath: folder.isEmpty ? root : root + "/" + folder) {
                if isCancelled() { throw CleanFailure(message: "cancelled") }
                let path = folder.isEmpty ? name : folder + "/" + name
                if skipping.contains(path) { continue }
                var info = stat()
                guard lstat(root + "/" + path, &info) == 0 else { throw CleanFailure(message: "read") }
                switch info.st_mode & S_IFMT {
                case S_IFDIR:
                    entries[path] = "d\(info.st_mode)"
                    pending.append(path)
                case S_IFLNK: entries[path] = "l" + (try FileManager.default.destinationOfSymbolicLink(atPath: root + "/" + path))
                case S_IFREG: files.append((path, info.st_mode))
                // 套接字和管道没有内容，归档工具也不收。
                case S_IFSOCK, S_IFIFO: break
                default: throw CleanFailure(message: "read")
                }
            }
        }
        let chunkSize = 1 << 20
        let workerCount = min(files.count, min(4, max(2, ProcessInfo.processInfo.activeProcessorCount)))
        let nextIndex = Atomic(0)
        let cancelled = Atomic(false)
        let readFailed = Atomic(false)
        var digests = [String?](repeating: nil, count: files.count)
        if workerCount > 0 {
            digests.withUnsafeMutableBufferPointer { buffer in
                nonisolated(unsafe) let buffer = buffer
                DispatchQueue.concurrentPerform(iterations: workerCount) { _ in
                    var chunk = [UInt8](repeating: 0, count: chunkSize)
                    while true {
                        if isCancelled() {
                            cancelled.store(true, ordering: .relaxed)
                            return
                        }
                        if readFailed.load(ordering: .relaxed) { return }
                        let index = nextIndex.wrappingAdd(1, ordering: .relaxed).oldValue
                        guard index < files.count else { return }
                        let fullPath = root + "/" + files[index].0
                        let fd = open(fullPath, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
                        guard fd >= 0 else {
                            readFailed.store(true, ordering: .relaxed)
                            return
                        }
                        defer { close(fd) }
                        var st = stat()
                        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
                            readFailed.store(true, ordering: .relaxed)
                            return
                        }
                        var hasher = SHA256()
                        var failed = false
                        chunk.withUnsafeMutableBytes { raw in
                            guard let base = raw.baseAddress else { failed = true; return }
                            while true {
                                if isCancelled() {
                                    cancelled.store(true, ordering: .relaxed)
                                    failed = true
                                    return
                                }
                                if readFailed.load(ordering: .relaxed) {
                                    failed = true
                                    return
                                }
                                let count = read(fd, base, chunkSize)
                                if count == 0 { break }
                                if count < 0 {
                                    if errno == EINTR || errno == EAGAIN { continue }
                                    failed = true
                                    readFailed.store(true, ordering: .relaxed)
                                    return
                                }
                                hasher.update(bufferPointer: UnsafeRawBufferPointer(start: base, count: count))
                            }
                        }
                        if !failed {
                            buffer[index] = hasher.finalize().description
                        }
                    }
                }
            }
        }
        if cancelled.load(ordering: .relaxed) || isCancelled() {
            throw CleanFailure(message: "cancelled")
        }
        if readFailed.load(ordering: .relaxed) {
            throw CleanFailure(message: "read")
        }
        for (file, digest) in zip(files, digests) {
            guard let digest else { throw CleanFailure(message: "read") }
            entries[file.0] = "f\(file.1)\(digest)"
        }
    }
}
