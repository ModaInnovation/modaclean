import Darwin
import Foundation

struct Entry {
    enum Kind { case directory, file, other }
    var kind: Kind
    var allocated: Int64 = 0
    var modified: Int = 0
    var modifiedNS: Int = 0
    var changed: timespec?
    var length: Int64 = -1
    var generation: UInt32 = 0
    var links: UInt32 = 1
    var fileID: UInt64 = 0
    var cloneID: UInt64 = 0
    var cloneRefs: UInt32 = 0
    var mayShare = false
    /// 目录里的条目数，取不到时为空。
    var children: Int?
}

/// 用 getattrlistbulk 一次取回整个目录的属性，不逐个 stat。
///
/// 不在这里取 PRIVATESIZE：它要遍历每个文件的数据块，会让整体慢三倍以上，且线程越多越慢。
/// 克隆编号和引用数几乎免费，足够算出成组删除能释放多少。
final class DirectoryReader {
    private static let capacity = 1 << 17
    private let buffer = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 16)
    /// 仅记录目录本身的系统调用错误，单个条目被跳过时仍用返回值表示读取不完整。
    private(set) var readError: Int32?
    /// 本次读取中跳过的 SF_DATALESS（仅云端占位）条目数。
    private(set) var skippedDataless = 0

    deinit { buffer.deallocate() }

    /// 返回 false 表示目录没有读完整。已知条目数时，读满就停，省掉一次确认结尾的系统调用。
    func read(_ path: String, expecting expected: Int? = nil, verifying: Bool = false,
              isStopped: () -> Bool = { false }, _ body: (UnsafePointer<CChar>, Entry) -> Void) -> Bool {
        ScanMetrics.noteDirectoryRead()
        readError = nil
        skippedDataless = 0
        let fd = open(path, O_RDONLY | O_DIRECTORY | (verifying ? O_NOFOLLOW_ANY : O_NOFOLLOW) | O_CLOEXEC)
        guard fd >= 0 else {
            readError = errno
            return false
        }
        defer { close(fd) }

        var wanted = attrlist()
        wanted.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        wanted.commonattr = attrgroup_t(bitPattern: ATTR_CMN_NAME | ATTR_CMN_OBJTYPE | ATTR_CMN_MODTIME | ATTR_CMN_FLAGS | ATTR_CMN_FILEID | ATTR_CMN_ERROR)
            | attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
        wanted.dirattr = attrgroup_t(ATTR_DIR_MOUNTSTATUS | ATTR_DIR_ENTRYCOUNT)
        wanted.fileattr = attrgroup_t(ATTR_FILE_LINKCOUNT | ATTR_FILE_ALLOCSIZE)
        if verifying {
            wanted.commonattr |= attrgroup_t(ATTR_CMN_CHGTIME | ATTR_CMN_GEN_COUNT)
            wanted.fileattr |= attrgroup_t(ATTR_FILE_DATALENGTH)
        }
        wanted.forkattr = attrgroup_t(ATTR_CMNEXT_CLONEID | ATTR_CMNEXT_EXT_FLAGS | ATTR_CMNEXT_CLONE_REFCNT)

        var complete = true, seen = 0
        while true {
            if isStopped() { return false }
            let count = getattrlistbulk(fd, &wanted, buffer, Self.capacity, UInt64(FSOPT_ATTR_CMN_EXTENDED))
            if count == 0 { return complete }
            if count < 0 {
                if errno == EINTR { continue }
                readError = errno
                return false
            }
            var record = buffer
            for _ in 0..<count {
                if !parse(record, body) { complete = false }
                record += Int(record.load(as: UInt32.self))
            }
            seen += Int(count)
            if let expected, seen >= expected { return complete }
        }
    }

    /// 属性按位序紧排，只有 returned 里标记的才存在。
    private func parse(_ record: UnsafeMutableRawPointer, _ body: (UnsafePointer<CChar>, Entry) -> Void) -> Bool {
        var cursor = record + 4
        func take<T>(_ type: T.Type) -> T {
            defer { cursor += MemoryLayout<T>.size }
            return cursor.loadUnaligned(as: type)
        }
        let returned = take(attribute_set_t.self)
        func has(_ group: attrgroup_t, _ bit: Int32) -> Bool { group & attrgroup_t(bitPattern: bit) != 0 }

        if has(returned.commonattr, ATTR_CMN_ERROR), take(UInt32.self) != 0 { return false }
        guard has(returned.commonattr, ATTR_CMN_NAME) else { return false }
        let nameField = cursor
        let reference = take(attrreference_t.self)
        let name = UnsafePointer((nameField + Int(reference.attr_dataoffset)).assumingMemoryBound(to: CChar.self))

        var entry = Entry(kind: .other)
        if has(returned.commonattr, ATTR_CMN_OBJTYPE) {
            switch take(UInt32.self) {
            case VDIR.rawValue: entry.kind = .directory
            case VREG.rawValue: entry.kind = .file
            default: break
            }
        }
        if has(returned.commonattr, ATTR_CMN_MODTIME) {
            let modified = take(timespec.self)
            entry.modified = modified.tv_sec
            entry.modifiedNS = modified.tv_nsec
        }
        if has(returned.commonattr, ATTR_CMN_CHGTIME) { entry.changed = take(timespec.self) }
        if has(returned.commonattr, ATTR_CMN_FLAGS), Self.isDatalessFlags(take(UInt32.self)) {
            // 只在云端的内容不占本机空间，进入目录还会触发下载。但删掉它云端也会没，所以算作没读完整。
            skippedDataless += 1
            return false
        }
        if has(returned.commonattr, ATTR_CMN_GEN_COUNT) { entry.generation = take(UInt32.self) }
        if has(returned.commonattr, ATTR_CMN_FILEID) { entry.fileID = take(UInt64.self) }
        if has(returned.dirattr, ATTR_DIR_ENTRYCOUNT) { entry.children = Int(take(UInt32.self)) }
        if has(returned.dirattr, ATTR_DIR_MOUNTSTATUS), take(UInt32.self) & UInt32(DIR_MNTSTATUS_MNTPOINT) != 0 {
            // 挂在里面的是另一块磁盘，不能跟着一起算、更不能一起删。
            return false
        }
        if has(returned.fileattr, ATTR_FILE_LINKCOUNT) { entry.links = take(UInt32.self) }
        if has(returned.fileattr, ATTR_FILE_ALLOCSIZE) { entry.allocated = take(Int64.self) }
        if has(returned.fileattr, ATTR_FILE_DATALENGTH) { entry.length = take(Int64.self) }
        if has(returned.forkattr, ATTR_CMNEXT_CLONEID) { entry.cloneID = take(UInt64.self) }
        if has(returned.forkattr, ATTR_CMNEXT_EXT_FLAGS) { entry.mayShare = take(UInt64.self) & UInt64(EF_MAY_SHARE_BLOCKS) != 0 }
        if has(returned.forkattr, ATTR_CMNEXT_CLONE_REFCNT) { entry.cloneRefs = take(UInt32.self) }
        body(name, entry)
        return true
    }

    /// A nonzero write generation identifies the same file data across unlink
    /// and flag changes. Zero (including a writable mapping) is inconclusive.
    static func writeGeneration(_ fd: Int32) -> UInt32 {
        var wanted = attrlist()
        wanted.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        wanted.commonattr = attrgroup_t(ATTR_CMN_GEN_COUNT)
        var reply = (UInt32(0), UInt32(0))
        let status = withUnsafeMutableBytes(of: &reply) {
            fgetattrlist(fd, &wanted, $0.baseAddress!, $0.count, UInt32(FSOPT_ATTR_CMN_EXTENDED))
        }
        return status == 0 && reply.0 == 8 ? reply.1 : 0
    }

    /// 克隆后又改过的文件只和别处共享一部分，数量很少，单独查询独占的大小。
    static func privateSize(_ path: String) -> Int64? {
        var wanted = attrlist()
        wanted.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        wanted.forkattr = attrgroup_t(ATTR_CMNEXT_PRIVATESIZE)
        var reply = (UInt32(0), UInt32(0), UInt32(0), UInt32(0))
        let status = withUnsafeMutableBytes(of: &reply) {
            getattrlist(path, &wanted, $0.baseAddress!, $0.count, UInt32(FSOPT_NOFOLLOW | FSOPT_ATTR_CMN_EXTENDED))
        }
        guard status == 0 else { return nil }
        return withUnsafeBytes(of: reply) { $0.loadUnaligned(fromByteOffset: 4, as: Int64.self) }
    }

    /// Reads a single file's allocated on-disk size without following symlinks.
    static func allocatedSize(_ path: String) -> Int64? {
        var wanted = attrlist()
        wanted.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        wanted.fileattr = attrgroup_t(ATTR_FILE_ALLOCSIZE)
        var reply = (UInt32(0), UInt32(0), UInt32(0), UInt32(0))
        let status = withUnsafeMutableBytes(of: &reply) {
            getattrlist(path, &wanted, $0.baseAddress!, $0.count, UInt32(FSOPT_NOFOLLOW))
        }
        guard status == 0 else { return nil }
        return withUnsafeBytes(of: reply) { $0.loadUnaligned(fromByteOffset: 4, as: Int64.self) }
    }

    /// Queries APFS `EF_MAY_SHARE_BLOCKS` without following symlinks.
    static func mayShareBlocks(_ path: String) -> Bool {
        var wanted = attrlist()
        wanted.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        wanted.forkattr = attrgroup_t(ATTR_CMNEXT_EXT_FLAGS)
        var reply = (UInt32(0), UInt32(0), UInt32(0), UInt32(0))
        let status = withUnsafeMutableBytes(of: &reply) {
            getattrlist(path, &wanted, $0.baseAddress!, $0.count, UInt32(FSOPT_NOFOLLOW | FSOPT_ATTR_CMN_EXTENDED))
        }
        guard status == 0 else { return false }
        let extFlags = withUnsafeBytes(of: reply) { $0.loadUnaligned(fromByteOffset: 4, as: UInt64.self) }
        return (extFlags & UInt64(EF_MAY_SHARE_BLOCKS)) != 0
    }

    /// True when BSD file flags indicate a cloud-only dataless placeholder (`SF_DATALESS`).
    static func isDatalessFlags(_ flags: UInt32) -> Bool {
        (flags & UInt32(SF_DATALESS)) != 0
    }
}
