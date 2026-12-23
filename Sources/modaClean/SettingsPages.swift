import AppKit
import ModaAppCore
import ModaDesign
import ModaDiagnostics
import ModaUpdate
import SwiftUI

/// 设置和更新放在主窗口里，不另开窗口。
struct SettingsPage<Content: View>: View {
    let title: String
    let symbol: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                SymbolTile(symbol: symbol, color: ModaTheme.accentText, size: 42)
                Text(title).font(ModaTypography.pageTitle).accessibilityAddTraits(.isHeader)
            }
            .padding(.horizontal, 18)
            .padding(.top, 34)
            .padding(.bottom, 14)
            ScrollView {
                VStack(alignment: .leading, spacing: 18) { content }
                    .padding(.horizontal, 18)
                    .padding(.bottom, 24)
                    .frame(maxWidth: 720, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(alignment: .top) { PageWash(color: ModaTheme.accent) }
    }
}

struct GeneralPage: View {
    let model: CleanModel

    var body: some View {
        SettingsPage(title: tr("通用"), symbol: "gearshape") {
            ModaSettingsSection(tr("界面")) {
                ModaAppearanceRow()
                ModaSettingsDivider()
                ModaLanguageRow()
            }
            ModaSettingsSection(tr("扫描", "Scanning")) {
                ModaSettingRow(tr("检查桌面、文稿和下载", "Include Desktop, Documents, and Downloads"),
                               detail: tr("第一次打开时，系统会请你授权。", "macOS asks for permission the first time.")) {
                    Toggle("", isOn: Binding(get: { model.includesProtected }, set: { model.rescan(includingProtected: $0) }))
                        .labelsHidden()
                        .toggleStyle(ModaSwitchStyle())
                        .disabled(model.scanning || model.working)
                        .accessibilityLabel(tr("检查桌面、文稿和下载", "Include Desktop, Documents, and Downloads"))
                }
            }
            ModaSettingsSection(tr("备份", "Backups")) {
                let backups = model.backups
                ModaSettingRow(backups.count == 0 ? tr("还没有备份", "No backups yet") : tr("\(backups.count) 份备份，共 \(Wording.size(backups.freed))", "\(backups.count) backup\(backups.count == 1 ? "" : "s"), \(Wording.size(backups.freed))"),
                               detail: tr("保全时留下的，用来放回原处。确定不再需要，可以在访达里删除。", "Kept when you save unsaved work, so it can be put back. Delete them in Finder once you’re sure.")) {
                    Button(tr("在访达中显示", "Show in Finder")) { NSWorkspace.shared.open(model.backupFolder) }
                        .buttonStyle(ActionStyle(size: .small))
                        .disabled(backups.count == 0)
                }
            }
            ModaDiagnosticsSection(config: AppController.feedback, center: .shared, extraSectionsProvider: { [] })
        }
    }
}

struct UpdatesPage: View {
    var body: some View {
        SettingsPage(title: tr("更新"), symbol: "arrow.triangle.2.circlepath") {
            ModaUpdateView(
                productSuffix: "Clean",
                appIcon: NSApplication.shared.applicationIconImage,
                repositoryURL: URL(string: "https://github.com/ModaInnovation/modaclean")!,
                releasesURL: URL(string: "https://github.com/ModaInnovation/modaclean/releases")!
            )
        }
    }
}
