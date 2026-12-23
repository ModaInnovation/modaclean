import Foundation

/// 只读检查 Git 仓库。禁用会执行外部程序、写索引或联网的功能。
///
/// 临时目录里可能有来路不明的仓库，而仓库自己的配置能让 Git 执行任意命令。
/// 扫描绝不能成为执行它们的途径。
struct GitInspector {
    let executable: String

    /// 不用 /usr/bin/git：没装命令行工具时，它会弹出安装窗口。
    static let shared: GitInspector? = [
        "/Library/Developer/CommandLineTools/usr/bin/git",
        "/Applications/Xcode.app/Contents/Developer/usr/bin/git",
        "/opt/homebrew/bin/git",
        "/usr/local/bin/git",
    ].first(where: FileManager.default.isExecutableFile).map(GitInspector.init)

    func run(_ path: String, _ arguments: [String], input: Data? = nil, timeout: TimeInterval = 30) -> Data? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["-C", path] + ["core.fsmonitor=false", "core.hooksPath=/dev/null", "core.quotePath=false", "log.showSignature=false"].flatMap { ["-c", $0] } + arguments
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        environment["GIT_NO_LAZY_FETCH"] = "1"
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["LC_ALL"] = "C"
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let stdin = input.map { _ in Pipe() }
        process.standardInput = stdin ?? FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let watchdog = DispatchWorkItem { process.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)
        if let input, let stdin {
            DispatchQueue.global().async {
                try? stdin.fileHandleForWriting.write(contentsOf: input)
                try? stdin.fileHandleForWriting.close()
            }
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        watchdog.cancel()
        return process.terminationReason == .exit && process.terminationStatus == 0 ? data : nil
    }

    private func lines(_ path: String, _ arguments: [String]) -> [String]? {
        run(path, arguments).map { String(decoding: $0, as: UTF8.self).split(separator: "\n").map(String.init) }
    }

    func root(of path: String) -> String? { lines(path, ["rev-parse", "--show-toplevel"])?.first }

    // MARK: - 清理工作树时的少量写入

    /// 移走工作树前让它脱离分支，这样分支立刻能在别处检出，文件和暂存区都不变。返回原来的分支。
    func detach(_ path: String) -> String? {
        guard let branch = lines(path, ["symbolic-ref", "--quiet", "HEAD"])?.first, branch.hasPrefix("refs/heads/"),
              let commit = lines(path, ["rev-parse", "--verify", "HEAD"])?.first,
              run(path, ["update-ref", "--no-deref", "HEAD", commit]) != nil else { return nil }
        return branch
    }

    /// 放回来时接回原分支。分支已经在别处检出或往前走了，就保持脱离状态，不强行抢占。
    func attach(_ path: String, _ branch: String) {
        guard let head = lines(path, ["rev-parse", "--verify", "HEAD"])?.first, lines(path, ["rev-parse", "--verify", branch])?.first == head,
              let list = lines(path, ["worktree", "list", "--porcelain"]), !list.contains("branch " + branch) else { return }
        _ = run(path, ["symbolic-ref", "HEAD", branch])
    }

