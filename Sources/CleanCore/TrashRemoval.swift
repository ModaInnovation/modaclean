import Darwin
import Foundation

/// Counts directory entries, including the selected root. Older interruptions may have no count.
public struct TrashProgress: Codable, Equatable, Sendable {
    public var total: Int?
    public var removed: Int?
    public var locationUnknown = false
}

/// Built during the final full read. Never discover new deletion targets after staging.
final class TrashRemoval {
    struct Target {
        let suffix: String
        let inode: UInt64
        let directory: Bool
        let file: Bool
    }

    private let rootLength: Int
    private let device: Int32?
    private(set) var targets: [Target] = []

    init(_ item: Item) {
        rootLength = item.path.count
        device = item.device
    }

    func include(_ path: String, inode: UInt64) -> Bool {
        let protected = UInt32(UF_IMMUTABLE | SF_IMMUTABLE | UF_APPEND | SF_APPEND | SF_RESTRICTED | SF_NOUNLINK | SF_DATALESS)
        guard let id = Identity(path), id.inode == inode, device == nil || id.device == device,
              id.flags & protected == 0, id.isDirectory || id.isRegularFile || id.isSymlink,
              !id.isDirectory || access(path, R_OK | W_OK | X_OK) == 0,
              faccessat(AT_FDCWD, path, _DELETE_OK, AT_SYMLINK_NOFOLLOW) == 0 else { return false }
        targets.append(Target(suffix: String(path.dropFirst(rootLength)), inode: inode, directory: id.isDirectory, file: id.isRegularFile))
        return true
    }
}

extension Cleaner {
    func deleteFromTrash(_ item: Item, removal: TrashRemoval, emit: (CleanEvent) -> Void) throws -> CleanOutcome {
        let history = History(support)
        var record = CleanRecord(path: item.path, kind: item.kind, label: item.label, freed: 0,
                                 method: .deletedFromTrash, inode: item.inode, source: .macJunk)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let pending = staging.appendingPathComponent("pending-" + record.id.uuidString).path
        guard Self.verifyNoSymlinkAncestors(of: pending) == 0 else { return .failed("denied") }
        try Self.move(item.path, pending, allowPermissionChanges: false)
        record.trashPath = pending
        record.trashProgress = TrashProgress(total: removal.targets.count, removed: nil)
        guard let staged = Identity(pending), staged.inode == item.inode,
              item.device == nil || staged.device == item.device else {
            return finishIncomplete(record, removed: 0, failure: "changed")
        }
        // Persist the recovery location before the first unlink. A stop after this boundary
        // finishes this selected item and leaves the next one alone.
        guard history.append(record) else {
            return finishIncomplete(record, removed: 0, failure: "trashHistory")
        }
        if isStopped || Task.isCancelled { return finishIncomplete(record, removed: 0, failure: "cancelled") }
        let counter = RemovalCounter()
        emit(.staged(item))
        emit(.deleting(item, counter))
        var removed = 0
        for target in removal.targets.reversed() {
            guard remove(target, from: pending, device: staged.device) else {
                // A failed syscall alone cannot establish that the tree is intact.
                let count = removed > 0 ? removed : Self.removedEntries(in: pending, total: removal.targets.count)
                return finishIncomplete(record, removed: count, failure: "trashBlocked")
            }
            removed += 1
            counter.count(file: target.file)
        }
        guard Identity(pending) == nil, errno == ENOENT else {
            return finishIncomplete(record, removed: nil, failure: "trashBlocked")
        }
        record.trashPath = nil
        record.trashProgress = nil
        record.freed = item.freed
        return .done(record)
    }

    private func remove(_ target: TrashRemoval.Target, from pending: String, device: dev_t) -> Bool {
        let path = (pending + target.suffix) as NSString
        let parent = open(path.deletingLastPathComponent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard parent >= 0 else { return false }
        defer { close(parent) }
        let name = path.lastPathComponent
        return Self.retryTransient {
            var info = stat()
            guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  info.st_dev == device, info.st_ino == target.inode,
                  (info.st_mode & S_IFMT == S_IFDIR) == target.directory else {
                errno = ESTALE
                return -1
            }
            return removeTrashEntry(parent, name, target.directory)
        } == 0
    }

    private func finishIncomplete(_ original: CleanRecord, removed: Int?, failure: String) -> CleanOutcome {
        var record = original
        if let pending = record.trashPath {
            if Self.verifyNoSymlinkAncestors(of: pending) != 0 || Identity(pending)?.inode != record.inode {
                record.trashProgress?.locationUnknown = true
            } else if Self.verifyNoSymlinkAncestors(of: record.path) == 0,
                      (try? Self.move(pending, record.path, allowPermissionChanges: false)) != nil {
                record.trashPath = nil
            }
        }
        if removed == 0, record.trashPath == nil {
            if failure != "trashHistory" { History(support).remove(record.id) }
            return .failed(failure)
        }
        record.freed = 0
        record.trashProgress?.removed = removed
        return .partial(record)
    }

    /// Never retry irreversible work on launch. Recover only the recorded inode and leave
    /// a replacement at the original path intact, even if that means keeping the staging copy.
    @discardableResult
    func recoverTrash(_ records: [CleanRecord]) -> Set<String> {
        let history = History(support)
        var handled: Set<String> = []
        for var record in records {
            if isStopped || Task.isCancelled { break }
            guard record.kind == .trashItem, record.method == .deletedFromTrash, record.inode != 0,
                  (record.path as NSString).deletingLastPathComponent == home + "/.Trash",
                  let pending = record.trashPath, (pending as NSString).deletingLastPathComponent == staging.path,
                  pending == staging.appendingPathComponent("pending-" + record.id.uuidString).path
                    || (pending as NSString).lastPathComponent.hasPrefix("erase-"),
                  let progress = record.trashProgress else { continue }
            handled.insert(pending)
            guard Self.verifyNoSymlinkAncestors(of: pending) == 0 else { continue }
            var remaining = pending
            if let id = Identity(pending) {
                guard !id.isSymlink, id.inode == record.inode else {
                    record.trashPath = nil
                    record.trashProgress?.locationUnknown = true
                    history.append(record)
                    continue
                }
            } else {
                guard errno == ENOENT else { continue }
                record.trashPath = nil
                remaining = record.path
                guard Self.verifyNoSymlinkAncestors(of: remaining) == 0, Identity(remaining)?.inode == record.inode else {
                    record.trashProgress?.locationUnknown = true
                    history.append(record)
                    continue
                }
            }
            var removed = progress.removed
            if removed == nil, let total = progress.total {
                removed = Self.removedEntries(in: remaining, total: total, isStopped: { self.isStopped || Task.isCancelled })
            }
            if isStopped || Task.isCancelled { break }
            if case .partial(let updated) = finishIncomplete(record, removed: removed, failure: "trashBlocked") {
                history.append(updated)
            }
        }
        return handled
    }

    private static func removedEntries(in root: String, total: Int, isStopped: () -> Bool = { false }) -> Int? {
        guard total > 0, let id = Identity(root), !id.isSymlink else { return nil }
        if !id.isDirectory { return total == 1 ? 0 : nil }
        let reader = DirectoryReader()
        var count = 1
        var directories = [root]
        while let path = directories.popLast() {
            if isStopped() { return nil }
            guard reader.read(path, { name, entry in
                count += 1
                if entry.kind == .directory { directories.append(path + "/" + String(cString: name)) }
            }) else { return nil }
        }
        return count <= total ? total - count : nil
    }
}
