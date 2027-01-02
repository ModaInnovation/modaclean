import CleanCore
import Foundation
import ModaAppCore
import ModaDesign
import SwiftUI

/// User-facing strings across both modes. Keep wording concise, natural, and free of internal jargon.
enum Wording {
    static func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file) }

    static func diskPurgeableCaption(_ disk: Disk) -> String? {
        guard disk.showsPurgeableCaption, let importantFree = disk.importantFree else { return nil }
        return tr(
            "立即可用 \(size(disk.free)) · 含系统可清除空间约 \(size(importantFree))",
            "\(size(disk.free)) immediately available · \(size(importantFree)) incl. purgeable"
        )
    }

    static func count(_ number: Int) -> String {
        number.formatted(.number.notation(.compactName).precision(.significantDigits(1...3)).locale(ModaLocale.shared.locale))
    }

    static func path(_ path: String) -> String {
        let home = NSHomeDirectory()
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }

    /// Short location: `Caches/com.example` instead of the full path.
    static func place(_ path: String) -> String {
        guard let library = path.range(of: "/Library/") else { return self.path(path) }
        return String(path[library.upperBound...])
    }

    static func ago(_ date: Date) -> String {
        if -date.timeIntervalSinceNow < 60 { return tr("刚刚", "just now") }
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = ModaLocale.shared.locale
        formatter.unitsStyle = .full
        return formatter.localizedString(for: date, relativeTo: Date())
    }

    static func date(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = ModaLocale.shared.locale
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    static func mode(_ mode: CleanMode) -> String {
        switch mode {
        case .devAI: tr("AI 开发", "Dev & AI")
        case .mac: tr("本机清理", "Mac")
        }
    }

    static func source(_ source: CleanSource) -> String {
        switch source {
        case .devAI: tr("AI 开发", "Dev & AI")
        case .macJunk: tr("系统垃圾", "System Junk")
        case .largeFiles: tr("大文件", "Large & Old")
        case .customFolder: tr("指定目录", "Custom Folder")
        case .apps: tr("应用", "Apps")
        }
    }

    static func category(_ category: FileCategory) -> String {
        switch category {
        case .video: tr("视频", "Videos")
        case .diskImage: tr("磁盘映像", "Disk Images")
        case .archive: tr("压缩与安装包", "Archives")
        case .audioImage: tr("音频与图片", "Audio & Images")
        case .other: tr("其他", "Other")
        }
    }

    static func categorySymbol(_ category: FileCategory) -> String {
        switch category {
        case .video: "film"
        case .diskImage: "opticaldiscdrive"
        case .archive: "doc.zipper"
        case .audioImage: "photo"
        case .other: "doc"
        }
    }

    static func sizeFilter(_ filter: LargeSizeFilter) -> String {
        switch filter {
        case .mb50: "50 MB+"
        case .mb100: "100 MB+"
        case .mb500: "500 MB+"
        case .gb1: "1 GB+"
        }
    }

    static func ageFilter(_ filter: LargeAgeFilter) -> String {
        switch filter {
        case .any: tr("不限时间", "Any time")
        case .days30: tr("超过 30 天", "> 30 days")
        case .days90: tr("超过 90 天", "> 90 days")
        case .year1: tr("超过 1 年", "> 1 year")
        }
    }

    static func kindFilter(_ filter: LargeKindFilter) -> String {
        switch filter {
        case .all: tr("全部类型", "All kinds")
        case .video: tr("视频", "Videos")
        case .diskImage: tr("磁盘映像", "Disk Images")
        case .archive: tr("压缩与安装包", "Archives")
        case .audioImage: tr("音频与图片", "Audio & Images")
        case .other: tr("其他", "Other")
        }
    }

    static func largeSort(_ sort: LargeSort) -> String {
        switch sort {
        case .largest: tr("最大优先", "Largest")
        case .oldest: tr("最久未改", "Oldest")
        case .name: tr("按名称", "Name")
        }
    }

    static func customFilter(_ filter: CustomFilter) -> String {
        switch filter {
        case .all: tr("全部", "All")
        case .devGit: tr("开发与 Git", "Dev & Git")
        case .large: tr("大文件", "Large")
        }
    }

    static func customSort(_ sort: CustomSort) -> String {
        switch sort {
        case .largest: tr("最大优先", "Largest")
        case .name: tr("按名称", "Name")
        case .newest: tr("最新修改", "Newest")
        }
    }

    static func devSort(_ sort: DevItemSort) -> String {
        switch sort {
        case .largest: tr("最大优先", "Largest")
        case .zombieFirst: tr("僵尸工作树优先", "Zombie worktrees first")
        }
    }

    static func zombieBadge(compact: Bool = true) -> String {
        if compact {
            return tr("已合入 / 僵尸工作树", "Merged / Zombie")
        }
        return tr("已合入 / 僵尸工作树", "Merged / Zombie Worktree")
    }

    static func zombieShortReason(_ reason: ZombieWorktreeReason) -> String {
        switch reason {
        case .upstreamGone:
            tr("干净 · 上游分支已删除 [gone]", "Clean · upstream [gone]")
        case .staleDetachedHead(let days):
            tr("干净 · 游离 HEAD 已闲置 \(days) 天", "Clean · detached HEAD stale \(days)d")
        }
    }

    static func zombieStatusFact(_ reason: ZombieWorktreeReason) -> String {
        switch reason {
        case .upstreamGone:
            tr("上游分支 [gone]", "Upstream [gone]")
        case .staleDetachedHead(let days):
            tr("游离 HEAD（\(days) 天未动）", "Detached HEAD (\(days)d stale)")
        }
    }

    static func zombieDetailExplanation(_ reason: ZombieWorktreeReason) -> String {
        switch reason {
        case .upstreamGone:
            tr(
                "工作区干净（无未提交改动、未跟踪文件、未推送提交或暂存），且上游追踪分支已删除（[gone]）。可安全解除工作树关联并移至废纸篓。",
                "Clean working tree (no uncommitted changes, untracked files, unpushed commits, or stashes) and upstream tracking branch is [gone]. Safe to detach and move to Trash."
            )
        case .staleDetachedHead(let days):
            tr(
                "工作区干净（无未提交改动、未跟踪文件、未推送提交或暂存），且处于游离 HEAD 状态已闲置 \(days) 天（超过 14 天）。可安全解除工作树关联并移至废纸篓。",
                "Clean working tree (no uncommitted changes, untracked files, unpushed commits, or stashes) with detached HEAD untouched for \(days) days (> 14 days). Safe to detach and move to Trash."
            )
        }
    }

    static func title(_ item: Item) -> String { title(item.kind, item.path, item.label) }
    static func title(_ record: CleanRecord) -> String { title(record.kind, record.path, record.label) }
    static func customTitle(_ item: Item) -> String {
        if item.kind == .artifact {
            return "\(title(item))/\(item.label)"
        }
        return title(item)
    }

    private static func title(_ kind: Kind, _ path: String, _ label: String) -> String {
        switch kind {
        case .temporary, .worktree, .cache, .xcodeData, .aiModel, .appCache, .browserCache, .appLog, .oldInstaller, .trashItem, .largeFile, .folderItem, .app, .appData:
            return label
        case .updaterResidual:
            if path.hasSuffix("/LarkShell/update/update.noindex") { return tr("飞书更新缓存", "Feishu / LarkShell Update Cache") }
            if path.hasSuffix("/LarkShell/update/update_downloading") { return tr("飞书下载中更新", "Feishu / LarkShell Downloading Update") }
            if path.hasSuffix("/LarkInternational/update/update.noindex") { return tr("Lark 国际版更新缓存", "Lark International Update Cache") }
            if path.hasSuffix("/LarkInternational/update/update_downloading") { return tr("Lark 国际版下载中更新", "Lark International Downloading Update") }
            if path.hasSuffix("/com.docker.install/in_progress") { return tr("Docker 安装器残留", "Docker Installer Residual") }
            return label
        case .agentJunk:
            if label == "Codex Archived Sessions" { return tr("Codex 已归档会话", "Codex Archived Sessions") }
            if label == "Codex Sparkle Updater Cache" { return tr("Codex Sparkle 更新缓存", "Codex Sparkle Updater Cache") }
            let prefixMap: [(String, String)] = [
                ("Codex Logs (", "Codex 日志 ("),
                ("Codex Daemon (", "Codex 守护进程 ("),
                ("Orca Scratch (", "Orca 临时目录 ("),
                ("Orca Task Log (", "Orca 任务日志 ("),
                ("Orca Step Output (", "Orca 步骤输出 ("),
            ]
            for (enPrefix, zhPrefix) in prefixMap where label.hasPrefix(enPrefix) {
                return tr(zhPrefix + label.dropFirst(enPrefix.count), label)
            }
            return label
        case .browserClone:
            return label.split(separator: ".").last.map(String.init) ?? label
        case .artifact:
            let parts = path.split(separator: "/").dropLast()
            let generic: Set<Substring> = ["frontend", "backend", "web", "site", "app", "server", "client", "repo", "source", "src", "docs", "website", "scripts"]
            if let last = parts.last, generic.contains(last), parts.count > 1 { return parts.suffix(2).joined(separator: "/") }
            return parts.last.map(String.init) ?? label
        }
    }

    static func subtitle(_ item: Item) -> String {
        switch item.kind {
        case .artifact:
            return "\(item.label) · \(path((item.path as NSString).deletingLastPathComponent))"
        case .cache, .browserClone, .appCache, .browserCache:
            return item.reasons.first.map(reason) ?? ""
        case .xcodeData:
            return item.reasons.first.map(reason) ?? path(item.path)
        case .aiModel:
            let detail = item.reasons.first.map(reason) ?? path(item.path)
            if item.path.contains("/.cache/huggingface/hub/") {
                return "Hugging Face · \(detail)"
            }
            if item.path.contains("/.lmstudio/models/") || item.path.contains("/.cache/lm-studio/models/") {
                return "LM Studio · \(detail)"
            }
            return detail
        case .appLog:
            let parent = path((item.path as NSString).deletingLastPathComponent)
            if let why = item.reasons.first, case .appRunning = why { return reason(why) }
            return [item.modified.map { tr("\(ago($0))改过", "modified \(ago($0))") }, parent].compactMap { $0 }.joined(separator: " · ")
        case .oldInstaller:
            return item.reasons.first.map(reason) ?? path(item.path)
        case .trashItem:
            if item.verdict == .keep {
                return tr("未能完整读取，已禁止清理", "Incomplete scan. This folder can’t be cleaned.")
            }
            return tr("从废纸篓永久删除（无法撤销）", "Permanently delete from Trash (cannot be undone)")
        case .largeFile:
            let parent = path((item.path as NSString).deletingLastPathComponent)
            return [item.modified.map { ago($0) }, parent].compactMap { $0 }.joined(separator: " · ")
        case .folderItem:
            if item.reasons == [.notCounted] { return reason(.notCounted) }
            if !item.repositories.isEmpty {
                let source = item.repositories.first?.remote?.split(separator: "/").last.map(String.init)
                let why = item.reasons.first.map(reason)
                return [source == item.label ? nil : source, why].compactMap { $0 }.joined(separator: " · ")
            }
            return [tr("\(item.files.formatted()) 个文件", "\(item.files.formatted()) file\(s(item.files))"),
                    item.modified.map { ago($0) }].compactMap { $0 }.joined(separator: " · ")
        case .app, .appData:
            return path(item.path)
        case .agentJunk:
            if item.isReadOnlyAdvisory {
                return tr("只读提醒（含 WAL/SHM），不可删除", "Read-only advisory (incl. WAL/SHM) — never deleted")
            }
            if item.reasons.contains(.codexArchivedSessions) {
                return tr("默认不选 · 移至废纸篓可恢复（含历史 .jsonl）", "Unchecked by default · Trash-only (archived .jsonl)")
            }
            if let why = item.reasons.first { return reason(why) }
            return path(item.path)
        case .updaterResidual:
            if let why = item.reasons.first { return reason(why) }
            return path(item.path)
        case .temporary where item.reasons == [.notGit]:
            return [item.mainType.map { tr("主要是\(fileType($0))", "Mostly \(fileType($0))") },
                    tr("\(item.files.formatted()) 个文件", "\(item.files.formatted()) file\(s(item.files))"),
                    item.modified.map { tr("\(ago($0))改过", "changed \(ago($0))") }].compactMap { $0 }.joined(separator: " · ")
        case .temporary, .worktree:
            let source = item.repositories.first?.remote?.split(separator: "/").last.map(String.init)
            let why: String? = if item.kind == .worktree, let zombie = item.zombieWorktree {
                zombieShortReason(zombie)
            } else {
                item.reasons.first.map(reason)
            }
            return [source == item.label ? nil : source, why].compactMap { $0 }.joined(separator: " · ")
        }
    }

    static func kind(_ kind: Kind) -> String {
        switch kind {
        case .temporary: tr("临时文件夹", "Temporary folders")
        case .worktree: tr("工作树", "Worktrees")
        case .artifact: tr("依赖和构建产物", "Dependencies and build output")
        case .cache: tr("下载缓存", "Download caches")
        case .xcodeData: tr("Xcode 与模拟器", "Xcode & Simulator")
        case .aiModel: tr("本地 AI 模型", "Local AI Models")
        case .browserClone: tr("浏览器副本", "Browser copies")
        case .appCache: tr("应用缓存", "App Caches")
        case .browserCache: tr("浏览器缓存", "Browser Caches")
        case .appLog: tr("应用日志", "App Logs")
        case .oldInstaller: tr("旧安装包", "Old Installers")
        case .trashItem: tr("废纸篓", "Trash")
        case .largeFile: tr("大文件", "Large Files")
        case .folderItem: tr("文件夹与文件", "Folders & Files")
        case .app: tr("应用", "Apps")
        case .appData: tr("应用的关联文件", "App files")
        case .agentJunk: tr("AI 与编程代理垃圾", "AI Agent Junk")
        case .updaterResidual: tr("更新残留", "Updater Residuals")
        }
    }

    static func symbol(_ kind: Kind) -> String {
        switch kind {
        case .temporary: "folder.badge.questionmark"
        case .worktree: "arrow.triangle.branch"
        case .artifact: "shippingbox"
        case .cache: "arrow.down.circle"
        case .xcodeData: "hammer"
        case .aiModel: "cube.transparent"
        case .browserClone: "globe"
        case .appCache: "internaldrive"
        case .browserCache: "globe"
        case .appLog: "doc.text"
        case .oldInstaller: "shippingbox"
        case .trashItem: "trash"
        case .largeFile: "doc.badge.clock"
        case .folderItem: "folder"
        case .app: "macwindow"
        case .appData: "folder"
        case .agentJunk: "terminal"
        case .updaterResidual: "arrow.triangle.2.circlepath"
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
        case .largeFile:
            return categorySymbol(item.fileKind ?? .other)
        case .folderItem:
            if !item.repositories.isEmpty { return "externaldrive" }
            if let cat = item.fileKind { return categorySymbol(cat) }
            if item.path.hasSuffix(".app") { return "macwindow" }
            return "folder"
        case .agentJunk:
            if item.isReadOnlyAdvisory { return "cylinder.split.1x2" }
            if item.reasons.contains(.codexArchivedSessions) { return "archivebox" }
            if item.reasons.contains(.agentOversizedLog) { return "doc.text" }
            if item.reasons.contains(.agentUpdaterCache) { return "arrow.triangle.2.circlepath" }
            if item.reasons.contains(.codexOldDaemonRelease) { return "shippingbox" }
            return "terminal"
        case .temporary:
            guard let type = item.mainType else { return item.repositories.isEmpty ? "folder" : "externaldrive" }
            if video.contains(type) { return "film" }
            if image.contains(type) { return "photo" }
            if audio.contains(type) { return "waveform" }
            if model.contains(type) { return "cube.transparent" }
            if archive.contains(type) { return "doc.zipper" }
            return item.repositories.isEmpty ? "folder" : "externaldrive"
        default:
            return symbol(item.kind)
        }
    }

    static func symbol(_ reason: Reason) -> String {
        switch reason {
        case .usedBy, .appRunning: "play.circle"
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
        case .xcodeData: "hammer"
        case .sharedModelBlobs: "square.stack.3d.up"
        case .regenerable: "arrow.clockwise"
        case .everythingPushed: "checkmark.icloud"
        case .merged: "arrow.triangle.merge"
        case .leftover: "sparkles"
        case .appCache: "internaldrive"
        case .browserCache: "globe"
        case .appLog: "doc.text"
        case .oldInstaller: "shippingbox"
        case .recentInstaller: "clock"
        case .inTrash: "trash"
        case .largeFile: "doc.badge.clock"
        case .customFolderEntry: "folder"
        case .notCounted: "lock"
        case .recentlyModifiedAgent, .recentlyModifiedUpdater: "clock"
        case .agentDatabaseAdvisory: "cylinder.split.1x2"
        case .codexArchivedSessions: "archivebox"
        case .agentScratch: "folder.badge.minus"
        case .agentOversizedLog: "doc.text"
        case .codexPastYearLog: "calendar"
        case .agentUpdaterCache, .updaterResidual: "arrow.triangle.2.circlepath"
        case .codexOldDaemonRelease: "shippingbox"
        }
    }

    static func skip(_ reason: SkipReason) -> String {
        switch reason {
        case .missing: tr("已经不在了", "Already gone")
        case .changed: tr("扫描后有变化，没有动它", "Changed since the scan, so it was left alone")
        case .usedBy(let name): tr("\(name) 正在使用", "In use by \(name)")
        case .notAllowed: tr("不在允许清理的范围内", "Outside the places modaClean may touch")
        case .cannotRescue(let reasons): tr("没法保全：\(reasons.map(self.reason).joined(separator: "，"))", "Can’t be saved: \(reasons.map(self.reason).joined(separator: ", "))")
        case .running: tr("正在运行，请先退出，包括菜单栏图标", "It’s running. Quit it first, including its menu bar icon")
        case .notEnoughSpace: tr("磁盘空间不够放备份", "Not enough space for the backup")
        }
    }

    static func failure(_ message: String) -> String {
        switch message {
        case "busy": tr("请等待当前操作完成。", "Wait for the current operation to finish.")
        case "history": tr("无法保存清理记录，项目留在原处。", "Couldn’t save the record. The item remains in place.")
        case "trashBlocked": tr("未能删除，项目已放回废纸篓。", "Couldn’t delete this item. It was returned to Trash.")
        case "trashHistory": tr("无法保存清理记录，项目已放回废纸篓。", "Couldn’t save the cleanup record. The item was returned to Trash.")
        case "verify": tr("备份核对不一致，原文件夹没有动", "The backup didn’t match, so the original wasn’t touched")
        case "cancelled": tr("已停止，留在原处", "Stopped, so it was left in place")
        case "denied": tr("macOS 拒绝了移动操作，请检查文件权限。", "macOS denied the move. Check the file permissions.")
        case "changed": tr("扫描后有变化，没有动它", "Changed since the scan, so it was left alone")
        case "noTrash": tr("此卷宗不支持废纸篓，未删除任何文件。", "This volume doesn’t have a Trash, so nothing was deleted.")
        default: tr("没有成功，原文件夹没有动（\(message)）", "Didn’t work, and the original wasn’t touched (\(message))")
        }
    }

    static func duration(_ seconds: Int) -> String {
        let minutes = seconds / 60
        return minutes < 60 ? String(format: "%d:%02d", minutes, seconds % 60)
            : String(format: "%d:%02d:%02d", minutes / 60, minutes % 60, seconds % 60)
    }

    static func eraseProgress(_ progress: EraseProgress) -> String {
        switch progress.issue {
        case .unknown, .changed, .history:
            return tr("无法核实删除结果。请在「清理记录」中核对暂存内容。", "Deletion couldn’t be verified. Check temporary storage in History.")
        case .denied, .io:
            return tr("删除失败。请在「清理记录」中查看余项，下次打开时将重试。", "Deletion failed. Check remaining items in History. modaClean will retry on next launch.")
        default:
            let count = progress.remaining.map { tr("约剩 \($0) 个文件。", "About \($0) files left. ") }
                ?? tr("剩余数量未知。", "Remaining count unknown. ")
            return count + tr("余项已暂存，下次打开时继续删除。", "Staged items will resume on next launch.")
        }
    }

    static func trashProgress(_ progress: TrashProgress) -> String {
        guard let removed = progress.removed else { return tr("清理中断，删除数量未知", "Interrupted. Deletion count unknown.") }
        if removed == 0 { return tr("未删除，原位置不可用", "Nothing deleted. Original location unavailable.") }
        return tr("已永久删除其中 \(removed) 项", removed == 1 ? "1 entry permanently deleted" : "\(removed) entries permanently deleted")
    }

    static func customFolderError(_ error: CustomFolderError) -> String {
        switch error {
        case .systemProtected:
            tr("出于安全考虑，不能扫描或清理系统目录、资源库或废纸篓。", "For safety, system folders, Library, and Trash can’t be scanned or cleaned here.")
        case .notFound(let p):
            tr("找不到目录：\(path(p))", "Folder not found: \(path(p))")
        case .notDirectory(let p):
            tr("这不是一个目录：\(path(p))", "Not a folder: \(path(p))")
        case .unreadable(let p):
            tr("无法读取该目录：\(path(p))", "Can’t read folder: \(path(p))")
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
        case .appRunning(let name): tr("请先退出 \(name)", "Quit \(name) first")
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
        case .xcodeData: tr("Xcode 构建、设备支持或模拟器数据，确认不再需要后移至废纸篓", "Xcode build, device support, or simulator data — review before moving to Trash")
        case .sharedModelBlobs: tr("Ollama 模型共享内容寻址数据块，按整个 models 目录移至废纸篓以免破坏其他模型（删除单个模型请用 ollama rm）", "Ollama models share content-addressed blobs; moved together to Trash so other models aren’t corrupted (use ‘ollama rm’ to delete one model)")
        case .unreadable(let n): tr("\(n) 个文件夹读不到", "\(n) folder\(s(n)) can’t be read")
        case .regenerable: tr("需要时重新安装或构建即可恢复", "Comes back when you install or build again")
        case .everythingPushed: tr("内容都已推送到远端", "Everything is pushed to its remote")
        case .merged(let n): tr("\(n) 个提交已合入主分支", "\(n) commit\(s(n)) already merged")
        case .leftover: tr("工具用完留下的，不会再用到", "Left by a tool and no longer used")
        case .appCache: tr("应用缓存，需要时会自动重新生成", "App cache, rebuilt automatically when needed")
        case .browserCache: tr("仅浏览器缓存，不影响历史记录、Cookie 与登录状态", "Browser cache only; history, cookies, and logins stay untouched")
        case .appLog: tr("应用日志，清理不影响使用", "App and diagnostic logs")
        case .oldInstaller(let days): tr("\(days) 天前下载的安装包，将移至废纸篓", "Installer downloaded \(days) days ago — moves to Trash")
        case .recentInstaller: tr("最近 7 天下载的安装包，默认不选", "Downloaded within the last 7 days — unchecked by default")
        case .inTrash: tr("已在废纸篓中，选中后将永久删除（无法撤销）", "Already in Trash — selecting will permanently delete it (cannot be undone)")
        case .largeFile: tr("大文件，请确认后再移至废纸篓", "Large file — review carefully before moving to Trash")
        case .notCounted: tr("没有读取权限", "No permission to read")
        case .customFolderEntry: tr("所选目录中的文件或文件夹，将移至废纸篓", "Folder or file inside selected directory — moves to Trash")
        case .recentlyModifiedAgent(let hours): tr("近 \(hours) 小时内有写入，已暂缓清理", "Modified within the last \(hours) hours — deferred for safety")
        case .recentlyModifiedUpdater(let hours): tr("近 \(hours) 小时内有更新写入，已暂缓清理", "Updated within the last \(hours) hours — deferred for safety")
        case .agentDatabaseAdvisory: tr("Codex 历史数据库体积较大（含 WAL/SHM），仅只读提醒，永远不会进入清理计划", "Large Codex SQLite database (incl. WAL/SHM). Read-only advisory; never added to cleanup plans")
        case .codexArchivedSessions: tr("已归档会话目录（默认不选，唯一允许 .jsonl 的手动确认项，仅移至废纸篓可恢复，受 48 小时写入保护；.db/.sqlite 永远禁止清理）", "Archived sessions folder (unchecked by default; sole opt-in .jsonl exception, Trash-only & recoverable, 48h write guard; .db/.sqlite remain forbidden everywhere)")
        case .agentScratch: tr("代理会话临时目录（超过 48 小时无写入，且不含数据库或会话日志），移至废纸篓", "Agent scratch directory (idle > 48h, no database or session files) — moves to Trash")
        case .agentOversizedLog: tr("超过 50 MB 且 48 小时未写入的工具输出日志，移至废纸篓", "Oversized tool output log (> 50 MB, idle > 48h) — moves to Trash")
        case .codexPastYearLog: tr("往年 Codex 日志目录（即使 Codex 运行中也可移至废纸篓）", "Past-year Codex log directory (moves to Trash even while Codex is running)")
        case .agentUpdaterCache: tr("过期 Sparkle 更新包缓存（超过 48 小时无写入），移至废纸篓", "Stale Sparkle updater cache (idle > 48h) — moves to Trash")
        case .codexOldDaemonRelease: tr("旧版 Codex daemon 目录（始终保留最新 1 版），移至废纸篓", "Old Codex daemon release (always keeps the latest 1 release) — moves to Trash")
        case .updaterResidual: tr("应用更新临时残留（保留更新器与任务文件，仅移至废纸篓）", "App updater residual (keeps updater binary & task metadata; moves to Trash)")
        }
    }

    private static func s(_ n: Int) -> String { n == 1 ? "" : "s" }

    private static func list(_ names: [String], _ separator: String) -> String {
        names.prefix(3).joined(separator: separator) + (names.count > 3 ? tr(" 等 \(names.count) 项", " and \(names.count - 3) more") : "")
    }

    static func dockerCategory(_ category: DockerDFCategory) -> String {
        switch category {
        case .images: tr("镜像", "Images")
        case .containers: tr("容器", "Containers")
        case .volumes: tr("数据卷", "Local Volumes")
        case .buildCache: tr("构建缓存", "Build Cache")
        }
    }

    static func dockerVolumeSize(_ bytes: Int64?, complete: Bool = true) -> String {
        guard let bytes else { return tr("体积未知", "Size unknown") }
        let formatted = size(bytes)
        return complete ? formatted : "≈ \(formatted)"
    }

    static func dockerNamedVolumePreview(_ volumes: [DockerDanglingVolume], limit: Int = 6) -> String {
        let head = volumes.prefix(limit).map(\.name).joined(separator: ", ")
        let remaining = volumes.count - min(volumes.count, limit)
        if remaining > 0 {
            return head + tr(" 等 \(volumes.count) 个", " and \(remaining) more")
        }
        return head
    }

    static func dockerStatusTitle(_ status: DockerInventory.Status) -> String {
        switch status {
        case .available: tr("Docker 守护进程已连接", "Docker daemon connected")
        case .daemonStopped: tr("Docker 守护进程未运行", "Docker daemon is stopped")
        case .notInstalled: tr("未检测到 Docker CLI", "Docker CLI not found")
        case .timedOut: tr("Docker 命令读取超时", "Docker inspection timed out")
        case .error: tr("无法读取 Docker 状态", "Couldn’t inspect Docker")
        }
    }

    static func dockerStatusDetail(_ docker: DockerInventory) -> String {
        switch docker.status {
        case .available:
            if docker.entries.isEmpty {
                return tr("未发现镜像、容器、数据卷或构建缓存。", "No images, containers, volumes, or build cache reported.")
            }
            return tr("已只读解析 docker system df 输出，清理操作请在终端自行执行。", "Read-only output from docker system df. Run prune commands in Terminal if needed.")
        case .daemonStopped:
            return docker.vmDisks.isEmpty
                ? tr("启动 Docker Desktop、OrbStack 或 Colima 后可查看镜像与缓存分类明细。", "Start Docker Desktop, OrbStack, or Colima to view image and cache breakdowns.")
                : tr("守护进程未运行，下方仍显示已发现的虚拟磁盘文件占用。", "The daemon is stopped, so live breakdowns are unavailable. Discovered VM disk files are listed below.")
        case .notInstalled:
            return docker.vmDisks.isEmpty
                ? tr("未在常见路径找到 docker 命令。", "No docker executable was found in standard locations.")
                : tr("未找到 docker 命令，但仍检测到本地虚拟磁盘文件。", "No docker executable was found, though local VM disk files remain on disk.")
        case .timedOut:
            return tr("为避免卡住界面，读取已在短超时后自动结束。请检查 Docker 状态后重试。", "Stopped automatically after a short timeout to keep the app responsive. Check Docker and retry.")
        case .error(let message):
            return message
        }
    }

    // MARK: - Space Advisor (Read-Only)

    static func swapStatusTitle(_ swap: SwapAdvisory) -> String {
        guard swap.source != .unavailable else {
            return tr("无法读取交换空间占用", "Swap usage unavailable")
        }
        if swap.needsRestartReminder {
            return tr("交换空间已超过 15 GB，建议适时重启", "Swap exceeds 15 GB — restart recommended")
        }
        return tr("交换空间占用正常", "Swap usage is healthy")
    }

    static func swapStatusDetail(_ swap: SwapAdvisory) -> String {
        guard swap.source != .unavailable else {
            return tr("无法从 vm.swapusage 或 /System/Volumes/VM 读取交换空间。", "Could not read swap usage from vm.swapusage or /System/Volumes/VM.")
        }
        let usedText = size(swap.effectiveBytes)
        let allocText = swap.allocatedBytes > 0 ? size(swap.allocatedBytes) : usedText
        let base: String = if swap.swapfileCount > 0 {
            tr(
                "已用 \(usedText) · 已分配 \(allocText)（\(swap.swapfileCount) 个 swapfile）",
                "Used \(usedText) · Allocated \(allocText) (\(swap.swapfileCount) swapfile\(swap.swapfileCount == 1 ? "" : "s"))"
            )
        } else {
            tr("已用 \(usedText) · 已分配 \(allocText)", "Used \(usedText) · Allocated \(allocText)")
        }
        if swap.needsRestartReminder {
            return base + tr("。重启 macOS 可安全释放交换空间。", ". Restart macOS to safely reclaim swap space.")
        }
        return base + tr("。无需操作，未读取 APFS 容器总差值。", ". Healthy. Measured via vm.swapusage, not APFS container totals.")
    }

    static func swapOverviewNotice(_ swap: SwapAdvisory) -> String {
        tr(
            "交换空间已用 \(size(swap.effectiveBytes))（超过 15 GB），适时重启 macOS 可安全回收空间。",
            "Swap usage is \(size(swap.effectiveBytes)) (> 15 GB). Restarting macOS safely reclaims swap space."
        )
    }

    static func icloudStatusDetail(_ icloud: ICloudDriveAdvisory) -> String {
        switch icloud.status {
        case .available:
            if icloud.topDirectories.isEmpty && icloud.totalLocalBytes == 0 {
                return tr("未发现本机已下载的 iCloud 云盘目录（仅云端占位文件未触发下载）。", "No locally downloaded iCloud Drive directories found (cloud-only files untouched).")
            }
            let skippedNote = icloud.skippedDatalessCount > 0
                ? tr(" · 已跳过 \(icloud.skippedDatalessCount) 个仅云端项", " · Skipped \(icloud.skippedDatalessCount) cloud-only")
                : ""
            return tr(
                "仅统计本机物理占用，绝不触发下载\(skippedNote)。在访达中右键 →「移除下载项」即可释放。",
                "Local physical bytes only; never triggers downloads\(skippedNote). Right-click in Finder → Remove Download."
            )
        case .permissionRequired:
            return tr(
                "需要「完全磁盘访问权限」才能读取 iCloud 云盘本机占用，不会误报为 0。",
                "Full Disk Access is required to inspect local iCloud Drive downloads (never reported as 0)."
            )
        case .notConfigured:
            return tr("未检测到 iCloud 云盘目录（~/Library/Mobile Documents/com~apple~CloudDocs）。", "iCloud Drive folder not found on this Mac.")
        case .error:
            return tr("读取 iCloud 云盘目录失败，未触发任何下载。", "Could not inspect iCloud Drive without triggering downloads.")
        }
    }

    static func tartIdleBadge(_ days: Int) -> String {
        tr("闲置 \(days) 天", "Idle \(days)d")
    }

    static var tartSharedBlockWarning: String {
        tr(
            "检测到 APFS 共享块：删除单个克隆虚拟机仅释放「独占可回收」体积，底座共享块会继续保留。",
            "APFS shared blocks detected: deleting this VM frees only its exclusive private size while shared base blocks stay."
        )
    }

    static func imAppName(_ kind: IMMediaAppKind) -> String {
        switch kind {
        case .wechat: tr("微信", "WeChat")
        case .feishuLark: tr("飞书 / Lark", "Feishu / Lark")
        }
    }

    static func imBuiltinPath(_ kind: IMMediaAppKind) -> String {
        switch kind {
        case .wechat: tr("微信 → 设置 → 通用 → 存储空间管理", "WeChat → Settings → General → Storage")
        case .feishuLark: tr("飞书 / Lark → 设置 → 存储空间 → 清理缓存", "Feishu / Lark → Settings → Storage → Clear Cache")
        }
    }

    static func imGuidanceNote(_ kind: IMMediaAppKind) -> String {
        switch kind {
        case .wechat:
            tr("系统垃圾仅清理更新残留；聊天图片、视频与文件请在微信内置存储管理中清理。", "System Junk only cleans updater residuals. Clear chat media inside WeChat Storage.")
        case .feishuLark:
            tr("系统垃圾仅清理更新残留；聊天缓存与媒体文件请在飞书 / Lark 设置中清理。", "System Junk only cleans updater residuals. Clear chat media inside Feishu / Lark.")
        }
    }

    // MARK: - Apps Smart Enhancement

    static func lastUsedSummary(_ date: Date?, neverOpened: Bool = false) -> String {
        guard let date else {
            return neverOpened
                ? tr("尚未使用", "Never opened")
                : tr("暂无使用记录", "No usage record")
        }
        return tr("上次使用 \(ago(date))", "Last used \(ago(date))")
    }

    static func officialUninstallerTitle(_ advice: OfficialUninstallerAdvice) -> String {
        switch advice.kind {
        case .adobeCreativeCloud:
            tr("建议使用 Adobe Creative Cloud 卸载", "Use Adobe Creative Cloud to uninstall")
        case .bundledUninstaller:
            if let name = advice.managerName, !name.isEmpty {
                tr("检测到官方卸载器（\(name)）", "Official uninstaller detected (\(name))")
            } else {
                tr("建议使用官方卸载器", "Use the official uninstaller")
            }
        }
    }

    static func officialUninstallerDetail(_ advice: OfficialUninstallerAdvice) -> String {
        switch advice.kind {
        case .adobeCreativeCloud:
            tr(
                "仅将 .app 移到废纸篓可能会留下 Creative Cloud 许可、插件与系统级组件。建议优先通过 Adobe Creative Cloud 或官方卸载程序移除。",
                "Moving only the .app to Trash leaves Creative Cloud helpers, plugins, and system components behind. Use Adobe Creative Cloud or the official uninstaller instead."
            )
        case .bundledUninstaller:
            tr(
                "检测到同目录自带官方卸载程序。为完整移除辅助组件与注册项，建议优先运行官方卸载器。",
                "An official uninstaller sits alongside this app. Prefer running it to remove helper tools and system registrations cleanly."
            )
        }
    }
}

extension MapBlock {
    var displayTitle: String {
        switch id {
        case "mac-junk": tr("系统垃圾", "System Junk")
        case "mac-large": tr("大文件", "Large & Old")
        default: customTitle ?? verdict.title
        }
    }
}

extension MapTile {
    var title: String { customTitle ?? item.map(Wording.title) ?? tr("其余 \(items.count) 项", "\(items.count) more") }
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
        case .keep: tr("删掉会丢东西，已经替你拦下。", "Held back, so no work gets lost.")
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