    /// 脱离分支的提交只有工作树自己引用，移走后迟早会被 Git 回收，给它留个引用。
    func pin(_ path: String, name: String) throws {
        guard let commit = lines(path, ["rev-parse", "--verify", "HEAD"])?.first else { throw CleanFailure(message: "git") }
        guard lines(path, ["rev-list", "-1", "HEAD", "--not", "--branches", "--tags", "--remotes"])?.isEmpty == false else { return }
        let safe = String(name.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) && $0.isASCII || $0 == "-" ? Character($0) : "-" })
        guard run(path, ["update-ref", "refs/modaclean/\(safe)", commit]) != nil else { throw CleanFailure(message: "git") }
    }

    func hasTrackedFiles(_ directory: String, in repository: String) -> Bool {
        guard let output = run(repository, ["ls-files", "-z", "--", directory]) else { return true }
        return !output.isEmpty
    }

    /// 仓库自带的过滤程序会在比对文件内容时被执行，命令行参数无法可靠地逐个关掉。
    /// 用户自己在全局配置里装的（例如 Git LFS）不算。
    private func definesPrograms(_ path: String) -> Bool {
        // 名称里可以有制表符等特殊字符，只能按 NUL 切分：范围、名称交替出现。
        guard let output = run(path, ["config", "--show-scope", "--name-only", "--list", "-z"]) else { return true }
        let fields = output.split(separator: 0, omittingEmptySubsequences: false).dropLast().map { String(decoding: $0, as: UTF8.self) }
        guard fields.count.isMultiple(of: 2) else { return true }
        return stride(from: 0, to: fields.count, by: 2).contains { index in
            // 只信任用户自己和系统的配置，其余范围一律当作仓库自带。
            !["global", "system", "command"].contains(fields[index])
                && ["filter.", "lfs.extension.", "lfs.customtransfer."].contains(where: fields[index + 1].hasPrefix)
        }
    }

    func inspect(_ path: String, linked: Bool) -> Repository {
        var repository = Repository(path: path)
        repository.linked = linked
        // 检查子模块时 Git 会改用子模块自己的配置，因此这里只看它指向的提交，内容由扫描器当作单独的仓库检查。
        guard !definesPrograms(path), let status = run(path, [
            "status", "--porcelain=v2", "--branch", "--show-stash", "--ignored=traditional", "--untracked-files=normal", "--ignore-submodules=dirty", "-z",
        ]) else {
            repository.failed = true
            return repository
        }
        var hasCommits = true
        Self.parse(status, into: &repository, hasCommits: &hasCommits)
        // 工作树的暂存记录存在原仓库里，不会随目录丢失。
        if linked { repository.stashes = 0 }

        let origin = lines(path, ["config", "--get-regexp", #"^remote\..*\.url$"#])?.compactMap { $0.split(separator: " ", maxSplits: 1).last.map(String.init) } ?? []
        if let local = origin.compactMap(Self.localPath).first(where: { !FileManager.default.fileExists(atPath: $0) }), origin.count == 1 {
            repository.missingOrigin = local
        }
        repository.remote = origin.first.map(Self.displayRemote)
        if !linked {
            repository.worktrees = max(0, (lines(path, ["worktree", "list", "--porcelain"])?.filter { $0.hasPrefix("worktree ") }.count ?? 1) - 1)
        }

        guard hasCommits else { return repository }
        // 工作树的分支留在原仓库；只有游离状态下的提交会失去引用。
        let scope = linked ? ["HEAD", "--not", "--branches", "--tags", "--remotes"] : ["HEAD", "--branches", "--tags", "--not", "--remotes"]
        guard let local = lines(path, ["rev-list"] + scope) else {
            repository.failed = true
            return repository
        }
        repository.localCommits = local.count
        if !local.isEmpty, local.count <= 200 { repository.merged = isMerged(path, local) }
        return repository
    }

    static func parse(_ status: Data, into repository: inout Repository, hasCommits: inout Bool) {
        var fields = status.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }[...]
        while let field = fields.popFirst() {
            switch field.first {
            case "1", "u": repository.modified += 1
            case "2":
                repository.modified += 1
                _ = fields.popFirst() // 重命名前的路径单独占一段。
            case "?": repository.untracked += 1
            case "!":
                let name = String(field.dropFirst(2))
                if !isRegenerable(name) { repository.ignored.append(name) }
            case "#":
                if field == "# branch.oid (initial)" { hasCommits = false }
                if field.hasPrefix("# branch.head "), !field.hasSuffix("(detached)") { repository.branch = String(field.dropFirst(14)) }
                if field.hasPrefix("# stash ") { repository.stashes = Int(field.dropFirst(8)) ?? 0 }
            default: break
            }
        }
    }

    /// 被忽略的文件里，除了这些都可能是密钥、数据库或本地配置，交给用户判断。
    static func isRegenerable(_ path: String) -> Bool {
        let parts = path.split(separator: "/")
        let folders: Set<Substring> = [
            "node_modules", "target", "dist", "build", "out", "coverage", "__pycache__", ".venv", "venv", ".build", ".swiftpm", ".next", ".nuxt", ".turbo",
            ".cache", ".parcel-cache", ".svelte-kit", ".vite", ".gradle", ".pytest_cache", ".mypy_cache", ".ruff_cache", "DerivedData", ".playwright-mcp",
            "playwright-report", "test-results",
        ]
        if parts.contains(where: folders.contains) { return true }
        guard let name = parts.last else { return false }
        return name == ".DS_Store" || [".log", ".tsbuildinfo", ".pyc"].contains { name.hasSuffix($0) }
    }

    static func localPath(_ url: String) -> String? {
        if url.hasPrefix("file://") { return URL(string: url)?.path }
        return url.hasPrefix("/") ? url : nil
    }

    static func displayRemote(_ url: String) -> String {
        if let local = localPath(url) { return URL(fileURLWithPath: local).standardizedFileURL.lastPathComponent }
        var text = url
        if let scheme = text.range(of: "://") { text = String(text[scheme.upperBound...]) }
        // 地址里的用户名和令牌不能出现在界面或报告里。
        if let at = text.lastIndex(of: "@") { text = String(text[text.index(after: at)...]) }
        text = text.replacingOccurrences(of: ":", with: "/")
        if let query = text.firstIndex(of: "?") { text = String(text[..<query]) }
        return text.hasSuffix(".git") ? String(text.dropLast(4)) : text
    }

    /// 变基或压缩合并后，提交编号会变，但改动内容相同。用补丁编号比对，不写入任何对象。
    private func isMerged(_ path: String, _ local: [String]) -> Bool {
        guard let head = lines(path, ["rev-list", "HEAD", "--not", "--remotes"]), Set(head) == Set(local),
              let upstream = ["refs/remotes/origin/HEAD", "refs/remotes/origin/main", "refs/remotes/origin/master"]
                  .first(where: { run(path, ["rev-parse", "--verify", "--quiet", $0]) != nil }) else { return false }
        if let cherry = lines(path, ["cherry", upstream, "HEAD"]), !cherry.isEmpty, cherry.allSatisfy({ $0.hasPrefix("-") }) { return true }

        guard let base = lines(path, ["merge-base", upstream, "HEAD"])?.first,
              let count = lines(path, ["rev-list", "--count", "\(base)..\(upstream)"])?.first.flatMap(Int.init), count > 0, count <= 2000,
              let files = run(path, ["diff", "--name-only", "-z", "--no-renames", base, "HEAD"])?.split(separator: 0).map({ String(decoding: $0, as: UTF8.self) }),
              !files.isEmpty, files.count <= 500,
              let patch = run(path, ["diff", "--no-ext-diff", "--no-textconv", "--no-renames", base, "HEAD"]),
              let mine = patchIDs(path, patch).first,
              let history = run(path, ["log", "-p", "--no-merges", "--no-ext-diff", "--no-textconv", "--no-renames", "--format=commit %H", "\(base)..\(upstream)", "--"] + files.map { ":(top,literal)\($0)" })
        else { return false }
        return patchIDs(path, history).contains(mine)
    }

    private func patchIDs(_ path: String, _ patch: Data) -> [Substring] {
        guard let output = run(path, ["patch-id", "--stable"], input: patch) else { return [] }
        return String(decoding: output, as: UTF8.self).split(separator: "\n").compactMap { $0.split(separator: " ").first }
    }
}
