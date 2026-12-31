import AppKit
import CleanCore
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
            ModaSettingsSection(tr("卸载残留监测", "Uninstall Residual Monitor")) {
                ModaSettingRow(
                    tr("废纸篓应用残留提示", "Monitor Trash for removed apps"),
                    detail: tr("默认关闭。开启后在访达将 .app 拖入废纸篓时，检测其独占资源库残留并提示你确认；绝不会自动删除。", "Off by default. When an .app is dragged into Trash in Finder, detects exclusive Library leftovers and asks before moving them. Never deletes automatically.")
                ) {
                    Toggle(
                        "",
                        isOn: Binding(
                            get: { model.trashMonitorEnabled },
                            set: { model.setTrashMonitorEnabled($0) }
                        )
                    )
                    .labelsHidden()
                    .toggleStyle(ModaSwitchStyle())
                    .accessibilityLabel(tr("废纸篓应用残留提示", "Monitor Trash for removed apps"))
                }
                if model.trashMonitorEnabled {
                    ModaSettingsDivider()
                    trashMonitorStatusRow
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

    @ViewBuilder private var trashMonitorStatusRow: some View {
        if !model.access.granted || model.trashMonitorState == .accessDenied {
            ModaSettingRow(
                tr("需要完全磁盘访问权限", "Full Disk Access required"),
                detail: tr("读取废纸篓需要此权限。授权并重新打开 modaClean 后会自动开始监测。", "Needed to watch Trash. Monitoring starts automatically once access takes effect.")
            ) {
                HStack(spacing: 6) {
                    if model.access.asked {
                        Button(tr("重新打开", "Reopen")) { model.access.reopen(from: .general) }
                            .buttonStyle(ActionStyle(prominent: true, size: .small))
                            .disabled(model.working)
                    } else {
                        Button(tr("打开系统设置", "Open Settings")) { model.access.openSettings(from: .general) }
                            .buttonStyle(ActionStyle(prominent: true, size: .small))
                    }
                    Button(tr("检查", "Check")) {
                        if model.access.check() {
                            model.refreshTrashMonitor()
                            if model.trashMonitorState == .watching {
                                ModaHUD.shared.show(symbol: "checkmark.circle", message: tr("已开始监测废纸篓", "Now monitoring Trash"), tone: .success)
                            } else {
                                ModaHUD.shared.show(
                                    symbol: "exclamationmark.triangle",
                                    message: tr("权限已打开，但暂时无法读取废纸篓", "Access is on, but Trash couldn’t be watched yet"),
                                    tone: .warning
                                )
                            }
                        } else {
                            ModaHUD.shared.show(
                                symbol: "lock",
                                message: model.access.asked ? tr("还没生效，请重新打开 modaClean", "Not applied yet. Reopen modaClean") : tr("还没有打开", "Not turned on yet"),
                                tone: .warning
                            )
                        }
                    }
                    .buttonStyle(ActionStyle(size: .small))
                }
            }
        } else if model.trashMonitorState == .watching {
            ModaSettingRow(
                tr("正在监测废纸篓", "Monitoring Trash"),
                detail: tr("仅在拖入新 .app 时检查独占残留并提示你确认。", "Checks exclusive leftovers only when a new .app enters Trash.")
            ) {
                HStack(spacing: 5) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 12.5))
                        .foregroundStyle(ModaTheme.accentText)
                        .accessibilityHidden(true)
                    Text(tr("运行中", "Active"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(ModaTheme.accentText)
                }
            }
        } else if model.trashMonitorState == .unavailable {
            ModaSettingRow(
                tr("暂时无法监测废纸篓", "Trash monitoring unavailable"),
                detail: tr("未能访问 ~/.Trash 目录，请检查后重试。", "Couldn’t access ~/.Trash. Check it and try again.")
            ) {
                Button(tr("重试", "Retry")) { model.refreshTrashMonitor() }
                    .buttonStyle(ActionStyle(size: .small))
            }
        } else {
            ModaSettingRow(
                tr("监测未启动", "Monitoring paused"),
                detail: tr("点击重新启动废纸篓监测。", "Click to restart Trash monitoring.")
            ) {
                Button(tr("启动", "Start")) { model.refreshTrashMonitor() }
                    .buttonStyle(ActionStyle(size: .small))
            }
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
