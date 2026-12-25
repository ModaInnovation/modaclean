import AppKit
import CleanCore
import ModaAppCore
import ModaDesign
import SwiftUI

/// Confirmation, execution progress, and final summary inside a single sheet.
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
            if let progress = model.progress {
                running(progress)
            } else if let report = model.report {
                finished(report)
            } else {
                switch plan {
                case .clean: clean
                case .rescue(let item): rescue(item)
                }
                Rectangle().fill(ModaTheme.separator).frame(height: 0.75)
                HStack(spacing: 10) {
                    Spacer()
                    Button(tr("取消", "Cancel")) { dismiss() }.buttonStyle(ActionStyle()).keyboardShortcut(.cancelAction)
                    confirm
                }
            }
        }
        .padding(20)
        .frame(width: 620)
        .foregroundStyle(ModaTheme.textPrimary)
        .background(ModaTheme.surfaceWindow)
        .tint(ModaTheme.accentFill)
        .interactiveDismissDisabled(model.working)
        .onDisappear { model.dismissReport() }
    }

    @ViewBuilder private var confirm: some View {
        switch plan {
        case .clean:
            let hasTrashPermanent = model.selection.contains(where: \.isPermanentTrashDelete)
            let onlyTrashPermanent = !model.selection.isEmpty && model.selection.allSatisfy(\.isPermanentTrashDelete)
            Button(
                onlyTrashPermanent
                    ? tr("永久删除 \(model.selected.count) 项", "Permanently Delete \(model.selected.count)")
                    : tr("清理 \(model.selected.count) 项", "Clean \(model.selected.count) items")
            ) { Task { await model.clean() } }
                .buttonStyle(ActionStyle(prominent: true, destructive: hasTrashPermanent))
                .disabled(model.selected.count == 0)
        case .rescue(let item):
            Button(tr("保全并清理", "Save and clean")) { Task { await model.rescue(item) } }.buttonStyle(ActionStyle(prominent: true))
        }
    }

    // MARK: - Progress

    @ViewBuilder private func running(_ progress: Progress) -> some View {
        if case .rescue(let item) = plan {
            Text(tr("正在保全「\(Wording.title(item))」", "Saving “\(Wording.title(item))”")).font(.system(size: 17, weight: .semibold))
            ModaSettingsCard(paddingHorizontal: 12, paddingVertical: 4) {
                step(.packing, "archivebox", tr("打包未保存的内容", "Pack the unsaved work"), progress.stage)
                ModaSettingsDivider()
                step(.verifying, "checkmark.shield", tr("试着恢复一次", "Try restoring it"), progress.stage)
                ModaSettingsDivider()
                step(.moving, "trash", tr("原文件夹移到废纸篓", "Move the folder to the Trash"), progress.stage)
            }
            Text(tr("核对通过之前，原文件夹不会动。", "The original stays put until the backup is proven good.")).font(ModaTypography.caption).foregroundStyle(ModaTheme.quiet)
        } else {
            Text(progress.erasing ? tr("正在释放空间", "Freeing up space") : tr("正在清理", "Cleaning")).font(.system(size: 17, weight: .semibold))
            ProgressView(value: Double(progress.finished), total: Double(max(1, progress.total))).tint(ModaTheme.accentFill)
            HStack {
                Text(progress.erasing ? tr("文件夹都已移走，可以继续做别的。", "Everything is out of the way. You can carry on.") : progress.current).lineLimit(1).truncationMode(.middle)
                Spacer()
                Text("\(progress.finished) / \(progress.total)").monospacedDigit()
            }
            .font(ModaTypography.caption)
            .foregroundStyle(ModaTheme.quiet)
            HStack {
                Spacer()
                Button(tr("停止", "Stop")) { model.stop() }.buttonStyle(ActionStyle()).disabled(progress.erasing).keyboardShortcut(.cancelAction)
            }
        }
    }

    private func step(_ stage: RescueStage, _ symbol: String, _ title: String, _ current: RescueStage?) -> some View {
        let state = (current?.rawValue ?? -1) - stage.rawValue
        return HStack(spacing: 10) {
            SymbolTile(symbol: state > 0 ? "checkmark" : symbol, verdict: state > 0 ? .safe : .keep, size: 26).opacity(state < 0 ? 0.45 : 1)
            Text(title).font(.system(size: 13, weight: state == 0 ? .semibold : .medium)).foregroundStyle(state < 0 ? ModaTheme.quiet : ModaTheme.ink)
            Spacer()
            if state == 0 { ProgressView().controlSize(.small) }
        }
        .frame(minHeight: 34)
        .accessibilityElement(children: .combine)
        .accessibilityValue(state > 0 ? tr("已完成", "Done") : state == 0 ? tr("进行中", "In progress") : tr("等待", "Waiting"))
    }

    // MARK: - Finished

    @ViewBuilder private func finished(_ report: Report) -> some View {
        if let record = report.rescued {
            SymbolTile(symbol: "checkmark.shield", verdict: .safe, size: 44)
            VStack(alignment: .leading, spacing: 4) {
                Text(tr("已经保全", "Saved")).font(.system(size: 17, weight: .semibold))
                Text(tr("备份核对无误，原文件夹在废纸篓里。随时可以从清理记录放回原处，清空废纸篓后也行。", "The backup checks out, and the original is in the Trash. You can put it back from History at any time, even after the Trash is emptied."))
                    .font(ModaTypography.body).foregroundStyle(ModaTheme.quiet).fixedSize(horizontal: false, vertical: true)
            }
            Text(tr("清空废纸篓后腾出 \(Wording.size(record.freed))，已扣除备份。", "Emptying the Trash frees \(Wording.size(record.freed)), not counting the backup.")).font(ModaTypography.caption).foregroundStyle(ModaTheme.quiet)
        } else if report.done.isEmpty {
            SymbolTile(symbol: "hand.raised", verdict: .review, size: 44)
            Text(tr("什么都没有动", "Nothing was changed")).font(.system(size: 17, weight: .semibold))
        } else {
            VStack(alignment: .leading, spacing: 4) {
                Text(tr("已腾出", "Freed")).font(.system(size: 13, weight: .medium)).foregroundStyle(ModaTheme.quiet)
                Text(Wording.size(report.erased)).font(.system(size: 32, weight: .bold, design: .rounded).monospacedDigit()).foregroundStyle(Verdict.safe.color)
                Text(tr("清理了 \(report.done.count) 项。可用空间从 \(Wording.size(report.before.free)) 变成 \(Wording.size(report.after.free))。", "Cleaned \(report.done.count) items. Free space went from \(Wording.size(report.before.free)) to \(Wording.size(report.after.free))."))
                    .font(ModaTypography.body).foregroundStyle(ModaTheme.quiet)
            }
            if report.trashed > 0 {
                ModaInlineBanner(
                    message: tr("还有 \(Wording.size(report.trashed)) 在废纸篓里，清空后才会腾出。", "\(Wording.size(report.trashed)) more is in the Trash and is freed once you empty it."),
                    actionTitle: tr("打开废纸篓", "Open Trash"),
                    onAction: openTrash
                )
            }
            if report.deletedFromTrash > 0 {
                Text(tr("其中 \(Wording.size(report.deletedFromTrash)) 已从废纸篓永久删除。", "\(Wording.size(report.deletedFromTrash)) was permanently deleted from Trash."))
                    .font(ModaTypography.caption)
                    .foregroundStyle(ModaTheme.quiet)
            }
        }
        if !report.skipped.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text(tr("跳过了 \(report.skipped.count) 项", "Skipped \(report.skipped.count)")).font(.system(size: 13, weight: .semibold))
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(report.skipped, id: \.item.path) { skipped in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(Wording.title(skipped.item)).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                Text(skipped.why).foregroundStyle(ModaTheme.quiet).multilineTextAlignment(.trailing)
                            }
                            .font(ModaTypography.caption)
                        }
                    }
                }
                .frame(maxHeight: 150)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        Rectangle().fill(ModaTheme.separator).frame(height: 0.75)
        HStack {
            Spacer()
            Button(tr("完成", "Done")) { dismiss() }.buttonStyle(ActionStyle(prominent: true)).keyboardShortcut(.defaultAction)
        }
    }

    // MARK: - Confirm

    @ViewBuilder private var clean: some View {
        let chosen = model.selection
        let trashPermanent = chosen.filter(\.isPermanentTrashDelete)
        let normalChosen = chosen.filter { !$0.isPermanentTrashDelete }
        let review = normalChosen.filter { $0.verdict == .review }.count

        VStack(alignment: .leading, spacing: 4) {
            Text(tr("将腾出", "This frees")).font(.system(size: 13, weight: .medium)).foregroundStyle(ModaTheme.quiet)
            Text(Wording.size(model.selected.freed)).font(.system(size: 32, weight: .bold, design: .rounded).monospacedDigit()).foregroundStyle(trashPermanent.isEmpty ? Verdict.safe.color : ModaTheme.danger)
            Text(tr("动手前每一项都会再检查一遍，有变化的自动跳过。", "Each item is checked again right before it goes. Anything that changed is skipped.")).font(ModaTypography.body).foregroundStyle(ModaTheme.quiet)
        }
        if model.disk.total > 0 && !model.isCleaningExternalVolume { DiskBar(disk: model.disk, found: max(model.found, model.selected.freed), freeing: model.selected.freed) }

        if !trashPermanent.isEmpty {
            ModaInlineBanner(
                tone: .error,
                message: tr("所选废纸篓项目共 \(trashPermanent.count) 项（\(Wording.size(trashPermanent.reduce(0) { $0 + $1.freed }))），确认后将直接删除，无法从清理记录恢复。", "\(trashPermanent.count) Trash item\(trashPermanent.count == 1 ? "" : "s") (\(Wording.size(trashPermanent.reduce(0) { $0 + $1.freed }))) will be deleted permanently and cannot be restored from History."),
                title: tr("从废纸篓永久删除（无法撤销）", "Permanently delete from Trash (cannot be undone)")
            )
        }

        let kinds = Kind.allCases.filter { kind in chosen.contains { $0.kind == kind } }
        if !kinds.isEmpty {
            ModaSettingsCard(paddingHorizontal: 12, paddingVertical: 4) {
                ForEach(Array(kinds.enumerated()), id: \.element) { index, kind in
                    if index > 0 { ModaSettingsDivider() }
                    let list = chosen.filter { $0.kind == kind }
                    let note: String = {
                        if kind == .trashItem {
                            return tr("从废纸篓永久删除（无法撤销）", "Permanently delete from Trash (cannot be undone)")
                        }
                        if list.allSatisfy(model.willEraseDirectly) {
                            return tr("直接删除，可重新生成", "Deleted. Can be rebuilt")
                        }
                        if list.contains(where: model.willEraseDirectly) {
                            return tr("部分直接删除，部分移到废纸篓", "Some deleted, some moved to Trash")
                        }
                        return tr("移到废纸篓，可恢复", "Moved to the Trash")
                    }()
                    line(Wording.symbol(kind), Wording.kind(kind), tr("\(list.count) 项", "\(list.count)"), note, danger: kind == .trashItem)
                }
            }
        }
        if normalChosen.contains(where: { !model.willEraseDirectly($0) }) {
            Text(tr("移到废纸篓的部分，清空废纸篓后才会腾出空间。", "Space from items moved to the Trash is freed once you empty it.")).font(ModaTypography.caption).foregroundStyle(ModaTheme.quiet)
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
        ModaSettingsCard(paddingHorizontal: 12, paddingVertical: 4) {
            line("archivebox", tr("打包未保存的内容", "Pack the unsaved work"), nil, tr("包括改动、新文件和没推送的提交", "Changes, new files, and commits not pushed"))
            ModaSettingsDivider()
            line("checkmark.shield", tr("试着恢复一次", "Try restoring it"), nil, tr("确认备份能用，不行就停下", "If the backup doesn’t work, stop here"))
            ModaSettingsDivider()
            line("trash", tr("原文件夹移到废纸篓", "Move the folder to the Trash"), nil, tr("腾出 \(Wording.size(item.freed))", "Frees \(Wording.size(item.freed))"))
        }
    }

    private func line(_ symbol: String, _ title: String, _ count: String?, _ note: String, danger: Bool = false) -> some View {
        let color: Color = danger ? ModaTheme.danger : ({
            if case .rescue = plan { return Verdict.keep.color }
            return Verdict.safe.color
        })()
        return HStack(spacing: 10) {
            SymbolTile(symbol: symbol, color: color, size: 26)
            Text(title).font(.system(size: 13, weight: .medium))
            if let count { Text(count).font(ModaTypography.caption).foregroundStyle(ModaTheme.quiet).monospacedDigit() }
            Spacer()
            Text(note).font(ModaTypography.caption).foregroundStyle(danger ? ModaTheme.danger : ModaTheme.quiet)
        }
        .frame(minHeight: 34)
        .accessibilityElement(children: .combine)
    }
}

@MainActor func openTrash() { NSWorkspace.shared.open(URL(fileURLWithPath: NSHomeDirectory() + "/.Trash")) }
