import CleanCore
import ModaAppCore
import ModaDesign
import SwiftUI

struct DetailView: View {
    let model: CleanModel
    let rescue: (Item) -> Void

    var body: some View {
        if let item = model.focusedItem {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    heading(item)
                    if let verdict = item.verdict { conclusion(item, verdict) }
                    space(item)
                    facts(item)
                    actions(item)
                }
                .padding(.horizontal, 16)
                .padding(.top, 36)
                .padding(.bottom, 16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            VStack(spacing: 6) {
                Text(tr("选一项查看依据", "Pick an item to see why")).font(ModaTypography.body)
                Text(tr("↑ ↓ 移动，空格选中，回车在访达中显示", "↑ ↓ to move, Space to select, Return to show in Finder")).font(.system(size: 11)).multilineTextAlignment(.center)
            }
            .foregroundStyle(ModaTheme.quiet)
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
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
        return VStack(alignment: .leading, spacing: 9) {
            Label(verdict.title, systemImage: verdict.symbol).font(.system(size: 13, weight: .semibold)).foregroundStyle(verdict.color)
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

    /// 会丢什么，直接给数字。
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
                        Image(systemName: Wording.symbol(reason)).font(.system(size: 11, weight: .semibold)).foregroundStyle(Verdict.keep.color)
                        Text(count.formatted()).font(.system(size: 18, weight: .bold, design: .rounded).monospacedDigit())
                        Text(name).font(.system(size: 10.5)).foregroundStyle(ModaTheme.quiet).lineLimit(1).minimumScaleFactor(0.85)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background(ModaTheme.card, in: RoundedRectangle(cornerRadius: ModaRadius.control, style: .continuous))
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }

    @ViewBuilder private func space(_ item: Item) -> some View {
        let color = (item.verdict ?? .inUse).color
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline) {
                Text(tr("能腾出", "Frees")).font(ModaTypography.caption).foregroundStyle(ModaTheme.quiet)
                Spacer()
                Text(Wording.size(item.freed)).font(.system(size: 18, weight: .bold, design: .rounded).monospacedDigit())
            }
            if item.size - item.freed > 10_000_000 {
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
        .background(ModaTheme.well, in: RoundedRectangle(cornerRadius: ModaRadius.row, style: .continuous))
    }

    @ViewBuilder private func facts(_ item: Item) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let agent = item.agent { fact(tr("来自", "From"), Wording.agent(agent)) }
            if let remote = item.repositories.first?.remote { fact(tr("仓库", "Repository"), remote) }
            if let branch = item.repositories.first?.branch { fact(tr("分支", "Branch"), branch) }
            if let date = item.modified { fact(tr("最后改动", "Last changed"), Wording.ago(date)) }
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

    @ViewBuilder private func actions(_ item: Item) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if item.verdict == .keep {
                Button(tr("先保全，再清理…", "Save the work, then clean…")) { rescue(item) }.buttonStyle(ActionStyle(prominent: true))
            }
            HStack(spacing: 8) {
                Button(tr("在访达中显示", "Show in Finder")) { reveal(item) }
                Button(tr("拷贝路径", "Copy path")) { copyPath(item) }
            }
            .buttonStyle(ActionStyle(size: .small))
        }
    }
}

/// 动手之前的最后一眼。原型阶段只展示会发生什么，不执行。
struct PlanSheet: View {
    enum Plan: Identifiable {
        case clean
        case rescue(Item)

        var id: String {
            switch self {
            case .clean: "clean"
            case .rescue(let item): item.path
            }
        }
    }

