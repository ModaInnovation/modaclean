import Foundation

public enum Kind: String, Codable, Sendable, CaseIterable {
    /// 临时目录里的文件夹，可能包着一个或多个 Git 仓库。
    case temporary
    case worktree
    /// 能重新生成的构建产物和依赖。
    case artifact
    case cache
    /// 浏览器启动时留下的自身副本。
    case browserClone
}

public enum Verdict: String, Codable, Sendable, CaseIterable {
    case safe, review, keep, inUse
}

public enum Agent: String, Codable, Sendable { case claude, codex, orca }

public enum Reason: Codable, Hashable, Sendable {
    // 正在使用
    case usedBy(String)
    // 有只存在这里的内容
    case uncommitted(Int)
    case untracked(Int)
    case localCommits(Int)
    case stashes(Int)
    /// 用户让 Git 忽略其改动的文件，平时的状态里看不到。
    case hiddenChanges(Int)
    /// 别的仓库直接借用这里的数据，搬走它们就坏了。
    case lendsObjects
    case noRemote
    case originMissing(String)
    case hasWorktrees(Int)
    /// Git 读不出状态，无法证明没有未保存的内容。
    case unchecked
    // 需要用户判断
    case ignoredFiles([String])
    case notGit
    /// 仓库之外还有文件。
    case looseFiles(Int)
    case recentlyChanged
    case costly
    /// 产物目录里有被 Git 跟踪的文件，不只是产物。
    case tracked
    case unreadable(Int)
    /// 有人特意锁住了这个工作树。
    case locked
    // 可以清理的依据
    case regenerable
    case everythingPushed
    case merged(Int)
    case leftover
    /// 数据有一部分在别的仓库里，单靠这个文件夹恢复不了。
    case borrowsObjects

    /// 依赖目录里的这些情况，关系到装着它的整个文件夹。
    var mattersOutside: Bool {
        switch self {
        case .ignoredFiles, .unreadable, .borrowsObjects: true
        default: verdict == .keep || verdict == .inUse
        }
    }

    var verdict: Verdict {
        switch self {
        case .usedBy: .inUse
        case .uncommitted, .untracked, .localCommits, .stashes, .hiddenChanges, .lendsObjects, .noRemote, .originMissing, .hasWorktrees, .unchecked: .keep
        case .ignoredFiles, .notGit, .looseFiles, .recentlyChanged, .costly, .tracked, .unreadable, .locked: .review
        case .regenerable, .everythingPushed, .merged, .leftover, .borrowsObjects: .safe
        }
    }
}

public struct Repository: Codable, Hashable, Sendable {
    enum Style { case standalone, linked, bare }

    public var path: String
    /// 由另一个仓库创建的工作树：分支和提交都存在原仓库里，删掉目录不会丢。
    public var linked = false
    /// 只保留「主机/组织/仓库」，不含地址里可能带的令牌。
    public var remote: String?
    public var branch: String?
    public var modified = 0
    public var untracked = 0
    public var stashes = 0
    public var hidden = 0
    public var locked = false
    public var borrows = false
    /// 任何远端都没有、删掉目录就会丢的提交。
    public var localCommits = 0
    /// 上面这些提交的改动是否已经以变基或压缩合并的形式进了主分支。
    public var merged = false
    public var ignored: [String] = []
    public var worktrees = 0
    /// 远端是本机路径且已经不在。
    public var missingOrigin: String?
    /// Git 没能给出完整结论时一律不当作可清理。
    public var failed = false

    public init(path: String) { self.path = path }
}

public struct Item: Codable, Identifiable, Sendable {
    public var id: Int
    public var path: String
    public var kind: Kind
    /// 产物或缓存的名称，例如 node_modules。
    public var label: String
    /// 所在的工作树或临时文件夹。选中它时，里面的项目一起算。
    public var parent: Int?
    /// 单独删除这一项能腾出的空间，已扣除与别处共享的部分。
    public var freed: Int64 = 0
    /// 访达里看到的大小。
    public var size: Int64 = 0
    public var files = 0
    /// 文件夹的身份。动手前核对，避免同一路径已经换成了别的东西。
    public var inode: UInt64 = 0
    public var modified: Date?
    /// 占空间最多的文件类型，帮用户想起这是什么。只统计临时文件夹里的大文件。
    public var mainType: String?
    public var agent: Agent?
    public var repositories: [Repository] = []
    /// 检查完成前为空。
    public var verdict: Verdict?
    public var reasons: [Reason] = []
}

/// 几项一起删才能腾出的空间：它们共享同一份数据，只删其中一部分不会释放。
public struct SharedBundle: Codable, Hashable, Sendable {
    public var items: [Int]
    public var bytes: Int64
}

public struct ScanStats: Codable, Sendable {
    public var files = 0
    public var directories = 0
    public var projects = 0
    public var unreadable = 0
    public var seconds = 0.0

    public init() {}
}

public struct ScanResult: Codable, Sendable {
    public var items: [Item]
    public var bundles: [SharedBundle]
    public var stats: ScanStats
    public var skippedFolders: [String]

    /// 删除选中项后真正腾出的空间。
    public func reclaimable(_ selection: Set<Int>) -> Int64 {
        var all = selection
        for item in items where item.parent.map(selection.contains) == true { all.insert(item.id) }
        var total = items.reduce(Int64(0)) { all.contains($1.id) ? $0 + $1.freed : $0 }
        for bundle in bundles where bundle.items.allSatisfy(all.contains) { total += bundle.bytes }
        return total
    }
}
