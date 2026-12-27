import CryptoKit
import Darwin
import Foundation
import Synchronization

/// Keep only a digest per directory during the batch scan. Build the actual
/// deletion list after acquiring a slot, while comparing every directory.
final class EraseChecks: Sendable {
    private let digests = Mutex<[String: Data]>([:])

    func record(_ children: [EraseTarget], at path: String) {
        let digest = EraseTarget.digest(children)
        digests.withLock { $0[path] = digest }
    }

    func matches(_ digest: Data, at path: String) -> Bool {
        digests.withLock { $0[path] == digest }
    }
}

/// Each target has one writer during erasure. Inspect the remaining set only
/// after the workers have joined. Never learn new targets from a staged tree.
final class EraseTarget {
    let name: String
    let inode: UInt64
    let kind: Entry.Kind
    private let modified: timespec
    private let changed: timespec?
    private(set) var children: [EraseTarget] = []
    private var originalDigest = Data()
    var erased = false

    init(name: String, entry: Entry) {
        self.name = name
        inode = entry.fileID
        kind = entry.kind
        modified = timespec(tv_sec: entry.modified, tv_nsec: entry.modifiedNS)
        // Unlinking another name changes a hard link's ctime.
        changed = entry.links > 1 ? nil : entry.changed
    }

    func matches(_ info: stat, device: dev_t, checkChange: Bool = true) -> Bool {
        guard info.st_dev == device, info.st_ino == inode else { return false }
        let type = info.st_mode & S_IFMT
        if kind == .directory { return type == S_IFDIR }
        guard (type == S_IFREG) == (kind == .file), type != S_IFDIR,
              info.st_mtimespec.tv_sec == modified.tv_sec, info.st_mtimespec.tv_nsec == modified.tv_nsec else { return false }
        guard checkChange, let changed else { return true }
        return info.st_ctimespec.tv_sec == changed.tv_sec && info.st_ctimespec.tv_nsec == changed.tv_nsec
    }

    static func read(_ path: String, inode: UInt64, device: dev_t, checks: EraseChecks? = nil,
                     isStopped: () -> Bool) -> EraseTarget? {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_dev == device, info.st_ino == inode else { return nil }
        let directory = info.st_mode & S_IFMT == S_IFDIR
        guard directory || info.st_mode & S_IFMT == S_IFREG else { return nil }
        let root = EraseTarget(name: "", entry: Entry(kind: directory ? .directory : .file,
            modified: info.st_mtimespec.tv_sec, modifiedNS: info.st_mtimespec.tv_nsec, fileID: inode))
        if !directory { return checks == nil ? root : nil }
        let reader = DirectoryReader()
        var pending = [(path, root)]
        while let (folder, target) = pending.popLast() {
            guard !isStopped(), let id = Identity(folder), id.isDirectory, id.device == device, id.inode == target.inode else { return nil }
            var valid = true
            let complete = reader.read(folder, verifying: true, isStopped: isStopped) { ptr, entry in
                guard entry.fileID != 0, entry.changed != nil, let name = String(validatingUTF8: ptr) else {
                    valid = false
                    return
                }
                let child = EraseTarget(name: name, entry: entry)
                target.children.append(child)
                if child.kind == .directory { pending.append((folder + "/" + name, child)) }
            }
            guard complete, valid, !isStopped() else { return nil }
            target.originalDigest = digest(target.children)
            if let checks, !checks.matches(target.originalDigest, at: folder) { return nil }
        }
        return root
    }

    /// Names are NUL-terminated, all other fields fixed-width. Directory times
    /// change as we unlink children, so bind each directory to its own contents.
    static func digest(_ children: [EraseTarget]) -> Data {
        var data = Data()
        for child in children.sorted(by: ordered) where !child.erased {
            data.append(contentsOf: child.name.utf8)
            data.append(0)
            let directory = child.kind == .directory
            let fields = (child.inode, directory ? 0 : (child.kind == .file ? 1 : 2),
                          directory ? 0 : child.modified.tv_sec, directory ? 0 : child.modified.tv_nsec,
                          directory ? 0 : child.changed?.tv_sec ?? 0, directory ? 0 : child.changed?.tv_nsec ?? 0)
            withUnsafeBytes(of: fields) { data.append(contentsOf: $0) }
        }
        return Data(SHA256.hash(data: data))
    }

    private static func ordered(_ a: EraseTarget, _ b: EraseTarget) -> Bool {
        a.inode != b.inode ? a.inode < b.inode : a.name.utf8.lexicographicallyPrecedes(b.name.utf8)
    }

    func remainingDigest() -> Data {
        var hash = SHA256()
        var pending = [self]
        while let folder = pending.popLast() {
            withUnsafeBytes(of: folder.inode) { hash.update(bufferPointer: $0) }
            let changed = folder.children.contains { $0.erased }
            hash.update(data: changed ? Self.digest(folder.children) : folder.originalDigest)
            pending += folder.children.filter { $0.kind == .directory && !$0.erased }.sorted(by: Self.ordered)
        }
        return Data(hash.finalize())
    }
}
