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
        case uninstall(InstalledApp)

        var id: String {
            switch self {
            case .clean: "clean"
            case .rescue(let item): item.path
            case .uninstall(let app): app.path
            }
        }
    }

    let plan: Plan
    let model: CleanModel
    /// Library items leaving with the app. Anything matched by name alone starts unpicked.
    @State private var picked: Set<String>
    @Environment(\.dismiss) private var dismiss

    init(plan: Plan, model: CleanModel) {
        self.plan = plan
        self.model = model
        guard case .uninstall(let app) = plan else {
            _picked = State(initialValue: [])
            return
        }
        _picked = State(initialValue: Set(app.uninstallItems.dropFirst().map(\.path)).subtracting(app.guessed))
    }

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
                case .uninstall(let app): uninstall(app)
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
                .disabled(model.selected.count == 0 || (hasTrashPermanent && model.macScanning))
        case .rescue(let item):
            Button(tr("保全并清理", "Save and clean")) { Task { await model.rescue(item) } }.buttonStyle(ActionStyle(prominent: true))
        case .uninstall(let app):
            Button(tr("移到废纸篓", "Move to Trash")) { Task { await model.uninstall(app, picked: picked) } }
                .buttonStyle(ActionStyle(prominent: true, destructive: true))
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
            Text(progress.erasing ? tr("正在释放空间", "Freeing up space") : isUninstall ? tr("正在卸载", "Uninstalling") : tr("正在清理", "Cleaning")).font(.system(size: 17, weight: .semibold))
            ProgressView(value: Double(progress.finished), total: Double(max(1, progress.total))).tint(ModaTheme.accentFill)
            HStack {
                Text(progress.erasing ? tr("正在整理清理结果。", "Finishing cleanup.") : progress.current).lineLimit(1).truncationMode(.middle)
                Spacer()
                Text("\(progress.finished) / \(progress.total)").monospacedDigit()
            }
            .font(ModaTypography.caption)
            .foregroundStyle(ModaTheme.quiet)
            HStack {
                Spacer()
                if progress.stopping {
                    Text(tr("正在停止，当前项目处理完后将停止清理。", "Stopping after the current item."))
                        .font(ModaTypography.caption)
                }
                Button(tr("停止", "Stop")) { model.stop() }.buttonStyle(ActionStyle()).disabled(progress.erasing || progress.stopping).keyboardShortcut(.cancelAction)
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
            if report.partial.isEmpty {
                Text(tr("什么都没有动", "Nothing was changed")).font(.system(size: 17, weight: .semibold))
            }
        } else if case .uninstall(let app) = plan {
            SymbolTile(symbol: "trash", verdict: .safe, size: 44)
            VStack(alignment: .leading, spacing: 4) {
                Text(tr("「\(app.name)」已移到废纸篓", "“\(app.name)” is in the Trash")).font(.system(size: 17, weight: .semibold))
                Text(tr("共 \(Wording.size(report.trashed))，清空废纸篓后腾出。清空之前可以在「清理记录」里一起放回。", "Emptying the Trash frees \(Wording.size(report.trashed)). Until then, you can put everything back from History."))
                    .font(ModaTypography.body).foregroundStyle(ModaTheme.quiet).fixedSize(horizontal: false, vertical: true)
            }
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
        if !report.partial.isEmpty {
            Text(tr("废纸篓清理未完成", "Trash cleanup incomplete")).font(.system(size: 17, weight: .semibold))
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(report.partial) { record in
                        if let progress = record.trashProgress {
                            Text(Wording.title(record)).lineLimit(1).truncationMode(.middle)
                            Text(Wording.trashProgress(progress)).foregroundStyle(ModaTheme.danger)
                            if progress.locationUnknown {
                                Text(tr("无法确认剩余内容的位置，请核对废纸篓。", "Couldn’t locate the remaining contents. Check Trash."))
                            } else if record.trashPath == nil {
                                Text(tr("剩余内容已放回废纸篓。", "The remaining contents are back in Trash."))
                            } else {
                                Text(tr("剩余内容保存在暂存目录，可在「清理记录」中查看。", "The remaining contents are in temporary storage. Locate them in History."))
                            }
                        }
                    }
                }
                .font(ModaTypography.body)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 150)
            .fixedSize(horizontal: false, vertical: true)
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

    private var isUninstall: Bool { if case .uninstall = plan { true } else { false } }

    @ViewBuilder private func uninstall(_ app: InstalledApp) -> some View {
        let related = Array(app.uninstallItems.dropFirst())
        let total = app.body.size + related.filter { picked.contains($0.path) }.reduce(0) { $0 + $1.size }
        HStack(spacing: 12) {
            AppIcon(path: app.path, size: 44)
            VStack(alignment: .leading, spacing: 3) {
                Text(tr("卸载「\(app.name)」", "Uninstall “\(app.name)”")).font(.system(size: 17, weight: .semibold))
                Text(tr("应用和勾选的文件会移到废纸篓，共 \(Wording.size(total))。清空之前都能放回。", "The app and everything checked move to the Trash, \(Wording.size(total)) in all. You can put them back until you empty it."))
                    .font(ModaTypography.body).foregroundStyle(ModaTheme.quiet).fixedSize(horizontal: false, vertical: true)
            }
        }
        if !related.isEmpty {
            ModaSettingsCard(paddingHorizontal: 12, paddingVertical: 4) {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(Array(related.enumerated()), id: \.element.path) { index, item in
                            if index > 0 { ModaSettingsDivider() }
                            uninstallRow(item, guessed: app.guessed.contains(item.path))
                        }
                    }
                }
                .frame(maxHeight: 232)
                .fixedSize(horizontal: false, vertical: true)
                .scrollBounceBehavior(.basedOnSize)
            }
        }
        let missing = app.data.filter { $0.reasons == [.notCounted] }.count
        VStack(alignment: .leading, spacing: 6) {
            Text(tr("这些文件里可能有设置、登录状态和聊天记录。想以后重装接着用，就取消勾选。", "These can hold settings, sign-ins, and messages. Uncheck anything you’d want if you install the app again."))
            if missing > 0 { Text(tr("另有 \(missing) 个位置没有读取权限，会留在原处。打开「完全磁盘访问权限」并重新扫描后可以一起移走。", "\(missing) more location\(missing == 1 ? "" : "s") can’t be read and will stay. Turn on Full Disk Access and scan again to include \(missing == 1 ? "it" : "them").")) }
            if !app.shared.isEmpty { Text(tr("与其他应用共用的文件会保留。", "Files shared with another app stay.")) }
            if !app.systemParts.isEmpty { Text(tr("它还装了 \(app.systemParts.count) 个系统级组件，这里不会移除。应用自带卸载程序时，建议优先用它。", "It also installed \(app.systemParts.count) system-wide component\(app.systemParts.count == 1 ? "" : "s"), which will stay. If the app has its own uninstaller, use that instead.")).foregroundStyle(ModaTheme.warning) }
        }
        .font(ModaTypography.caption)
        .foregroundStyle(ModaTheme.quiet)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func uninstallRow(_ item: Item, guessed: Bool) -> some View {
        let on = picked.contains(item.path)
        return HStack(spacing: 10) {
            CheckMark(state: on ? .on : .off, label: Wording.place(item.path)) {
                if on { picked.remove(item.path) } else { picked.insert(item.path) }
            }
            Text(Wording.place(item.path)).lineLimit(1).truncationMode(.middle).help(Wording.path(item.path))
            if guessed { Text(tr("只是名称相同，请确认", "Same name only. Please check")).foregroundStyle(ModaTheme.warning).fixedSize() }
            Spacer(minLength: 8)
            Text(Wording.size(item.size)).monospacedDigit().foregroundStyle(ModaTheme.quiet).fixedSize()
        }
        .font(.system(size: 12.5))
        .frame(minHeight: 30)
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
