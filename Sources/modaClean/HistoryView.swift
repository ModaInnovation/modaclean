import AppKit
import CleanCore
import ModaAppCore
import ModaDesign
import SwiftUI

/// Unified history across Dev & AI, Mac System Junk, Large & Old Files, and Custom Folders.
struct HistoryView: View {
    let model: CleanModel
    @State private var restoring: UUID?
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                Text(tr("清理记录", "History"))
                    .font(ModaTypography.pageTitle)
                    .frame(height: ModaSettingsLayout.headingHeight)
                    .accessibilityAddTraits(.isHeader)
                Text(tr("移到废纸篓和保全过的，都可以从这里放回原处。", "Anything moved to the Trash or saved can be put back from here."))
                    .font(ModaTypography.caption)
                    .foregroundStyle(ModaTheme.textSecondary)
                    .padding(.top, -6)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, ModaSettingsLayout.titleBarHeight)
            .padding(.bottom, 12)
            ScrollView {
                VStack(alignment: .leading, spacing: ModaSpacing.md) {
                    if let problem {
                        ModaInlineBanner(tone: .warning, message: problem, actionTitle: tr("打开废纸篓", "Open Trash"), onAction: openTrash, onDismiss: { self.problem = nil })
                    }
                    if model.history.isEmpty {
                        ModaSettingsCard {
                            ModaEmptyState(symbol: "clock.arrow.circlepath", title: tr("还没有清理过", "Nothing cleaned yet"))
                                .frame(maxWidth: .infinity)
                        }
                    } else {
                        let records = Array(model.history.reversed())
                        ModaSettingsCard {
                            LazyVStack(spacing: 0) {
                                ForEach(Array(records.enumerated()), id: \.element.id) { index, record in
                                    if index > 0 { ModaSettingsDivider() }
                                    row(record)
                                }
                            }
                        }
                    }
                }
                .padding(.bottom, 20)
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollIndicators(.automatic)
        }
        .padding(.horizontal, ModaSettingsLayout.contentInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func row(_ record: CleanRecord) -> some View {
        HStack(spacing: 10) {
            SymbolTile(
                symbol: record.archive != nil ? "checkmark.shield" : Wording.symbol(record.kind),
                color: record.method == .deletedFromTrash ? ModaTheme.danger : ModaTheme.accentText,
                size: 28
            )
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(Wording.title(record)).font(.system(size: 13, weight: .medium)).lineLimit(1).truncationMode(.middle)
                    if let source = record.source {
                        Text(Wording.source(source))
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(ModaTheme.textSecondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(ModaTheme.surfaceWell, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    }
                }
                Text(Wording.path(record.path)).font(.system(size: 11.5)).foregroundStyle(ModaTheme.quiet).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 1) {
                Text(Wording.size(record.freed)).font(.system(size: 12.5, weight: .medium).monospacedDigit())
                Text("\(state(record)) · \(Wording.ago(record.date))").font(.system(size: 11)).foregroundStyle(ModaTheme.quiet)
            }
            HStack(spacing: 6) {
                if let archive = record.archive, !record.restored {
                    IconAction(title: tr("在访达中显示备份", "Show backup in Finder"), symbol: "archivebox") {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: archive)])
                    }
                }
                if record.method == .trashed, !record.restored {
                    Button(tr("放回原处", "Put back")) { putBack(record) }
                        .buttonStyle(ActionStyle(size: .small))
                        .disabled(restoring != nil || model.working)
                }
            }
            .frame(width: 122, alignment: .trailing)
        }
        .frame(minHeight: 50)
        .accessibilityElement(children: .contain)
    }

    private func state(_ record: CleanRecord) -> String {
        if record.restored { return tr("已放回", "Put back") }
        if record.archive != nil { return tr("已保全", "Saved") }
        switch record.method {
        case .erased: return tr("已删除", "Deleted")
        case .deletedFromTrash: return tr("已永久删除", "Deleted from Trash")
        case .trashed: return tr("在废纸篓", "In Trash")
        }
    }

    private func putBack(_ record: CleanRecord) {
        restoring = record.id
        Task {
            problem = await model.restore(record)
            restoring = nil
            if problem == nil { ModaHUD.shared.show(symbol: "checkmark.circle", message: tr("已放回原处", "Put back"), tone: .success) }
        }
    }
}
