import CleanCore
import ModaAppCore
import ModaDesign
import SwiftUI

struct DetailView: View {
    let model: CleanModel
    let rescue: (Item) -> Void

    var body: some View {
        SwiftUI.Group {
            if let item = model.focusedItem {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        heading(item)
                        if item.isPermanentTrashDelete {
                            permanentTrashWarning
                        } else if item.isReadOnlyAdvisory {
                            readOnlyAdvisoryBanner
                        } else if item.reasons.contains(.codexArchivedSessions) {
                            archivedSessionsBanner
                        }
                        if let verdict = item.verdict { conclusion(item, verdict) }
                        space(item)
                        facts(item)
                        actions(item)
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, ModaSettingsLayout.titleBarHeight)
                    .padding(.bottom, 16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollBounceBehavior(.basedOnSize)
            } else {
                VStack(spacing: 6) {
                    Text(tr("选一项查看依据", "Pick an item to see why")).font(ModaTypography.body)
                    Text(returnHint).font(.system(size: 11)).multilineTextAlignment(.center)
                }
                .foregroundStyle(ModaTheme.quiet)
                .padding(20)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ModaTheme.surfaceWindow)
    }

    private var returnHint: String {
        switch model.page {
        case .largeFiles:
            tr("↑ ↓ 移动，空格选中，回车快速查看", "↑ ↓ to move, Space to select, Return to Quick Look")
        case .customFolder:
            tr("↑ ↓ 移动，空格选中，回车打开目录或在访达中显示", "↑ ↓ to move, Space to select, Return to open folder or show in Finder")
        default:
            tr("↑ ↓ 移动，空格选中，回车在访达中显示", "↑ ↓ to move, Space to select, Return to show in Finder")
        }
    }

    private var permanentTrashWarning: some View {
        let shape = RoundedRectangle(cornerRadius: ModaRadius.card, style: .continuous)
        return HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(ModaTheme.danger)
                .accessibilityHidden(true)
            Text(tr("选中此项将从废纸篓永久删除（无法撤销）。", "Selecting this item will permanently delete it from Trash (cannot be undone)."))
                .font(ModaTypography.caption)
                .foregroundStyle(ModaTheme.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ModaTheme.danger.opacity(0.08), in: shape)
        .overlay(shape.strokeBorder(ModaTheme.danger.opacity(0.32), lineWidth: 0.75))
    }

    private var readOnlyAdvisoryBanner: some View {
        let shape = RoundedRectangle(cornerRadius: ModaRadius.card, style: .continuous)
        return HStack(alignment: .top, spacing: 8) {
            Image(systemName: "info.circle.fill")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(Verdict.keep.color)
                .accessibilityHidden(true)
            Text(tr("此数据库仅作只读体积提醒（含 -wal 与 -shm 文件），不可勾选且永远不会进入清理计划。", "Read-only size advisory (includes sibling -wal and -shm files). Cannot be selected and is never added to cleanup plans."))
                .font(ModaTypography.caption)
                .foregroundStyle(ModaTheme.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Verdict.keep.glow.opacity(0.10), in: shape)
        .overlay(shape.strokeBorder(Verdict.keep.color.opacity(0.28), lineWidth: 0.75))
    }

    private var archivedSessionsBanner: some View {
        let shape = RoundedRectangle(cornerRadius: ModaRadius.card, style: .continuous)
        return HStack(alignment: .top, spacing: 8) {
            Image(systemName: "archivebox.fill")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(Verdict.review.color)
                .accessibilityHidden(true)
            Text(tr("仅此处允许手动确认清理已归档 .jsonl 会话（默认不选、移至废纸篓可恢复，且受 48 小时写入保护）。.db/.sqlite 永远禁止清理。", "Sole opt-in location allowing archived .jsonl sessions (default unchecked, Trash-only & recoverable, 48h write guard). .db/.sqlite files remain forbidden everywhere."))
                .font(ModaTypography.caption)
                .foregroundStyle(ModaTheme.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Verdict.review.glow.opacity(0.10), in: shape)
        .overlay(shape.strokeBorder(Verdict.review.color.opacity(0.28), lineWidth: 0.75))
    }

    private func heading(_ item: Item) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            SymbolTile(symbol: Wording.symbol(item), verdict: item.verdict ?? .inUse, size: 44).padding(.bottom, 5)
            Text(Wording.title(item)).font(.system(size: 16, weight: .semibold)).fixedSize(horizontal: false, vertical: true)
            Text(Wording.kind(item.kind)).font(.system(size: 11.5)).foregroundStyle(ModaTheme.quiet)
            Text(Wording.path(item.path)).font(.system(size: 11, design: .monospaced)).foregroundStyle(ModaTheme.quiet).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func conclusion(_ item: Item, _ verdict: Verdict) -> some View {
        let shape = RoundedRectangle(cornerRadius: ModaRadius.card, style: .continuous)
        let title = item.isReadOnlyAdvisory
            ? tr("仅只读提醒", "Read-only advisory")
            : (item.kind == .trashItem && verdict == .keep ? Wording.subtitle(item) : verdict.title)
        return VStack(alignment: .leading, spacing: 9) {
            Label(title, systemImage: verdict.symbol).font(.system(size: 13, weight: .semibold)).foregroundStyle(verdict.color)
            unsaved(item)
            ForEach(item.reasons.filter { !Self.counted($0) }, id: \.self) { reason in
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Image(systemName: Wording.symbol(reason)).font(.system(size: 11, weight: .medium)).foregroundStyle((reason == .recentlyChanged ? .review : verdict).color).frame(width: 16).accessibilityHidden(true)
                    Text(Wording.reason(reason)).font(ModaTypography.caption).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(verdict.glow.opacity(0.13), in: shape)
        .overlay(shape.strokeBorder(verdict.color.opacity(0.26), lineWidth: 0.75))
    }

    private static func counted(_ reason: Reason) -> Bool {
        switch reason {
        case .uncommitted, .untracked, .localCommits: true
        default: false
        }
    }

    @ViewBuilder private func unsaved(_ item: Item) -> some View {
        let counts: [(Reason, Int, String)] = item.reasons.compactMap { reason in
            switch reason {
            case .uncommitted(let n): (reason, n, tr("改过没提交", "changed"))
            case .untracked(let n): (reason, n, tr("新文件", "new files"))
            case .localCommits(let n): (reason, n, tr("没推送的提交", "not pushed"))
            default: nil
            }
        }
        if !counts.isEmpty {
            HStack(spacing: 6) {
                ForEach(counts, id: \.0) { reason, count, name in
                    VStack(spacing: 3) {
                        Image(systemName: Wording.symbol(reason)).font(.system(size: 11, weight: .semibold)).foregroundStyle(Verdict.keep.color).frame(height: 14)
                        Text(count.formatted()).font(.system(size: 18, weight: .bold, design: .rounded).monospacedDigit())
                        Text(name).font(.system(size: 10.5)).foregroundStyle(ModaTheme.quiet).lineLimit(1).minimumScaleFactor(0.85)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background(ModaTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: ModaRadius.control, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: ModaRadius.control, style: .continuous).strokeBorder(ModaTheme.separator, lineWidth: 0.75))
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }

    @ViewBuilder private func space(_ item: Item) -> some View {
        let color = (item.verdict ?? .inUse).color
        let shape = RoundedRectangle(cornerRadius: ModaRadius.card, style: .continuous)
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline) {
                Text(
                    item.isReadOnlyAdvisory
                        ? tr("占用空间（含 WAL/SHM）", "Footprint (incl. WAL/SHM)")
                        : (item.kind == .largeFile ? tr("占用空间", "Size") : tr("能腾出", "Frees"))
                ).font(ModaTypography.caption).foregroundStyle(ModaTheme.quiet)
                Spacer()
                Text(Wording.size((item.kind == .largeFile || item.isReadOnlyAdvisory) ? item.size : item.freed)).font(.system(size: 18, weight: .bold, design: .rounded).monospacedDigit())
            }
            if !item.isReadOnlyAdvisory, item.size - item.freed > 10_000_000 {
                GeometryReader { space in
                    HStack(spacing: 2) {
                        Rectangle().fill(color).frame(width: max(3, space.size.width * CGFloat(item.freed) / CGFloat(max(1, item.size))))
                        Rectangle().fill(color.opacity(0.22))
                    }
                    .clipShape(Capsule())
                }
                .frame(height: 7)
                .accessibilityHidden(true)
                fact(tr("访达显示", "Finder shows"), Wording.size(item.size))
                Text(tr("差额与别处共享同一份数据，只删这一项不会腾出来。", "The difference is data shared with other folders. Removing this alone won’t free it."))
                    .font(.system(size: 11.5)).foregroundStyle(ModaTheme.quiet).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ModaTheme.surfaceElevated, in: shape)
        .overlay(shape.strokeBorder(ModaTheme.separator, lineWidth: 0.75))
    }

    @ViewBuilder private func facts(_ item: Item) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let agent = item.agent { fact(tr("来自", "From"), Wording.agent(agent)) }
            if let fileKind = item.fileKind { fact(tr("类型", "Kind"), Wording.category(fileKind)) }
            if let remote = item.repositories.first?.remote { fact(tr("仓库", "Repository"), remote.hasPrefix("github.com/") ? String(remote.dropFirst(11)) : remote) }
            if let branch = item.repositories.first?.branch { fact(tr("分支", "Branch"), branch) }
            if let date = item.modified { fact(tr("最后改动", "Last modified"), Wording.date(date)) }
            if let accessed = item.accessed { fact(tr("上次打开", "Last accessed"), Wording.date(accessed)) }
            fact(tr("文件数", "Files"), item.files.formatted())
        }
    }

    private func fact(_ name: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(name).foregroundStyle(ModaTheme.quiet)
            Spacer(minLength: 0)
            Text(value).monospacedDigit().multilineTextAlignment(.trailing).textSelection(.enabled)
        }
        .font(ModaTypography.caption)
    }

    private func isPreviewableFile(_ item: Item) -> Bool {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: item.path, isDirectory: &isDir) else { return false }
        return !isDir.boolValue
    }

    private func canRescue(_ item: Item) -> Bool {
        guard item.verdict == .keep, item.reasons.allSatisfy(\.canBeRescued) else { return false }
        return item.kind == .temporary || item.kind == .worktree || (item.kind == .folderItem && !item.repositories.isEmpty)
    }

    @ViewBuilder private func actions(_ item: Item) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if canRescue(item) {
                Button(tr("先保全，再清理…", "Save the work, then clean…")) { rescue(item) }.buttonStyle(ActionStyle(prominent: true))
                    .disabled(model.scanning)
            }
            if isPreviewableFile(item) {
                Button {
                    QuickLookCoordinator.shared.preview(item.path)
                } label: {
                    Label(tr("快速查看", "Quick Look"), systemImage: "eye")
                }
                .buttonStyle(ActionStyle(size: .small))
            }
            HStack(spacing: 8) {
                Button(tr("在访达中显示", "Show in Finder")) { reveal(item) }
                Button(tr("拷贝路径", "Copy path")) { copyPath(item) }
            }
            .buttonStyle(ActionStyle(size: .small))
        }
    }
}
