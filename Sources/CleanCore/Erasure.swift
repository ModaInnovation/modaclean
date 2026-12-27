import Darwin
import Foundation
import Synchronization

/// Only present until a staged cache has been verifiably removed.
public struct EraseProgress: Codable, Equatable, Sendable {
    public enum Issue: String, Codable, Sendable { case stopped, denied, changed, io, history, unknown }
    let device: dev_t
    let estimate: Int64
    public var total: Int?
    public var removed = 0
    public var issue: Issue?

    public var remaining: Int? {
        guard let total, total > removed else { return nil }
        return total - removed
    }
}

/// The UI samples these counters. No per-file events or work on the main queue.
public final class RemovalCounter: Sendable {
    private let files = Atomic<Int>(0)
    private let entries = Atomic<Int>(0)
    public var removed: Int { files.load(ordering: .relaxed) }
    public var processed: Int { entries.load(ordering: .relaxed) }

    func count(file: Bool) {
        if file { files.wrappingAdd(1, ordering: .relaxed) }
        entries.wrappingAdd(1, ordering: .relaxed)
    }
}

/// Pin each parent while walking it. Never reopen a descendant through a path that
/// might have acquired a symlink, and never retry a failed subtree by walking it again.
private final class Erasure: @unchecked Sendable {
    let device: dev_t
    let counter: RemovalCounter
    let stopped: () -> Bool
    let error = Atomic<Int32>(0)

    init(device: dev_t, counter: RemovalCounter, stopped: @escaping () -> Bool) {
        self.device = device
        self.counter = counter
        self.stopped = stopped
    }

    var interrupted: Bool { stopped() || error.load(ordering: .relaxed) != 0 }

    func fail(_ code: Int32 = errno) {
        _ = error.compareExchange(expected: 0, desired: code == 0 ? EIO : code, ordering: .relaxed)
    }

    func remove(_ parent: Int32, _ name: UnsafePointer<CChar>, inode: UInt64, depth: Int) {
        guard !interrupted else { return }
        var info = stat()
        guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return fail() }
        guard info.st_dev == device, info.st_ino == inode else { return fail(ESTALE) }
        let type = info.st_mode & S_IFMT
        let directory = type == S_IFDIR
        if directory {
            guard depth < 256 else { return fail(ELOOP) }
            let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { return fail() }
            defer { close(fd) }
            var opened = stat()
            guard fstat(fd, &opened) == 0, opened.st_ino == inode, opened.st_dev == device else { return fail(ESTALE) }
            if info.st_flags & UInt32(UF_IMMUTABLE | UF_APPEND) != 0 { fchflags(fd, 0) }
            if info.st_mode & S_IRWXU != S_IRWXU { fchmod(fd, info.st_mode | S_IRWXU) }
            children(fd, depth: depth)
            guard !interrupted else { return }
        } else if depth == 0 && type != S_IFREG {
            return fail(ESTALE)
        }

        func unlinkChecked() -> Int32 {
            var current = stat()
            guard fstatat(parent, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
                  current.st_dev == device, current.st_ino == inode else {
                errno = ESTALE
                return -1
            }
            return unlinkat(parent, name, directory ? AT_REMOVEDIR : 0)
        }
        if Cleaner.retryTransient(isStopped: { self.interrupted }, unlinkChecked) != 0 {
            guard errno == EPERM, type == S_IFREG, info.st_flags & UInt32(UF_IMMUTABLE | UF_APPEND) != 0 else { return fail() }
            let fd = openat(parent, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { return fail() }
            defer { close(fd) }
            var opened = stat()
            guard fstat(fd, &opened) == 0, opened.st_ino == inode, opened.st_dev == device else { return fail(ESTALE) }
            guard fchflags(fd, 0) == 0 else { return fail() }
            let result = Cleaner.retryTransient(isStopped: { self.interrupted }, unlinkChecked)
            let code = errno
            if opened.st_nlink > 1 || result != 0 { fchflags(fd, opened.st_flags) }
            if result != 0 { return fail(code) }
        }
        counter.count(file: type == S_IFREG)
    }

    private func children(_ fd: Int32, depth: Int) {
        let copy = fcntl(fd, F_DUPFD_CLOEXEC, 0)
        guard copy >= 0 else { return fail() }
        guard let stream = fdopendir(copy) else { close(copy); return fail() }
        defer { closedir(stream) }
        let lock = NSLock()
        func next() -> dirent? {
            lock.withLock {
                errno = 0
                let entry = readdir(stream)?.pointee
                if entry == nil && errno != 0 { fail() }
                return entry
            }
        }
        func walk() {
            while !interrupted, var entry = next() {
                withUnsafeBytes(of: &entry.d_name) { bytes in
                    let name = bytes.bindMemory(to: CChar.self).baseAddress!
                    guard strcmp(name, ".") != 0, strcmp(name, "..") != 0 else { return }
                    remove(fd, name, inode: entry.d_ino, depth: depth + 1)
                }
            }
        }
        if depth == 0 {
            DispatchQueue.concurrentPerform(iterations: Cleaner.eraseWorkerLimit) { _ in walk() }
        } else {
            walk()
        }
    }
}

extension Cleaner {
    @discardableResult
    static func eraseTree(_ path: String, inode: UInt64? = nil, device: dev_t? = nil,
                          counter: RemovalCounter = RemovalCounter(), isStopped: @escaping () -> Bool = { false }) -> EraseProgress.Issue? {
        guard !isStopped() else { return .stopped }
        guard let root = Identity(path), !root.isSymlink, root.inode == (inode ?? root.inode),
              root.device == (device ?? root.device), !hasMount(inside: path) else { return .changed }
        let parent = open((path as NSString).deletingLastPathComponent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard parent >= 0 else { return .denied }
        defer { close(parent) }
        var info = stat()
        guard fstat(parent, &info) == 0, info.st_dev == root.device else { return .changed }
        let task = Erasure(device: root.device, counter: counter, stopped: isStopped)
        task.remove(parent, (path as NSString).lastPathComponent, inode: root.inode, depth: 0)
        let code = task.error.load(ordering: .relaxed)
        if code == 0, counter.processed > 0, Identity(path) == nil, errno == ENOENT { return nil }
        if isStopped() { return .stopped }
        switch code {
        case EACCES, EPERM, EROFS: return .denied
        case ELOOP, ESTALE, ENOENT, ENOTEMPTY: return .changed
        default: return .io
        }
    }
}
