import Darwin
import Foundation
import Synchronization

/// 文件夹的身份。路径会被重用，编号不会。
struct Identity: Equatable {
    var device: dev_t
    var inode: UInt64
    var owner: uid_t
    var mode: mode_t

    init?(_ path: String) {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        (device, inode, owner, mode) = (info.st_dev, UInt64(info.st_ino), info.st_uid, info.st_mode)
    }

    var isDirectory: Bool { mode & S_IFMT == S_IFDIR }
}

public struct CleanRecord: Codable, Identifiable, Sendable, Equatable {
    public enum Method: String, Codable, Sendable { case erased, trashed }

    public var id = UUID()
    public var date = Date()
    public var path: String
    public var kind: Kind
    public var label: String
    public var freed: Int64
    public var method: Method
    public var trashPath: String?
    /// 文件夹的身份。废纸篓清空后，同样的路径可能已经是另一个东西。
    var inode: UInt64
    var worktrees: [WorktreeLink] = []
    /// 保全的备份。
    public var archive: String?
    public var restored = false
}

public enum SkipReason: Equatable, Sendable {
    case missing
    /// 扫描之后有变化，需要重新确认。
    case changed
    case usedBy(String)
    /// 不在允许清理的范围内。
    case notAllowed
    /// 有备份无法保全的情况。
    case cannotRescue([Reason])
    case notEnoughSpace
}

public enum CleanOutcome: Equatable, Sendable {
    case done(CleanRecord)
    case skipped(SkipReason)
    case failed(String)
}

public enum RescueStage: Int, Sendable, CaseIterable { case packing, verifying, moving }

public enum CleanEvent: Sendable {
    case started(Item)
    case finished(Item, CleanOutcome)
    /// 文件夹已经全部移走，正在后台释放空间。
    case erasing
}

struct CleanFailure: Error { var message: String }

/// 执行清理。每一项动手前都重新检查，任何一处对不上就跳过；宁可少清，不能错删。
///
/// - 能重新生成的：整个挪进自己的暂存区，核对身份后再删，不会留下删了一半的目录。
/// - 其余的：移到废纸篓。
public final class Cleaner: @unchecked Sendable {
    let options: ScanOptions
    let home: String
    let support: URL
    private let trash: @Sendable (URL) throws -> URL
    /// 系统自带的归档工具，双击就能在访达里解开，不依赖 modaClean。
    var archiver = "/usr/bin/aa"
    private let eraser = OperationQueue()
    private let stopped = Atomic(false)
    /// 上次没做完的，创建时就列好。之后新出现的都是正在进行的工作，不能碰。
    private let leftovers: [URL]

    public static let defaultSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("modaClean")

