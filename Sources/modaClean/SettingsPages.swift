import AppKit
import ModaAppCore
import ModaDesign
import ModaDiagnostics
import ModaUpdate
import SwiftUI

/// Settings and updates live inside the main window rather than opening a second window.
struct SettingsPage<Content: View>: View {
    let title: String
    var subtitle: String?
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                Text(title)
                    .font(ModaTypography.pageTitle)
                    .frame(height: ModaSettingsLayout.headingHeight)
                    .accessibilityAddTraits(.isHeader)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(ModaTypography.caption)
                        .foregroundStyle(ModaTheme.textSecondary)
                        .padding(.top, -6)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, ModaSettingsLayout.titleBarHeight)
            .padding(.bottom, 10)
            ScrollView {
                VStack(alignment: .leading, spacing: ModaSpacing.lg) { content }
                    .frame(maxWidth: 860, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.bottom, 20)
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollIndicators(.automatic)
        }
        .padding(.horizontal, ModaSettingsLayout.contentInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

struct GeneralPage: View {
    let model: CleanModel

    var body: some View {
        SettingsPage(title: tr("通用", "General")) {
            ModaSettingsSection(tr("外观与语言", "Appearance & Language")) {
                ModaAppearanceRow()
                ModaSettingsDivider()
                ModaLanguageRow()
            }
            ModaSettingsSection(tr("扫描", "Scanning")) {
                ModaSettingRow(
                    tr("启动时自动扫描", "Scan automatically on launch"),
                    detail: tr("打开应用时自动扫描当前模式（若上次结果已超过 10 分钟）", "Automatically scan the active mode when opening the app if the last scan is older than 10 minutes.")
                ) {
                    Toggle(
                        "",
                        isOn: Binding(
                            get: { model.autoScanOnLaunch },
                            set: { model.setAutoScanOnLaunch($0) }
                        )
                    )
                    .labelsHidden()
                    .toggleStyle(ModaSwitchStyle())
                    .accessibilityLabel(tr("启动时自动扫描", "Scan automatically on launch"))
                }
                ModaSettingsDivider()
                ModaSettingRow(
                    tr("检查桌面、文稿和下载", "Include Desktop, Documents, and Downloads"),
                    detail: tr("第一次打开时，系统会请你授权。开启后在扫描时同时检查这些目录及旧安装包。", "macOS asks for permission the first time. Also enables Old Installers in Mac mode.")
                ) {
                    Toggle(
                        "",
                        isOn: Binding(
                            get: { model.includesProtected },
                            set: { model.setIncludeProtected($0) }
                        )
                    )
                    .labelsHidden()
                    .toggleStyle(ModaSwitchStyle())
                    .disabled(model.scanning || model.working)
                    .accessibilityLabel(tr("检查桌面、文稿和下载", "Include Desktop, Documents, and Downloads"))
                }
            }
            ModaSettingsSection(tr("权限", "Permissions")) { DiskAccessGuide(model: model) }
            ModaSettingsSection(tr("备份", "Backups")) {
                let backups = model.backups
                ModaSettingRow(
                    backups.count == 0
                        ? tr("还没有备份", "No backups yet")
                        : tr("\(backups.count) 份备份，共 \(Wording.size(backups.freed))", "\(backups.count) backup\(backups.count == 1 ? "" : "s"), \(Wording.size(backups.freed))"),
                    detail: tr("保全时留下的，用来放回原处。确定不再需要，可以在访达里删除。", "Kept when you save unsaved work, so it can be put back. Delete them in Finder once you’re sure.")
                ) {
                    Button(tr("在访达中显示", "Show in Finder")) { NSWorkspace.shared.open(model.backupFolder) }
                        .buttonStyle(ActionStyle(size: .small))
                        .disabled(backups.count == 0)
                }
            }
            ModaDiagnosticsSection(config: AppController.feedback)
        }
    }
}

struct UpdatesPage: View {
    var body: some View {
        SettingsPage(title: tr("更新", "Updates")) {
            ModaUpdateView(
                productSuffix: "Clean",
                appIcon: AppController.appIcon,
                repositoryURL: URL(string: "https://github.com/ModaInnovation/modaclean")!,
                releasesURL: URL(string: "https://github.com/ModaInnovation/modaclean/releases")!
            )
        }
    }
}

struct MoreAppsPage: View {
    var body: some View {
        SettingsPage(
            title: tr("更多 Moda 应用", "More Moda Apps"),
            subtitle: tr("全部免费开源 · 原生 macOS 工具", "Free, open-source native macOS utilities")
        ) {
            ModaMoreAppsView(allowsRemoteCatalog: false)
        }
    }
}
