import Foundation
import ModaAppCore
import ModaDesign
import ModaPermissions
import Observation
import SwiftUI

/// Full Disk Access: whether it’s on, how to turn it on, and getting back to the same page afterwards.
@MainActor
@Observable
final class DiskAccess {
    static let returnKey = "returnAfterDiskAccess"
    /// Long enough to find the switch and authenticate. Later launches are unrelated.
    static let returnWindow: TimeInterval = 3600

    let monitor: PermissionMonitor
    /// The user went to System Settings during this run. macOS only applies the switch once the app reopens.
    private(set) var asked = false
    @ObservationIgnored private let defaults: UserDefaults?

    init(defaults: UserDefaults?, monitor: PermissionMonitor? = nil) {
        self.defaults = defaults
        self.monitor = monitor ?? PermissionMonitor(kinds: [.fullDiskAccess])
    }

    var status: ModaPermissionStatus { monitor.status(for: .fullDiskAccess) }
    var granted: Bool { status == .granted }

    func openSettings(from page: Page) {
        remember(page)
        asked = true
        monitor.openSettings(.fullDiskAccess, timeout: 600)
    }

    func check() -> Bool { monitor.refresh(.fullDiskAccess) == .granted }

    func reopen(from page: Page) {
        remember(page)
        _ = monitor.relaunchApplication()
    }

    // MARK: - Coming back

    private static let pages: [String: Page] = [
        "macJunk": .macJunk, "folders": .folders, "apps": .apps, "general": .general,
    ]

    private func remember(_ page: Page) {
        guard let name = Self.pages.first(where: { $0.value == page })?.key else { return }
        defaults?.set(["page": name, "date": Date()] as [String: Any], forKey: Self.returnKey)
    }

    func forgetPage() { defaults?.removeObject(forKey: Self.returnKey) }

    /// The page to go back to on launch, once access is really on. Used at most once.
    func takeReturnPage(now: Date = Date()) -> Page? {
        guard let saved = defaults?.dictionary(forKey: Self.returnKey), let date = saved["date"] as? Date else { return nil }
        let expired = now.timeIntervalSince(date) > Self.returnWindow
        guard granted || expired else { return nil }
        forgetPage()
        return expired ? nil : (saved["page"] as? String).flatMap { Self.pages[$0] }
    }

    // MARK: - Wording that matches System Settings

    /// macOS 27.3 renamed the parent pane in Simplified Chinese and added a step that suggests choosing folders instead.
    nonisolated static func path(_ pane: AccessPane = .current) -> String {
        tr("系统设置 → \(pane == .protection ? "隐私与安全" : "隐私与安全性") → 完全磁盘访问权限", "System Settings → Privacy & Security → Full Disk Access")
    }

    /// Checked click by click on macOS 27.3, where System Settings stops one level above the list.
    static func steps(_ pane: AccessPane = .current) -> [String] {
        let find = tr("若列表里没有 modaClean，点「＋」从「应用程序」添加。打开 modaClean 的开关。", "If modaClean isn’t listed, click + and add it from Applications. Turn on its switch.")
        let reopen = tr("退出并重新打开 modaClean。若系统提示，选「现在退出」。", "Quit (Quit Now if prompted) and reopen modaClean.")
        guard pane == .protection else {
            return [find, tr("按提示验证身份。", "Authenticate when asked."), reopen]
        }
        return [
            tr("系统设置只会定位到「完全磁盘访问权限」这一行，点它进入列表。", "Click the highlighted Full Disk Access row to open the list."),
            find,
            tr("若出现「选取文件夹」，点左下角的「绕过系统保护」。", "If asked to choose folders, click Bypass System Protections at the bottom left."),
            tr("向下滚动，逐项阅读并点「好」。点「打开完全磁盘访问」，按提示输入密码并确认修改。", "Scroll down and click OK for each item. Click Turn On Full Disk Access and authenticate when prompted."),
            reopen,
        ]
    }
}

/// Status, a way to System Settings, and the steps to follow there.
struct DiskAccessGuide: View {
    let model: CleanModel
    var forTrash = false
    var onDismiss: (() -> Void)?
    @State private var expanded = false

    private var access: DiskAccess { model.access }

