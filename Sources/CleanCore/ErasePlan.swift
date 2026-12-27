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

/// Plans are built serially, but different workers and even different selected
/// roots may unlink names of the same inode. Serialize only those mutations.
final class EraseLinks {
    struct Version: Equatable {
        let count: UInt32
        let seconds: Int
        let nanos: Int

        init(_ count: UInt32, _ changed: timespec) {
            self.count = count
            seconds = changed.tv_sec
            nanos = changed.tv_nsec
        }
    }

    final class Link {
        let initial: Version
        let generation: UInt32
        // A bulk read may race more than one unlink. Keep exactly the
        // transitions we verified, indexed by the number of names removed.
        private let updates = Mutex<[Version]>([])

        init(_ file: EraseTarget) {
            initial = file.version
            generation = file.generation
        }

        func recognizes(_ file: EraseTarget) -> Bool {
            guard generation == file.generation else { return false }
            if file.version == initial { return true }
            let index = Int(initial.count) - Int(file.version.count) - 1
            return updates.withLock { $0.indices.contains(index) && $0[index] == file.version }
        }

        var current: Version { updates.withLock { $0.last ?? initial } }

        func withVersion(_ body: (inout Version) -> Void) {
            updates.withLock { versions in
                let previous = versions.last ?? initial
                var version = previous
                body(&version)
                if version != previous { versions.append(version) }
            }
        }
    }

    private struct Key: Hashable {
        let device: dev_t
        let inode: UInt64
    }
    private var links: [Key: Link] = [:]

    func bind(_ file: EraseTarget, device: dev_t) -> Bool {
        if file.version.count == 1 && links.isEmpty { return true }
        let key = Key(device: device, inode: file.inode)
        if let link = links[key] {
            guard link.recognizes(file) else { return false }
            file.link = link
        } else if file.version.count > 1 {
            guard file.generation != 0 else { return false }
            let link = Link(file)
            links[key] = link
            file.link = link
        }
        return true
    }
}

/// Each target has one writer during erasure. Inspect the remaining set only
/// after the workers have joined. Never learn new targets from a staged tree.
final class EraseTarget {
    let name: String
    let inode: UInt64
    let kind: Entry.Kind
    private let modified: timespec
    private let length: Int64
    let generation: UInt32
    let version: EraseLinks.Version
    fileprivate(set) var link: EraseLinks.Link?
    private(set) var children: [EraseTarget] = []
    private var originalDigest = Data()
    var erased = false

    init(name: String, entry: Entry) {
        self.name = name
        inode = entry.fileID
        kind = entry.kind
        modified = timespec(tv_sec: entry.modified, tv_nsec: entry.modifiedNS)
        length = entry.length
        generation = entry.generation
        version = EraseLinks.Version(entry.links, entry.changed ?? timespec())
    }

    func matches(_ info: stat, device: dev_t, expected: EraseLinks.Version? = nil, checkChange: Bool = true) -> Bool {
        guard info.st_dev == device, info.st_ino == inode else { return false }
        let type = info.st_mode & S_IFMT
        if kind == .directory { return type == S_IFDIR }
        guard (type == S_IFREG) == (kind == .file), type != S_IFDIR,
              info.st_mtimespec.tv_sec == modified.tv_sec, info.st_mtimespec.tv_nsec == modified.tv_nsec else { return false }
        let expected = expected ?? version
        if kind == .file, info.st_size != length || info.st_nlink != expected.count { return false }
        return !checkChange || (info.st_ctimespec.tv_sec == expected.seconds && info.st_ctimespec.tv_nsec == expected.nanos)
    }

    static func read(_ path: String, inode: UInt64, device: dev_t, checks: EraseChecks? = nil,
                     links: EraseLinks = EraseLinks(),
                     isStopped: () -> Bool) -> EraseTarget? {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_dev == device, info.st_ino == inode else { return nil }
        let directory = info.st_mode & S_IFMT == S_IFDIR
        guard directory || info.st_mode & S_IFMT == S_IFREG else { return nil }
        let root = EraseTarget(name: "", entry: Entry(kind: directory ? .directory : .file,
            modified: info.st_mtimespec.tv_sec, modifiedNS: info.st_mtimespec.tv_nsec, changed: info.st_ctimespec,
            length: info.st_size, links: UInt32(info.st_nlink), fileID: inode))
        if !directory { return checks == nil && info.st_nlink == 1 ? root : nil }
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
                if entry.kind == .file, entry.length < 0 || !links.bind(child, device: device) { valid = false }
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
    static func digest(_ children: [EraseTarget], checkpoint: Bool = false) -> Data {
        var data = Data()
        for child in children.sorted(by: ordered) where !child.erased {
            data.append(contentsOf: child.name.utf8)
            data.append(0)
            let directory = child.kind == .directory
            // Compare queued plans with the batch snapshot. Only advance a
            // checkpoint to a version verified on our own open descriptor.
            var version = child.version
            if let link = child.link {
                version = checkpoint ? link.current : link.initial
            }
            // Keep the existing ctime-bound format for single names. The old
            // multi-link format lacked ctime and must never resume implicitly.
            let shared = child.kind == .file && version.count > 1
            let kind = shared ? 3 : (child.kind == .file ? 1 : 2)
            let fields = (child.inode, directory ? 0 : kind,
                          directory ? 0 : child.modified.tv_sec, directory ? 0 : child.modified.tv_nsec,
                          directory ? 0 : version.seconds, directory ? 0 : version.nanos)
            withUnsafeBytes(of: fields) { data.append(contentsOf: $0) }
            if shared {
                withUnsafeBytes(of: (child.length, child.generation, version.count)) { data.append(contentsOf: $0) }
            }
        }
        return Data(SHA256.hash(data: data))
    }

    private static func ordered(_ a: EraseTarget, _ b: EraseTarget) -> Bool {
        a.inode != b.inode ? a.inode < b.inode : a.name.utf8.lexicographicallyPrecedes(b.name.utf8)
    }

    func remainingDigest(checkpoint: Bool = true) -> Data {
        var hash = SHA256()
        var pending = [self]
        while let folder = pending.popLast() {
            withUnsafeBytes(of: folder.inode) { hash.update(bufferPointer: $0) }
            let changed = checkpoint && folder.children.contains { $0.erased || $0.link != nil }
            hash.update(data: changed ? Self.digest(folder.children, checkpoint: true) : folder.originalDigest)
            pending += folder.children.filter { $0.kind == .directory && !$0.erased }.sorted(by: Self.ordered)
        }
        return Data(hash.finalize())
    }
}
