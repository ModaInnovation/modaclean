import Foundation

/// 被移走的工作树和原仓库之间的联系。
///
/// 工作树的暂存区、所在提交等状态存在原仓库的 .git/worktrees 里，文件夹一不在，
/// `git worktree prune` 或定期回收随时会清掉它们。移走前记下来，需要时锁住，放回时接上。
public struct WorktreeLink: Codable, Equatable, Sendable {
    /// 相对于被移走的文件夹；空串表示就是它本身。
    var path: String
    var common: String
    var commit: String
    var branch: String?
    var lockedByUs = false
}

extension GitInspector {
    /// One extra attempt for transient Git lock / interrupt failures. Cancel still wins immediately.
    func runRetry(_ path: String, _ arguments: [String]) -> Data? {
        if let data = run(path, arguments) { return data }
        if GitSessions.current?.isCancelled == true { return nil }
        usleep(5_000)
        if GitSessions.current?.isCancelled == true { return nil }
        return run(path, arguments)
    }

    func linesRetry(_ path: String, _ arguments: [String]) -> [String]? {
        runRetry(path, arguments).map { String(decoding: $0, as: UTF8.self).split(separator: "\n").map(String.init) }
    }

    /// keepState：有未保存的内容，原仓库里的记录也要保住。中途失败会全部撤回。
    func release(_ worktrees: [String], in root: String, name: String, keepState: Bool) throws -> [WorktreeLink] {
        var links: [WorktreeLink] = []
        do {
            for (index, path) in worktrees.enumerated() {
                // 这里会写引用。仓库配置里的钩子可能随之执行，遇到就不动。
                guard !definesPrograms(path), let common = linesRetry(path, ["rev-parse", "--path-format=absolute", "--git-common-dir"])?.first,
                      let commit = linesRetry(path, ["rev-parse", "--verify", "HEAD"])?.first else { throw CleanFailure(message: "git") }
                var link = WorktreeLink(path: String(path.dropFirst(root.count).drop { $0 == "/" }), common: common, commit: commit)
                if keepState {
                    try pin(path, commit, name: "\(name)-\(index)")
                    if Scanner.gitFolder(of: path).map({ access($0 + "/locked", F_OK) != 0 }) == true {
                        guard runRetry(path, ["worktree", "lock", "--reason", "modaClean", path]) != nil else { throw CleanFailure(message: "git") }
                        link.lockedByUs = true
                    }
                }
                links.append(link)
                // 脱离分支，这样它立刻能在别处检出；文件和暂存区都不变。
                if let branch = lines(path, ["symbolic-ref", "--quiet", "HEAD"])?.first, branch.hasPrefix("refs/heads/"),
                   runRetry(path, ["update-ref", "--no-deref", "HEAD", commit]) != nil {
                    links[links.count - 1].branch = branch
                }
            }
            return links
        } catch {
            reconnect(links, in: root)
            throw error
        }
    }

    /// 文件夹回到原处后接上。原仓库里的记录还在就用它，已经被清掉就重新登记。
    ///
    /// 返回没能接上的那些：文件都在，但原仓库已经搬走或删除。
    @discardableResult
    func reconnect(_ links: [WorktreeLink], in root: String) -> [WorktreeLink] {
        links.filter { link in
            let path = link.path.isEmpty ? root : root + "/" + link.path
            // 名字相同的新工作树会占用同一条记录，不能动别人的。
            // 同一位置后来可能又建过别的工作树，路径对得上还不够，提交也要对得上。
            if !owns(path) || lines(path, ["rev-parse", "--verify", "HEAD"])?.first != link.commit { guard register(link, path) else { return true } }
            guard !definesPrograms(path) else { return true }
            if link.lockedByUs { _ = run(path, ["worktree", "unlock", path]) }
            attach(path, link)
            return lines(path, ["rev-parse", "--verify", "HEAD"])?.first != link.commit
        }
    }

    /// 原仓库里的那条记录指的是不是这个文件夹。
    private func owns(_ path: String) -> Bool {
        guard let record = Scanner.gitFolder(of: path), let text = try? String(contentsOfFile: record + "/gitdir", encoding: .utf8) else { return false }
        let target = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // 新版 Git 可以存相对路径，相对的是记录自己所在的位置。
        let full = Scanner.canonical(target.hasPrefix("/") ? target : record + "/" + target)
        return full == Scanner.canonical(path + "/.git")
    }

    /// 分支已经在别处检出或往前走了，就保持脱离状态，不强行抢占。
    private func attach(_ path: String, _ link: WorktreeLink) {
        guard let branch = link.branch, lines(path, ["rev-parse", "--verify", "HEAD"])?.first == link.commit,
              lines(path, ["rev-parse", "--verify", branch])?.first == link.commit,
              let list = lines(path, ["worktree", "list", "--porcelain"]), !list.contains("branch " + branch) else { return }
        _ = run(path, ["symbolic-ref", "HEAD", branch])
    }

    /// 借一个空目录登记新记录，再把它指到放回来的文件夹。只写 .git 和暂存区，不改用户的文件。
    private func register(_ link: WorktreeLink, _ path: String) -> Bool {
        let rawSpare = FileManager.default.temporaryDirectory.appendingPathComponent("modaclean-" + UUID().uuidString)
        guard !definesPrograms(link.common), (try? FileManager.default.createDirectory(at: rawSpare, withIntermediateDirectories: true)) != nil else { return false }
        let spare = Scanner.canonical(rawSpare.path)
        let canonicalPath = Scanner.canonical(path)
        let folder = spare + "/" + (canonicalPath as NSString).lastPathComponent
        defer { try? FileManager.default.removeItem(atPath: spare) }
        guard run(link.common, ["worktree", "add", "--no-checkout", "--detach", folder, link.commit]) != nil,
              let record = Scanner.gitFolder(of: folder) else { return false }
        let canonicalRecord = Scanner.canonical(record)
        // 只改刚登记的这一条。`worktree repair` 会顺手改动仓库里的其他记录，不能用。
        do {
            try Data((canonicalPath + "/.git\n").utf8).write(to: URL(fileURLWithPath: canonicalRecord + "/gitdir"), options: .atomic)
            try Data("gitdir: \(canonicalRecord)\n".utf8).write(to: URL(fileURLWithPath: canonicalPath + "/.git"), options: .atomic)
        } catch { return false }
        return owns(canonicalPath) && run(canonicalPath, ["reset", "--quiet", "--mixed"]) != nil
    }

    /// 只有工作树自己引用的提交，记录一清就会被 Git 回收，给它留个引用。
    private func pin(_ path: String, _ commit: String, name: String) throws {
        guard let loose = linesRetry(path, ["rev-list", "-1", commit, "--not", "--branches", "--tags", "--remotes"]) else { throw CleanFailure(message: "git") }
        guard !loose.isEmpty else { return }
        let safe = String(name.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) && $0.isASCII || $0 == "-" ? Character($0) : "-" })
        guard runRetry(path, ["update-ref", "refs/modaclean/\(safe)", commit]) != nil else { throw CleanFailure(message: "git") }
    }
}