    private var detail: String {
        if forTrash {
            if access.granted {
                return tr("上次未能读取废纸篓。若重新扫描后仍无法读取，请重新打开 modaClean，并在访达中检查废纸篓。", "The last scan couldn’t read Trash. If a rescan fails, reopen modaClean and check Trash in Finder.")
            }
            return tr(
                "废纸篓已跳过。查看其中的项目需要完全磁盘访问权限，移入文件无需此权限。授权后会自动重新扫描。",
                "Viewing Trash requires Full Disk Access. You can still move files to Trash. modaClean rescans when access takes effect."
            )
        }
        if model.page == .general {
            return tr("用于查看废纸篓和统计受保护的应用数据、邮件与照片图库。", "Used to view Trash and measure protected app data, Mail, and photo libraries.")
        }
        return access.granted
            ? tr("可以统计所有应用的数据和文件夹大小。", "modaClean can count every app’s data and every folder.")
            : tr("可以不开。打开后才能算全其他应用的数据、邮件和照片图库。", "Optional. Without it, other apps’ data, Mail, and photo libraries aren’t counted.")
    }

    private var statusLabel: String {
        switch access.status {
        case .granted: tr("已打开", "On")
        case .waitingForGrant: tr("等待打开", "Waiting")
        case .unknown: tr("未确认", "Unknown")
        default: tr("未打开", "Off")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ModaPermissionRow(
                tr("完全磁盘访问权限", "Full Disk Access"),
                symbol: "internaldrive",
                status: access.status,
                // Short on purpose: longer labels squeeze the title out at the smallest window size.
                statusLabel: statusLabel,
                actionTitle: tr("打开系统设置", "Open Settings"),
                prominentAction: true,
                onAction: access.asked ? nil : { access.openSettings(from: model.page) },
                onRefresh: access.granted ? nil : { check() }
            )
            // Kept out of the row, whose height is fixed and can’t hold a wrapped line.
            Text(detail)
                .font(ModaTypography.caption)
                .foregroundStyle(ModaTheme.quiet)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 10)
            if forTrash && access.granted {
                HStack(spacing: 8) {
                    Button(tr("重新扫描", "Rescan")) { model.rescanMac() }
                        .buttonStyle(ActionStyle(prominent: true, size: .small))
                    Button(tr("重新打开", "Reopen")) { access.reopen(from: .macJunk) }
                        .buttonStyle(ActionStyle(size: .small))
                }
                .disabled(model.macScanning || model.working)
                .padding(.bottom, 10)
            } else if !access.granted {
                if access.asked {
                    HStack(spacing: 8) {
                        Text(tr("开关打开后，重新打开 modaClean 就会生效。", "Once the switch is on, reopen modaClean to apply it."))
                            .font(ModaTypography.caption)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        Button(tr("系统设置", "Settings")) { access.openSettings(from: model.page) }
                            .buttonStyle(ActionStyle(size: .small))
                        Button(tr("重新打开", "Reopen")) { access.reopen(from: model.page) }
                            .buttonStyle(ActionStyle(prominent: true, size: .small))
                            .disabled(model.working)
                    }
                    .padding(.bottom, 8)
                }
                HStack(alignment: .top, spacing: 8) {
                    DisclosureGroup(isExpanded: $expanded) { steps } label: {
                        Text(tr("怎么打开？", "How do I turn it on?")).font(.system(size: 12, weight: .medium)).foregroundStyle(ModaTheme.textSecondary)
                    }
                    if let onDismiss {
                        Button(tr("不再显示", "Don’t show again"), action: onDismiss).buttonStyle(ActionStyle(size: .small))
                    }
                }
                .padding(.bottom, 10)
            }
        }
        .onChange(of: access.asked, initial: true) { _, asked in if asked { expanded = true } }
    }

    private var steps: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(DiskAccess.path(), systemImage: "gearshape").font(.system(size: 12, weight: .semibold))
            ForEach(Array(DiskAccess.steps().enumerated()), id: \.offset) { index, step in
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Image(systemName: "\(index + 1).circle.fill").font(.system(size: 12)).foregroundStyle(ModaTheme.accentText).accessibilityHidden(true)
                    Text(step).font(ModaTypography.caption).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 6)
    }

    private func check() {
        if access.check() {
            ModaHUD.shared.show(symbol: "checkmark.circle", message: tr("权限已打开", "Full Disk Access is on"), tone: .success)
        } else {
            expanded = true
            ModaHUD.shared.show(
                symbol: "lock",
                message: access.asked ? tr("还没生效，请重新打开 modaClean", "Not applied yet. Reopen modaClean") : tr("还没有打开", "Not turned on yet"),
                tone: .warning
            )
        }
    }
}