    public static let systemTrash: @Sendable (URL) throws -> URL = { url in
        var result: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &result)
        guard let result else { throw CleanFailure(message: "trash") }
        return result as URL
    }

    public init(options: ScanOptions = ScanOptions(), support: URL = Cleaner.defaultSupport, trash: @escaping @Sendable (URL) throws -> URL = Cleaner.systemTrash) {
        self.options = options
        self.support = support
        self.trash = trash
        home = Scanner.canonical(options.home)
        leftovers = ["Removing", "Working"].flatMap { name in
            (try? FileManager.default.contentsOfDirectory(at: support.appendingPathComponent(name), includingPropertiesForKeys: nil)) ?? []
        }
        eraser.maxConcurrentOperationCount = 2
        eraser.qualityOfService = .utility
    }

    // MARK: - 清理

    /// 阻塞到全部完成，包括释放空间。须在后台线程调用。
    @discardableResult
    public func clean(_ items: [Item], onEvent: @escaping @Sendable (CleanEvent) -> Void = { _ in }) -> [CleanOutcome] {
        stopped.store(false, ordering: .relaxed)
        // 外层会整个移走，里层就不用单独处理；先动里层还会让外层看起来刚被改过。
        let folders = Set(items.map(\.path))
        let outcomes = items.filter { !$0.hasAncestor(in: folders) }.compactMap { item -> CleanOutcome? in
            if stopped.load(ordering: .relaxed) { return nil }
            onEvent(.started(item))
            let outcome = cleanOne(item)
            if case .done(let record) = outcome { History(support).append(record) }
            onEvent(.finished(item, outcome))
            return outcome
        }
        onEvent(.erasing)
        eraser.waitUntilAllOperationsAreFinished()
        return outcomes
    }

    /// 处理完手上这一项就停，已经移走的不会退回。
    public func stop() { stopped.store(true, ordering: .relaxed) }

    private func cleanOne(_ item: Item) -> CleanOutcome {
        guard item.verdict == .safe || item.verdict == .review else { return .skipped(.notAllowed) }
        if let reason = check(item) { return .skipped(reason) }
        do {
            return .done(try item.isDisposable ? erase(item) : discard(item))
        } catch let error as CleanFailure {
            return .failed(error.message)
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// 动手前的最后一次检查。返回空表示一切和用户确认时一样。
    func check(_ item: Item) -> SkipReason? {
        guard let identity = Identity(item.path) else { return .missing }
        guard item.inode != 0, identity.inode == item.inode else { return .changed }
        guard isAllowed(item, identity) else { return .notAllowed }
        guard !Self.hasMount(inside: item.path) else { return .notAllowed }
        switch item.kind {
        case .browserClone: return Activity.recent().runningBrowser(item.path).map(SkipReason.usedBy)
        case .cache: return Activity.recent().user(of: item.path).map(SkipReason.usedBy)
        case .artifact: if !hasProjectFile(item.path) { return .changed }
        case .temporary, .worktree: break
        }
        guard let fresh = rescan(item)?.items.first(where: { $0.path == item.path }) else { return .changed }
        if case .usedBy(let name)? = fresh.reasons.first { return .usedBy(name) }
        guard fresh.verdict == item.verdict else { return .changed }
        // 需确认的内容用户只对看到的那一版点了头。
        if fresh.verdict == .review, fresh.reasons != item.reasons || fresh.files != item.files || fresh.size != item.size || fresh.modified != item.modified { return .changed }
        return nil
    }

    /// 旁边还有没有能重新生成它的项目文件。
    private func hasProjectFile(_ path: String) -> Bool {
        var markers: Markers = []
        return DirectoryReader().read((path as NSString).deletingLastPathComponent) { file, entry in if entry.kind == .file { markers.formUnion(Markers(file: file)) } }
            && Places.isArtifact((path as NSString).lastPathComponent, markers: markers)
    }

    /// 里面挂着另一块磁盘。跟着删会把那块磁盘清空。
    static func hasMount(inside path: String) -> Bool {
        let count = getfsstat(nil, 0, MNT_NOWAIT)
        guard count > 0 else { return true }
        var mounts = Array(repeating: Darwin.statfs(), count: Int(count) + 8)
        let filled = getfsstat(&mounts, Int32(mounts.count * MemoryLayout<Darwin.statfs>.stride), MNT_NOWAIT)
        guard filled > 0 else { return true }
        return mounts.prefix(Int(filled)).contains { mount in
            withUnsafeBytes(of: mount.f_mntonname) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }.hasPrefix(path + "/")
        }
    }

    func rescan(_ item: Item) -> ScanResult? {
        var options = options
        options.targets = [item]
        return Scanner(options: options).run()
    }

    /// 与扫描规则相互独立的一道闸：就算扫描结果或存档被改过，也删不到这些范围之外。
    func isAllowed(_ item: Item, _ identity: Identity) -> Bool {
        let path = item.path, name = (path as NSString).lastPathComponent, folder = (path as NSString).deletingLastPathComponent
        guard identity.isDirectory, identity.owner == getuid(), Scanner.canonical(path) == path, path != home, !home.hasPrefix(path + "/"),
              let outer = Identity(folder), outer.device == identity.device, Identity(home)?.device == identity.device else { return false }
        for own in [support.path, Bundle.main.bundlePath, FileManager.default.currentDirectoryPath].map(Scanner.canonical) where own == path || own.hasPrefix(path + "/") { return false }
        let temporary = options.userTemporary.map(Scanner.canonical)
        let inHome = path.hasPrefix(home + "/") && !path.hasPrefix(home + "/Library/") && !path.hasPrefix(home + "/.Trash/")
        let roots = options.temporaryRoots.map(Scanner.canonical)
        let inRoots = roots.contains { path.hasPrefix($0 + "/") } || temporary.map { path.hasPrefix($0 + "/") } == true
        switch item.kind {
        case .cache: return Places.caches(home: home).contains { $0.path == path }
        case .browserClone: return name.hasSuffix(".code_sign_clone") && temporary.map { ($0 as NSString).deletingLastPathComponent + "/X" } == folder
        case .artifact: return inHome || inRoots
        case .worktree: return inHome && Scanner.isLinkedWorktree(path)
        case .temporary:
            if folder == temporary { return Places.isKnownTemporary(name) }
            return roots.contains(folder) || inHome && Places.scratchNames.contains((folder as NSString).lastPathComponent)
        }
    }

    // MARK: - 直接删除

    private var staging: URL { support.appendingPathComponent("Removing") }

    private func erase(_ item: Item) throws -> CleanRecord {
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let id = UUID().uuidString, pending = staging.appendingPathComponent("pending-" + id).path, ready = staging.appendingPathComponent("erase-" + id).path
        let folder = (item.path as NSString).deletingLastPathComponent
        var before = stat()
        let known = stat(folder, &before) == 0
        try Self.move(item.path, pending)
        // 检查和挪动之间路径可能被换掉，挪到自己的地盘后再认一次。
        guard Identity(pending)?.inode == item.inode else {
            try? Self.move(pending, item.path)
            throw CleanFailure(message: "changed")
        }
        try Self.move(pending, ready)
        // 抽走依赖不算改过项目，否则所在的文件夹会被当成刚刚动过。
        if known {
            var times = [before.st_atimespec, before.st_mtimespec]
            utimensat(AT_FDCWD, folder, &times, 0)
        }
        eraser.addOperation { Self.eraseTree(ready) }
        return CleanRecord(path: item.path, kind: item.kind, label: item.label, freed: item.freed, method: .erased, inode: item.inode)
    }

    /// 上次没删完就退出时，继续删。只处理已经核对过的，以及没用上的备份半成品。
    public func resume() {
        for folder in leftovers {
            // 挪过来还没来得及核对就退出了，说不准是什么，交给用户。
            if folder.lastPathComponent.hasPrefix("pending-") { _ = try? trash(folder) } else { Self.eraseTree(folder.path) }
        }
    }

    /// 不跟随任何一级符号链接，也绝不覆盖已有内容。
    static func move(_ source: String, _ target: String) throws {
        let flags = UInt32(RENAME_EXCL | RENAME_NOFOLLOW_ANY)
        if renamex_np(source, target, flags) == 0 { return }
        // 挪动只读文件夹需要先给它本身加写权限，例如 Go 的模块缓存。
        if errno == EACCES, let mode = Identity(source)?.mode {
            chmod(source, mode | S_IWUSR)
            if renamex_np(source, target, flags) == 0 { return }
            let code = errno
            chmod(source, mode & 0o7777)
            errno = code
        }
        throw CleanFailure(message: String(cString: strerror(errno)))
    }

    static func eraseTree(_ path: String) {
        guard let root = Identity(path) else { return }
        let children = (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
        DispatchQueue.concurrentPerform(iterations: children.count) { index in
            let child = path + "/" + children[index]
            // 每个起点都要先确认还在同一块磁盘上。
            if Identity(child)?.device == root.device { remove(child) }
        }
        remove(path)
    }

    /// 不跟随符号链接，不进入别的磁盘。里面有删不掉的，外层文件夹自然也会留下。
    private static func remove(_ path: String) {
        guard let start = strdup(path) else { return }
        defer { free(start) }
        var roots: [UnsafeMutablePointer<CChar>?] = [start, nil]
        guard let walk = fts_open(&roots, FTS_PHYSICAL | FTS_XDEV | FTS_NOCHDIR, nil) else { return }
        defer { fts_close(walk) }
        while let entry = fts_read(walk) {
            let target = entry.pointee.fts_accpath!
            switch Int32(entry.pointee.fts_info) {
            case FTS_D:
                if entry.pointee.fts_statp.pointee.st_flags & UInt32(UF_IMMUTABLE | UF_APPEND) != 0 { lchflags(target, 0) }
                if entry.pointee.fts_statp.pointee.st_mode & S_IRWXU != S_IRWXU { chmod(target, S_IRWXU) }
            case FTS_DP: if rmdir(target) != 0, errno == EPERM { lchflags(target, 0); rmdir(target) }
            default:
                if unlink(target) == 0 || errno != EPERM { continue }
                // 硬链接的另一头可能在别处，解锁后要给它锁回去。
                let info = entry.pointee.fts_statp.pointee
                let other = info.st_nlink > 1 && info.st_mode & S_IFMT == S_IFREG ? open(target, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) : -1
                lchflags(target, 0)
                unlink(target)
                if other >= 0 {
                    fchflags(other, info.st_flags)
                    close(other)
                }
            }
        }
    }

    // MARK: - 移到废纸篓

    /// archive 不为空表示里面有未保存的内容，原仓库里的状态也要一起保住。
    func discard(_ item: Item, archive: String? = nil, id: UUID = UUID()) throws -> CleanRecord {
        let linked = item.repositories.filter(\.linked).map(\.path)
        var links: [WorktreeLink] = []
        if !linked.isEmpty {
            guard let git = GitInspector.shared else { throw CleanFailure(message: "git") }
            links = try git.release(linked, in: item.path, name: "\(item.label)-\(id.uuidString.prefix(8))", keepState: archive != nil)
        }
        var record = CleanRecord(id: id, path: item.path, kind: item.kind, label: item.label, freed: item.freed, method: .trashed, inode: item.inode, worktrees: links, archive: archive)
        do {
            // 移走之前先记下和原仓库的联系，中途退出也接得回来。
            if archive != nil { History(support).append(record) }
            record.trashPath = try trash(URL(fileURLWithPath: item.path)).path
        } catch where Identity(item.path)?.inode == item.inode {
            GitInspector.shared?.reconnect(links, in: item.path)
            throw error
        } catch {
            // 系统报了错，但文件夹确实已经移走了。照常留记录，备份更不能丢。
        }
        return record
    }

    // MARK: - 恢复

    public enum RestoreFailure: Error, Equatable { case occupied, gone, denied }

    /// 返回 false 表示文件都回来了，但工作树没能接上原仓库。
    @discardableResult
    public func restore(_ record: CleanRecord) throws -> Bool {
        guard record.method == .trashed else { throw RestoreFailure.gone }
        guard Identity(record.path) == nil else { throw RestoreFailure.occupied }
        let folder = (record.path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        // 废纸篓清空后，同名的位置可能放着另一个文件夹。
        errno = 0
        let mine = record.trashPath.flatMap(Identity.init)?.inode == record.inode
        let moved = mine && renamex_np(record.trashPath!, record.path, UInt32(RENAME_EXCL)) == 0, code = errno
        if moved {
            // 已经回到原处。
        } else if let archive = record.archive, FileManager.default.fileExists(atPath: archive) {
            try unpack(archive, to: record.path)
        } else {
            // 没有完全磁盘访问权限时，系统不让应用从废纸篓里取东西。
            throw code == EPERM || code == EACCES ? RestoreFailure.denied : RestoreFailure.gone
        }
        let broken = record.worktrees.isEmpty ? [] : GitInspector.shared?.reconnect(record.worktrees, in: record.path) ?? record.worktrees
        History(support).markRestored(record.id)
        return broken.isEmpty
    }
}

extension Item {
    func hasAncestor(in folders: Set<String>) -> Bool {
        var folder = (path as NSString).deletingLastPathComponent
        while folder.count > 1 {
            if folders.contains(folder) { return true }
            folder = (folder as NSString).deletingLastPathComponent
        }
        return false
    }

    /// 能重新生成或工具用完留下的，直接删除；其余移到废纸篓。
    public var isDisposable: Bool {
        switch kind {
        case .artifact, .cache, .browserClone:
            // 里面有项目文件或没读全的，不敢说能重新生成。
            !reasons.contains { reason in
                switch reason {
                case .tracked, .unreadable, .ignoredFiles: true
                default: false
                }
            }
        case .temporary: reasons == [.leftover]
        case .worktree: false
        }
    }
}

/// 清理记录。每完成一项立刻写入，中途退出也不会丢。
public struct History: Sendable {
    private static let lock = NSLock()
    private static let limit = 2000
    let url: URL

    public init(_ support: URL = Cleaner.defaultSupport) { url = support.appendingPathComponent("history.json") }

    public func load() -> [CleanRecord] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([CleanRecord].self, from: data)) ?? []
    }

    /// 编号相同的覆盖旧的。
    func append(_ record: CleanRecord) { change { $0.removeAll { $0.id == record.id }; $0.append(record) } }
    func remove(_ id: UUID) { change { $0.removeAll { $0.id == id } } }

    func markRestored(_ id: UUID) {
        change { records in if let index = records.firstIndex(where: { $0.id == id }) { records[index].restored = true } }
    }

    private func change(_ body: (inout [CleanRecord]) -> Void) {
        Self.lock.withLock {
            var records = load()
            // 读不出来的旧记录先留个底，不直接覆盖。
            if records.isEmpty, FileManager.default.fileExists(atPath: url.path) { try? FileManager.default.copyItem(at: url, to: url.appendingPathExtension("unreadable")) }
            body(&records)
            // 有备份的记录是找回内容的唯一线索，再多也不丢。
            let old = records.dropLast(Self.limit).filter { $0.archive != nil && !$0.restored }
            guard let data = try? JSONEncoder().encode(old + records.suffix(Self.limit)) else { return }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try? data.write(to: url, options: .atomic)
            chmod(url.path, 0o600)
        }
    }
}