    let plan: Plan
    let model: CleanModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            switch plan {
            case .clean: clean
            case .rescue(let item): rescue(item)
            }
            ModaInlineBanner(message: tr("这是界面原型，只扫描和预览，不会改动任何文件。", "This is a preview build. It only scans and never changes your files."))
            HStack {
                Spacer()
                Button(tr("关闭", "Close")) { dismiss() }.buttonStyle(ActionStyle()).keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 620)
        .foregroundStyle(ModaTheme.ink)
        .background(ModaTheme.canvas)
    }

    @ViewBuilder private var clean: some View {
        let chosen = model.selection
        let review = chosen.filter { $0.verdict == .review }.count
        VStack(alignment: .leading, spacing: 4) {
            Text(tr("将腾出", "This frees")).font(.system(size: 13, weight: .medium)).foregroundStyle(ModaTheme.quiet)
            Text(Wording.size(model.selected.freed)).font(.system(size: 32, weight: .bold, design: .rounded).monospacedDigit()).foregroundStyle(Verdict.safe.color)
            Text(tr("动手前每一项都会再检查一遍，有变化的自动跳过。", "Each item is checked again right before it goes. Anything that changed is skipped.")).font(ModaTypography.body).foregroundStyle(ModaTheme.quiet)
        }
        if model.disk.total > 0 { DiskBar(disk: model.disk, found: model.found, freeing: model.selected.freed) }
        VStack(spacing: 2) {
            ForEach(Kind.allCases.filter { kind in chosen.contains { $0.kind == kind } }, id: \.self) { kind in
                let list = chosen.filter { $0.kind == kind }
                line(Wording.symbol(kind), Wording.kind(kind), tr("\(list.count) 项", "\(list.count)"),
                     kind == .artifact || kind == .cache ? tr("直接删除，可重新生成", "Deleted. Can be rebuilt") : tr("移到废纸篓，可恢复", "Moved to the Trash"))
            }
        }
        if chosen.contains(where: { $0.kind != .artifact && $0.kind != .cache }) {
            Text(tr("移到废纸篓的部分，清空废纸篓后才会腾出空间。", "Space from items in the Trash is freed once you empty it.")).font(ModaTypography.caption).foregroundStyle(ModaTheme.quiet)
        }
        if review > 0 {
            Text(tr("其中 \(review) 项是你手动勾选的，请确认不再需要。", "You picked \(review) of these by hand. Make sure you don’t need them.")).font(ModaTypography.caption).foregroundStyle(ModaTheme.warning)
        }
    }

    @ViewBuilder private func rescue(_ item: Item) -> some View {
        SymbolTile(symbol: "checkmark.shield", verdict: .keep, size: 44)
        VStack(alignment: .leading, spacing: 4) {
            Text(tr("保全「\(Wording.title(item))」", "Save “\(Wording.title(item))”")).font(.system(size: 17, weight: .semibold))
            Text(item.reasons.filter { $0 != .recentlyChanged }.map(Wording.reason).joined(separator: tr("，", ", "))).font(ModaTypography.body).foregroundStyle(ModaTheme.quiet).fixedSize(horizontal: false, vertical: true)
        }
        VStack(spacing: 0) {
            line("archivebox", tr("打包未保存的内容", "Pack the unsaved work"), nil, tr("包括改动、新文件和没推送的提交", "Changes, new files, and commits not pushed"))
            line("checkmark.shield", tr("试着恢复一次", "Try restoring it"), nil, tr("确认备份能用，不行就停下", "If the backup doesn’t work, stop here"))
            line("trash", tr("原文件夹移到废纸篓", "Move the folder to the Trash"), nil, tr("腾出 \(Wording.size(item.freed))", "Frees \(Wording.size(item.freed))"))
        }
    }

    private func line(_ symbol: String, _ title: String, _ count: String?, _ note: String) -> some View {
        let verdict: Verdict = if case .rescue = plan { .keep } else { .safe }
        return HStack(spacing: 10) {
            SymbolTile(symbol: symbol, verdict: verdict, size: 26)
            Text(title).font(.system(size: 13, weight: .medium))
            if let count { Text(count).font(ModaTypography.caption).foregroundStyle(ModaTheme.quiet).monospacedDigit() }
            Spacer()
            Text(note).font(ModaTypography.caption).foregroundStyle(ModaTheme.quiet)
        }
        .frame(minHeight: 34)
        .accessibilityElement(children: .combine)
    }
}
