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
        VStack(alignment: .leading, spacing: 4) {
            Label(Wording.kind(item.kind), systemImage: Wording.symbol(item.kind)).font(.system(size: 11.5)).foregroundStyle(ModaTheme.quiet)
            Text(Wording.title(item)).font(.system(size: 15, weight: .semibold)).fixedSize(horizontal: false, vertical: true)
            Text(Wording.path(item.path)).font(.system(size: 11, design: .monospaced)).foregroundStyle(ModaTheme.quiet).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func conclusion(_ item: Item, _ verdict: Verdict) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Label(verdict.title, systemImage: verdict.symbol).font(.system(size: 13, weight: .semibold)).foregroundStyle(verdict.color)
            ForEach(item.reasons, id: \.self) { reason in
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Circle().fill(ModaTheme.textTertiary).frame(width: 4, height: 4).offset(y: -3).accessibilityHidden(true)
                    Text(Wording.reason(reason)).font(ModaTypography.caption).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    @ViewBuilder private func space(_ item: Item) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            fact(tr("能腾出", "Frees"), Wording.size(item.freed))
            if item.size - item.freed > 10_000_000 {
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
        .frame(width: 440)
        .foregroundStyle(ModaTheme.ink)
        .background(ModaTheme.canvas)
    }

    @ViewBuilder private var clean: some View {
        let chosen = model.selection
        let review = chosen.filter { $0.verdict == .review }.count
        VStack(alignment: .leading, spacing: 4) {
            Text(tr("将腾出 \(Wording.size(model.selected.freed))", "This frees \(Wording.size(model.selected.freed))")).font(.system(size: 17, weight: .semibold))
            Text(tr("动手前每一项都会再检查一遍，有变化的自动跳过。", "Each item is checked again right before it goes. Anything that changed is skipped.")).font(ModaTypography.body).foregroundStyle(ModaTheme.quiet)
        }
        VStack(spacing: 0) {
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
        HStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 13)).foregroundStyle(ModaTheme.quiet).frame(width: 20).accessibilityHidden(true)
            Text(title).font(.system(size: 13, weight: .medium))
            if let count { Text(count).font(ModaTypography.caption).foregroundStyle(ModaTheme.quiet).monospacedDigit() }
            Spacer()
            Text(note).font(ModaTypography.caption).foregroundStyle(ModaTheme.quiet)
        }
        .frame(minHeight: 34)
        .accessibilityElement(children: .combine)
    }
}
