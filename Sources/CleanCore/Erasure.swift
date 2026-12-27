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
    var remainingDigest: Data?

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

/// A directory descriptor stays valid after a rename. Recheck its entire chain
/// from the staging location before entering a directory or mutating an entry.
private final class Erasure: @unchecked Sendable {
    private struct Frame {
        let target: EraseTarget
        let name: String
        let fd: Int32
        var next = 0
    }

    let device: dev_t
    let counter: RemovalCounter
    let stopped: () -> Bool
    let error = Atomic<Int32>(0)
    let basePath: String
    let base: Int32
    let baseInode: UInt64

    init(basePath: String, base: Int32, info: stat, counter: RemovalCounter, stopped: @escaping () -> Bool) {
        self.basePath = basePath
        self.base = base
        self.baseInode = info.st_ino
        self.device = info.st_dev
        self.counter = counter
        self.stopped = stopped
    }

    var interrupted: Bool { stopped() || error.load(ordering: .relaxed) != 0 }

    func fail(_ code: Int32 = errno) {
        _ = error.compareExchange(expected: 0, desired: code == 0 ? EIO : code, ordering: .relaxed)
    }

    private func attached(_ stack: [Frame]) -> Bool {
        var info = stat()
        guard fstatat(AT_FDCWD, basePath, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0,
              info.st_dev == device, info.st_ino == baseInode else { return false }
        var parent = base
        for frame in stack {
            guard fstatat(parent, frame.name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  frame.target.matches(info, device: device) else { return false }
            parent = frame.fd
        }
        return true
    }

    private func enter(_ target: EraseTarget, name: String, stack: [Frame]) -> Frame? {
        guard stack.count < 256, attached(stack) else { fail(ESTALE); return nil }
        let fd = openat(stack.last?.fd ?? base, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { fail(); return nil }
        var info = stat()
        let frame = Frame(target: target, name: name, fd: fd)
        guard fstat(fd, &info) == 0, target.matches(info, device: device) else {
            close(fd)
            fail(ESTALE)
            return nil
        }
        if info.st_flags & UInt32(UF_IMMUTABLE | UF_APPEND) != 0 {
            guard attached(stack + [frame]) else { close(fd); fail(ESTALE); return nil }
            if fchflags(fd, 0) != 0 { fail(); close(fd); return nil }
        }
        if info.st_mode & S_IRWXU != S_IRWXU {
            guard attached(stack + [frame]) else { close(fd); fail(ESTALE); return nil }
            if fchmod(fd, info.st_mode | S_IRWXU) != 0 { fail(); close(fd); return nil }
        }
        return frame
    }

    private func unlink(_ target: EraseTarget, name: String, stack: [Frame]) {
        if let link = target.link {
            link.withVersion { version in
                unlink(target, name: name, stack: stack, version: &version)
            }
        } else {
            var version = target.version
            unlink(target, name: name, stack: stack, version: &version)
        }
    }

    private func unlink(_ target: EraseTarget, name: String, stack: [Frame], version: inout EraseLinks.Version) {
        let parent = stack.last?.fd ?? base
        var fd: Int32 = -1
        defer { if fd >= 0 { close(fd) } }
        func pin() -> stat? {
            guard attached(stack) else { fail(ESTALE); return nil }
            if fd < 0 { fd = openat(parent, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC) }
            guard fd >= 0 else { fail(); return nil }
            var opened = stat()
            guard fstat(fd, &opened) == 0, target.matches(opened, device: device, expected: version) else {
                fail(ESTALE)
                return nil
            }
            return opened
        }
        if target.link != nil, interrupted || pin() == nil { return }
        var flagsChanged = false
        func unlinkChecked() -> Int32 {
            var current = stat()
            guard target.link == nil || DirectoryReader.writeGeneration(fd) == target.generation,
                  attached(stack), fstatat(parent, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
                  target.matches(current, device: device, expected: version, checkChange: !flagsChanged) else {
                errno = ESTALE
                return -1
            }
            return unlinkat(parent, name, target.kind == .directory ? AT_REMOVEDIR : 0)
        }
        if Cleaner.retryTransient(isStopped: { self.interrupted }, unlinkChecked) != 0 {
            guard errno == EPERM, target.kind == .file else { return fail() }
            guard let opened = pin() else { return }
            guard opened.st_flags & UInt32(UF_IMMUTABLE | UF_APPEND) != 0 else { return fail(EPERM) }
            guard attached(stack) else { return fail(ESTALE) }
            guard fchflags(fd, 0) == 0 else { return fail() }
            flagsChanged = true
            let result = Cleaner.retryTransient(isStopped: { self.interrupted }, unlinkChecked)
            let code = errno
            if opened.st_nlink > 1 || result != 0, fchflags(fd, opened.st_flags) != 0 { fail(ESTALE) }
            if result != 0 { return fail(code) }
        }
        target.erased = true
        counter.count(file: target.kind == .file)
        if target.link != nil {
            // Only our own one-name decrement may advance the shared ctime.
            // Read it on the pinned inode, never by rescanning a remaining path.
            var after = stat()
            guard fstat(fd, &after) == 0, UInt32(after.st_nlink) + 1 == version.count else { return fail(ESTALE) }
            let next = EraseLinks.Version(UInt32(after.st_nlink), after.st_ctimespec)
            guard target.matches(after, device: device, expected: next),
                  DirectoryReader.writeGeneration(fd) == target.generation else { return fail(ESTALE) }
            version = next
        }
    }

    func remove(_ target: EraseTarget, name: String) {
        if target.kind == .directory {
            guard !interrupted, let root = enter(target, name: name, stack: []) else { return }
            defer { close(root.fd) }
            let next = Atomic(0)
            DispatchQueue.concurrentPerform(iterations: min(Cleaner.eraseWorkerLimit, target.children.count)) { _ in
                while !self.interrupted {
                    let index = next.wrappingAdd(1, ordering: .relaxed).oldValue
                    guard index < target.children.count else { break }
                    self.walk(target.children[index], root: root)
                }
            }
        }
        guard !interrupted else { return }
        unlink(target, name: name, stack: [])
    }

    /// Iterative postorder. Each worker owns a disjoint subtree and only the
    /// root descriptor is shared. Depth consumes descriptors, not thread stack.
    private func walk(_ first: EraseTarget, root: Frame) {
        var stack = [root]
        defer { for frame in stack.dropFirst() { close(frame.fd) } }
        var next: EraseTarget? = first
        while !interrupted {
            if let target = next {
                if target.kind == .directory {
                    guard let frame = enter(target, name: target.name, stack: stack) else { return }
                    stack.append(frame)
                } else {
                    unlink(target, name: target.name, stack: stack)
                }
            } else {
                guard stack.count > 1 else { return }
                let frame = stack.removeLast()
                close(frame.fd)
                unlink(frame.target, name: frame.name, stack: stack)
            }
            guard stack.count > 1 else { return }
            let i = stack.count - 1
            let index = stack[i].next
            let children = stack[i].target.children
            next = index < children.count ? children[index] : nil
            stack[i].next += 1
        }
    }
}

extension Cleaner {
    @discardableResult
    static func eraseTree(_ path: String, inode: UInt64? = nil, device: dev_t? = nil, plan: EraseTarget? = nil,
                          counter: RemovalCounter = RemovalCounter(), isStopped: @escaping () -> Bool = { false }) -> EraseProgress.Issue? {
        guard let root = Identity(path), !root.isSymlink, root.inode == (inode ?? root.inode),
              root.device == (device ?? root.device), !hasMount(inside: path) else { return .changed }
        guard !isStopped() else { return .stopped }
        let basePath = (path as NSString).deletingLastPathComponent
        let parent = open(basePath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard parent >= 0 else { return .denied }
        defer { close(parent) }
        var info = stat()
        guard fstat(parent, &info) == 0, info.st_dev == root.device else { return .changed }
        guard let plan = plan ?? EraseTarget.read(path, inode: root.inode, device: root.device, isStopped: isStopped),
              plan.inode == root.inode else { return isStopped() ? .stopped : .changed }
        let task = Erasure(basePath: basePath, base: parent, info: info, counter: counter, stopped: isStopped)
        task.remove(plan, name: (path as NSString).lastPathComponent)
        let code = task.error.load(ordering: .relaxed)
        if plan.erased, code == 0, Identity(path) == nil, errno == ENOENT { return nil }
        guard let remaining = Identity(path), remaining.inode == root.inode, remaining.device == root.device else { return .changed }
        switch code {
        case ELOOP, ESTALE, ENOENT, ENOTEMPTY: return .changed
        case EACCES, EPERM, EROFS: return .denied
        default: return isStopped() ? .stopped : .io
        }
    }
}
