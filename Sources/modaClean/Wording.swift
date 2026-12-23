import CleanCore
import Foundation
import ModaAppCore
import ModaDesign
import SwiftUI

/// 界面上的说法都在这里：只说用户关心的结果，不出现内部状态名。
enum Wording {
    static func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file) }

    static func count(_ number: Int) -> String {
        number.formatted(.number.notation(.compactName).precision(.significantDigits(1...3)).locale(ModaLocale.shared.locale))
    }

    static func path(_ path: String) -> String {
        let home = NSHomeDirectory()
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }

    static func ago(_ date: Date) -> String {
        if -date.timeIntervalSinceNow < 60 { return tr("刚刚", "just now") }
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = ModaLocale.shared.locale
        formatter.unitsStyle = .full
        return formatter.localizedString(for: date, relativeTo: Date())
    }

    static func title(_ item: Item) -> String { title(item.kind, item.path, item.label) }
    static func title(_ record: CleanRecord) -> String { title(record.kind, record.path, record.label) }

    private static func title(_ kind: Kind, _ path: String, _ label: String) -> String {
        switch kind {
        case .temporary, .worktree, .cache: return label
        case .browserClone: return label.split(separator: ".").last.map(String.init) ?? label
        case .artifact:
            let parts = path.split(separator: "/").dropLast()
            // frontend、web 这类名字到处都有，带上外层才认得出是哪个项目。
            let generic: Set<Substring> = ["frontend", "backend", "web", "site", "app", "server", "client", "repo", "source", "src", "docs", "website", "scripts"]
            if let last = parts.last, generic.contains(last), parts.count > 1 { return parts.suffix(2).joined(separator: "/") }
            return parts.last.map(String.init) ?? label
        }
    }

    static func subtitle(_ item: Item) -> String {
        switch item.kind {
        case .artifact: return "\(item.label) · \(path((item.path as NSString).deletingLastPathComponent))"
        case .cache, .browserClone: return item.reasons.first.map(reason) ?? ""
        case .temporary where item.reasons == [.notGit]:
            // 整组都是同一个原因，写出来帮不上忙；说说里面是什么、多久没动。
            return [item.mainType.map { tr("主要是\(fileType($0))", "Mostly \(fileType($0))") },
                    tr("\(item.files.formatted()) 个文件", "\(item.files.formatted()) file\(s(item.files))"),
                    item.modified.map { tr("\(ago($0))改过", "changed \(ago($0))") }].compactMap { $0 }.joined(separator: " · ")
        case .temporary, .worktree:
            let source = item.repositories.first?.remote?.split(separator: "/").last.map(String.init)
            let why = item.reasons.first.map(reason)
            return [source == item.label ? nil : source, why].compactMap { $0 }.joined(separator: " · ")
        }
    }

    static func kind(_ kind: Kind) -> String {
        switch kind {
        case .temporary: tr("临时文件夹", "Temporary folders")
        case .worktree: tr("工作树", "Worktrees")
        case .artifact: tr("依赖和构建产物", "Dependencies and build output")
        case .cache: tr("下载缓存", "Download caches")
        case .browserClone: tr("浏览器副本", "Browser copies")
        }
    }

    static func symbol(_ kind: Kind) -> String {
        switch kind {
        case .temporary: "folder.badge.questionmark"
        case .worktree: "arrow.triangle.branch"
        case .artifact: "shippingbox"
        case .cache: "arrow.down.circle"
        case .browserClone: "globe"
        }
    }

    private static let video: Set<String> = ["mp4", "mov", "mkv", "m4s", "webm", "avi", "m4v", "ts"]
    private static let image: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "heic", "tiff", "psd"]
    private static let audio: Set<String> = ["wav", "mp3", "m4a", "aac", "flac", "aiff"]
    private static let model: Set<String> = ["safetensors", "gguf", "onnx", "pt", "pth", "ckpt"]
    private static let archive: Set<String> = ["zip", "gz", "tgz", "xz", "zst", "tar", "dmg", "pkg", "7z"]

    private static func fileType(_ name: String) -> String {
        if video.contains(name) { return tr("视频", "video") }
        if image.contains(name) { return tr("图片", "images") }
        if audio.contains(name) { return tr("音频", "audio") }
        if model.contains(name) { return tr("模型文件", "model files") }
        if archive.contains(name) { return tr("压缩包和安装包", "archives") }
        return tr(" \(name.uppercased()) 文件", "\(name.uppercased()) files")
    }

    /// 每一项的图标，说明它是什么，而不是该不该删。
    static func symbol(_ item: Item) -> String {
        switch item.kind {
        case .artifact:
            switch item.label {
            case ".build": return "swift"
            case "target": return "gearshape.2"
            case ".venv", "venv": return "curlybraces"
            case "node_modules": return "shippingbox"
            default: return "hammer"
            }
        case .temporary:
            guard let type = item.mainType else { return item.repositories.isEmpty ? "folder" : "externaldrive" }
            if video.contains(type) { return "film" }
            if image.contains(type) { return "photo" }
            if audio.contains(type) { return "waveform" }
            if model.contains(type) { return "cube.transparent" }
            if archive.contains(type) { return "doc.zipper" }
            return item.repositories.isEmpty ? "folder" : "externaldrive"
        default: return symbol(item.kind)
        }
    }

    static func symbol(_ reason: Reason) -> String {
        switch reason {
        case .usedBy: "play.circle"
        case .uncommitted: "pencil"
        case .untracked: "doc.badge.plus"
        case .localCommits: "arrow.up.circle"
        case .stashes: "tray.full"
        case .hiddenChanges: "eye.slash"
        case .lendsObjects, .borrowsObjects: "link"
        case .locked: "lock"
        case .noRemote, .originMissing: "icloud.slash"
        case .hasWorktrees: "arrow.triangle.branch"
        case .unchecked, .unreadable: "questionmark.circle"
        case .ignoredFiles: "key"
        case .notGit: "eye"
        case .looseFiles: "doc.on.doc"
        case .recentlyChanged: "clock"
        case .costly: "hourglass"
        case .tracked: "doc.text"
        case .regenerable: "arrow.clockwise"
        case .everythingPushed: "checkmark.icloud"
        case .merged: "arrow.triangle.merge"
        case .leftover: "sparkles"
        }
    }

    static func skip(_ reason: SkipReason) -> String {
        switch reason {
        case .missing: tr("已经不在了", "Already gone")
        case .changed: tr("扫描后有变化，没有动它", "Changed since the scan, so it was left alone")
        case .usedBy(let name): tr("\(name) 正在使用", "In use by \(name)")
        case .notAllowed: tr("不在允许清理的范围内", "Outside the places modaClean may touch")
        case .cannotRescue(let reasons): tr("没法保全：\(reasons.map(self.reason).joined(separator: "，"))", "Can’t be saved: \(reasons.map(self.reason).joined(separator: ", "))")
        case .notEnoughSpace: tr("磁盘空间不够放备份", "Not enough space for the backup")
        }
    }

    static func failure(_ message: String) -> String {
        switch message {
        case "verify": tr("备份核对不一致，原文件夹没有动", "The backup didn’t match, so the original wasn’t touched")
        case "changed": tr("扫描后有变化，没有动它", "Changed since the scan, so it was left alone")
        default: tr("没有成功，原文件夹没有动（\(message)）", "Didn’t work, and the original wasn’t touched (\(message))")
        }
    }

    static var disconnected: String {
        tr("文件都放回来了，但它所属的仓库已经搬走或删除，Git 命令暂时用不了。", "The files are back, but the repository they belong to has moved or been deleted, so Git won’t work there yet.")
    }

    static func restoreFailure(_ error: Error) -> String {
        switch error as? Cleaner.RestoreFailure {
        case .occupied: tr("原来的位置已经有同名文件夹了，请先改名或移开。", "Something with the same name is already there. Rename or move it first.")
        case .gone: tr("废纸篓里已经找不到它，也没有备份。", "It’s no longer in the Trash, and there’s no backup.")
        case .denied: tr("系统不允许应用从废纸篓取回。请在废纸篓里右键点它，选「放回原处」。", "macOS doesn’t let apps take items out of the Trash. Control-click it in the Trash and choose Put Back.")
        case nil: tr("没有放回去：\(error.localizedDescription)", "Couldn’t put it back: \(error.localizedDescription)")
        }
    }

    static func agent(_ agent: Agent) -> String {
        switch agent {
        case .claude: "Claude Code"
        case .codex: "Codex"
        case .orca: "Orca"
        }
    }

    static func reason(_ reason: Reason) -> String {
        switch reason {
        case .usedBy(let name): tr("\(name) 正在使用", "In use by \(name)")
        case .uncommitted(let n): tr("\(n) 个文件改过没提交", "\(n) changed file\(s(n)) not committed")
        case .untracked(let n): tr("\(n) 个新文件没提交", "\(n) new file\(s(n)) not committed")
        case .localCommits(let n): tr("\(n) 个提交没推送", "\(n) commit\(s(n)) not pushed")
        case .stashes(let n): tr("\(n) 条暂存记录", "\(n) stash\(n == 1 ? "" : "es")")
        case .hiddenChanges(let n): tr("\(n) 个文件设了让 Git 忽略改动，看不出改没改", "\(n) file\(s(n)) set to hide changes from Git")
        case .lendsObjects: tr("另一个仓库借用着它的数据，搬走会弄坏那边", "Another repository borrows its data and would break without it")
        case .locked: tr("工作树被锁住了，说明有人想留着它", "This worktree is locked, so someone wants to keep it")
        case .borrowsObjects: tr("有一部分数据在别的仓库里", "Part of its data lives in another repository")
        case .noRemote: tr("没有远端，只有这一份", "No remote. This is the only copy")
        case .originMissing: tr("来源仓库已经不在，这可能是唯一一份", "Its source repository is gone. This may be the only copy")
        case .hasWorktrees(let n): tr("还有 \(n) 个工作树依赖它", "\(n) worktree\(s(n)) depend\(n == 1 ? "s" : "") on it")
        case .unchecked: tr("读不出仓库状态，无法确认有没有未保存的内容", "Its repository can’t be read, so unsaved work can’t be ruled out")
        case .ignoredFiles(let names): tr("有不受 Git 管理的文件：\(list(names, "、"))", "Has files Git ignores: \(list(names, ", "))")
        case .notGit: tr("不是 Git 仓库，要你来判断还用不用", "Not a Git repository. Only you know if it’s still needed")
        case .looseFiles(let n): tr("仓库外还有 \(n) 个文件", "\(n) file\(s(n)) outside the repository")
        case .recentlyChanged: tr("24 小时内改过", "Changed in the last 24 hours")
        case .costly: tr("重新下载比较慢", "Slow to download again")
        case .tracked: tr("里面有项目文件，不只是产物", "Holds project files, not just output")
        case .unreadable(let n): tr("\(n) 个文件夹读不到", "\(n) folder\(s(n)) can’t be read")
        case .regenerable: tr("需要时重新安装或构建即可恢复", "Comes back when you install or build again")
        case .everythingPushed: tr("内容都已推送到远端", "Everything is pushed to its remote")
        case .merged(let n): tr("\(n) 个提交已合入主分支", "\(n) commit\(s(n)) already merged")
        case .leftover: tr("工具用完留下的，不会再用到", "Left by a tool and no longer used")
        }
    }

    private static func s(_ n: Int) -> String { n == 1 ? "" : "s" }

    private static func list(_ names: [String], _ separator: String) -> String {
        names.prefix(3).joined(separator: separator) + (names.count > 3 ? tr(" 等 \(names.count) 项", " and \(names.count - 3) more") : "")
    }
}

extension MapTile {
    var title: String { item.map(Wording.title) ?? tr("其余 \(items.count) 项", "\(items.count) more") }
    var symbol: String { item.map(Wording.symbol) ?? "square.stack.3d.up" }
}

extension Verdict {
    var title: String {
        switch self {
        case .safe: tr("可以清理", "Safe to clean")
        case .review: tr("需要确认", "Needs a look")
        case .keep: tr("有未保存内容", "Has unsaved work")
        case .inUse: tr("正在使用", "In use")
        }
    }

    var explanation: String {
        switch self {
        case .safe: tr("能重新生成，或内容都已推送到远端。", "Can be rebuilt, or is already pushed to a remote.")
        case .review: tr("看不出还用不用，由你决定。默认不选。", "We can’t tell if you still need these. You decide.")
        case .keep: tr("删掉会丢东西，已经替你拦下。", "Cleaning these would lose work, so they’re held back.")
        case .inUse: tr("有程序正在用，等它结束后再看。", "A program is using these. Check back when it’s done.")
        }
    }

    var symbol: String {
        switch self {
        case .safe: "checkmark.circle"
        case .review: "eye.circle"
        case .keep: "lock.circle"
        case .inUse: "play.circle"
        }
    }
}
