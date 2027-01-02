import Foundation

/// 判定只看事实，不碰文件系统。规则的底线：说不清就不算可清理。
enum Judge {
    struct Facts {
        var kind: Kind
        var repositories: [Repository] = []
        var usedBy: String?
        var unreadable = 0
        var age: TimeInterval = .infinity
        /// 产物目录里有被 Git 跟踪的文件，说明它不只是产物。
        var tracked = false
        var costly = false
        var sharedModelBlobs = false
        /// 已知由工具自动留下、不会再用到的临时内容。
        var leftover = false
        /// 临时文件夹里不属于任何仓库的文件数，Git 替它们作不了证。
        var loose = 0
    }

    static let recent: TimeInterval = 24 * 3600
    static let staleDetachedHeadThreshold: TimeInterval = 14 * 86_400

    static func zombieWorktree(_ facts: Facts, modified: Date?, now: Date = Date()) -> ZombieWorktreeReason? {
        guard facts.kind == .worktree,
              facts.usedBy == nil,
              facts.unreadable == 0,
              facts.loose == 0,
              let primary = facts.repositories.first,
              primary.linked else { return nil }

        let allSafe = facts.repositories.allSatisfy { repo in
            !repo.failed
                && repo.modified == 0
                && repo.untracked == 0
                && repo.stashes == 0
                && repo.hasObservedStashes != true
                && repo.hidden == 0
                && !repo.locked
                && repo.worktrees == 0
                && repo.missingOrigin == nil
                && repo.remote != nil
                && repo.ignored.isEmpty
                && repo.hasUnpushedCommits != true
                && (repo.localCommits == 0 || repo.merged)
        }
        guard allSafe else { return nil }

        if primary.upstreamGone == true {
            return .upstreamGone
        }
        if primary.detachedHead == true {
            guard let latestActivity = [modified, primary.headModified].compactMap({ $0 }).max() else {
                return nil
            }
            let staleAge = now.timeIntervalSince(latestActivity)
            if staleAge > staleDetachedHeadThreshold {
                return .staleDetachedHead(days: max(15, Int(staleAge / 86_400)))
            }
        }
        return nil
    }

    static func reasons(_ facts: Facts) -> [Reason] {
        var reasons: [Reason] = []
        if let name = facts.usedBy { reasons.append(.usedBy(name)) }
        if facts.unreadable > 0 { reasons.append(.unreadable(facts.unreadable)) }
        switch facts.kind {
        case .artifact, .cache:
            if facts.tracked { reasons.append(.tracked) }
            // 依赖目录里也可能有人直接改代码，例如 pip install -e 拉下来的仓库。
            reasons += facts.repositories.flatMap(self.reasons).filter(\.mattersOutside)
            if facts.costly { reasons.append(.costly) }
            reasons.append(.regenerable)
        case .xcodeData:
            reasons.append(.xcodeData)
        case .aiModel:
            reasons.append(facts.sharedModelBlobs ? .sharedModelBlobs : .costly)
        case .browserClone:
            reasons.append(.leftover)
        case .temporary, .worktree:
            for repository in facts.repositories { reasons += self.reasons(repository) }
            if facts.age < recent { reasons.append(.recentlyChanged) }
            if facts.repositories.isEmpty {
                reasons.append(facts.leftover ? .leftover : .notGit)
            } else if facts.loose > 0 {
                reasons.append(.looseFiles(facts.loose))
            }
        case .appCache:
            reasons.append(.appCache)
        case .browserCache:
            reasons.append(.browserCache)
        case .appLog:
            reasons.append(.appLog)
        case .oldInstaller:
            if facts.age > MacJunkScanner.installerSafeAge {
                reasons.append(.oldInstaller(max(8, Int(facts.age / 86400))))
            } else {
                reasons.append(.recentInstaller)
            }
        case .trashItem:
            reasons.append(.inTrash)
        case .app, .appData:
            break
        case .largeFile:
            reasons.append(.largeFile)
        case .folderItem:
            for repository in facts.repositories { reasons += self.reasons(repository) }
            reasons.append(.customFolderEntry)
        case .agentJunk, .updaterResidual:
            break
        }
        return merge(reasons)
    }

    static func verdict(_ reasons: [Reason]) -> Verdict {
        for verdict in [Verdict.inUse, .keep, .review] where reasons.contains(where: { $0.verdict == verdict }) { return verdict }
        return reasons.isEmpty ? .review : .safe
    }

    private static func reasons(_ repository: Repository) -> [Reason] {
        if repository.failed { return [.unchecked] }
        var reasons: [Reason] = []
        if repository.modified > 0 { reasons.append(.uncommitted(repository.modified)) }
        if repository.untracked > 0 { reasons.append(.untracked(repository.untracked)) }
        if repository.stashes > 0 { reasons.append(.stashes(repository.stashes)) }
        if repository.hidden > 0 { reasons.append(.hiddenChanges(repository.hidden)) }
        if repository.worktrees > 0 { reasons.append(.hasWorktrees(repository.worktrees)) }
        if let origin = repository.missingOrigin {
            reasons.append(.originMissing(origin))
        } else if repository.remote == nil, !repository.linked {
            reasons.append(.noRemote)
        }
        if repository.localCommits > 0 {
            reasons.append(repository.merged ? .merged(repository.localCommits) : .localCommits(repository.localCommits))
        }
        if repository.locked { reasons.append(.locked) }
        if repository.borrows, reasons.contains(where: { $0.verdict == .keep }) { reasons.append(.borrowsObjects) }
        if !repository.ignored.isEmpty { reasons.append(.ignoredFiles(repository.ignored)) }
        if reasons.isEmpty { reasons.append(.everythingPushed) }
        return reasons
    }

    /// 一个文件夹里有多个仓库时，同类原因合成一条，最严重的排在前面。
    static func merge(_ reasons: [Reason]) -> [Reason] {
        var modified = 0, untracked = 0, hidden = 0, commits = 0, stashes = 0, worktrees = 0, merged = 0
        var ignored: [String] = [], ignoredSeen: Set<String> = []
        var rest: [Reason] = [], restSeen: Set<Reason> = []
        for reason in reasons {
            switch reason {
            case .uncommitted(let n): modified += n
            case .untracked(let n): untracked += n
            case .localCommits(let n): commits += n
            case .stashes(let n): stashes += n
            case .hiddenChanges(let n): hidden += n
            case .hasWorktrees(let n): worktrees += n
            case .merged(let n): merged += n
            case .ignoredFiles(let names):
                for name in names where ignoredSeen.insert(name).inserted { ignored.append(name) }
            default:
                if restSeen.insert(reason).inserted { rest.append(reason) }
            }
        }
        if modified > 0 { rest.append(.uncommitted(modified)) }
        if untracked > 0 { rest.append(.untracked(untracked)) }
        if commits > 0 { rest.append(.localCommits(commits)) }
        if hidden > 0 { rest.append(.hiddenChanges(hidden)) }
        if stashes > 0 { rest.append(.stashes(stashes)) }
        if worktrees > 0 { rest.append(.hasWorktrees(worktrees)) }
        if merged > 0 { rest.append(.merged(merged)) }
        if !ignored.isEmpty { rest.append(.ignoredFiles(ignored)) }
        let order: [Verdict] = [.inUse, .keep, .review, .safe]
        let sorted = order.flatMap { verdict in rest.filter { $0.verdict == verdict } }
        // 有未保存的内容时，「其他仓库都已推送」只会误导。
        return sorted.contains { $0.verdict != .safe } ? sorted.filter { $0 != .everythingPushed } : sorted
    }
}
