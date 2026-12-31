import AppKit
import CleanCore
import ModaAppCore
import ModaDesign
import ModaDiagnostics
import ModaUpdate
import SwiftUI

@MainActor
final class AppController: NSObject, NSApplicationDelegate {
    static let feedback = FeedbackConfig(
        appName: "modaClean",
        issueURL: URL(string: "https://github.com/ModaInnovation/modaclean/issues/new")!,
        supportEmail: FeedbackConfig.defaultSupportEmail
    )
    static let windowSize = CGSize(width: 1080, height: 720)
    static var appIcon: NSImage {
        NSImage(named: "modaClean") ?? NSApplication.shared.applicationIconImage
    }
    private let model = makeModel()
    private var window: ModaSettingsWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let launch = AppLaunch.current()
        Task {
            guard await launch.claimInstanceAsync(onReopenFailure: {
                DiagnosticCenter.shared.recordError($0, category: "launch", event: "reopen_failed")
            }) else { exit(0) }
            finishLaunching()
        }
    }

    private func finishLaunching() {
        NSApp.setActivationPolicy(.regular)
        ModaAppearancePreference.shared.applyToApplication()
        NSApp.mainMenu = menu()
        NotificationCenter.default.addObserver(forName: ModaLocale.changedNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { NSApp.mainMenu = self?.menu() }
        }
        let updates = UpdateCenter.shared
        updates.onEvent = DiagnosticCenter.shared.updateEventHandler()
        updates.updateBlocker = { [weak self] in self?.model.working == true ? tr("正在清理，完成后再更新。", "Finish cleaning before updating.") : nil }
        updates.start()
        show()
        model.start()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // A second open event can arrive while the previous instance is handing off its lock.
        if window != nil { show() }
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) {
        model.stopTrashMonitor()
    }

    /// 清理或保全到一半时退出，先把手上这一项做完。
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard model.working else { return .terminateNow }
        model.stop()
        Task {
            while model.working { try? await Task.sleep(for: .milliseconds(100)) }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    @objc private func openSettings() {
        show()
        model.page = .general
    }

    @objc private func checkForUpdates() {
        show()
        model.page = .updates
        UpdateCenter.shared.check()
    }

    private static func makeModel() -> CleanModel {
        #if DEBUG
        // End-to-end testing: keep all scans, cleaning, history, and defaults inside a sandbox directory.
        if let folder = ProcessInfo.processInfo.environment["MODACLEAN_SANDBOX"].map(URL.init(fileURLWithPath:)) {
            var options = ScanOptions()
            options.home = folder.appendingPathComponent("home").path
            options.temporaryRoots = [folder.appendingPathComponent("tmp").path]
            options.userTemporary = nil
            let support = folder.appendingPathComponent("support")
            let suite = "com.modainnovation.modaclean.sandbox"
            let defaults = UserDefaults(suiteName: suite)
            return CleanModel(
                store: ScanStore(url: support.appendingPathComponent("last-scan.json")),
                macStore: MacScanStore(url: support.appendingPathComponent("last-scan-mac.json")),
                options: options,
                support: support,
                defaults: defaults
            )
        }
        #endif
        return CleanModel(store: .standard, macStore: .standard, defaults: .standard)
    }

    static func makeWindow(model: CleanModel) -> ModaSettingsWindow {
        ModaSettingsWindow(
            title: "modaClean",
            size: windowSize,
            minSize: CGSize(width: 940, height: 580),
            maxSize: CGSize(width: 1600, height: 1400),
            tabCount: max(Page.all(for: .devAI).count, Page.all(for: .mac).count),
            managesActivationPolicy: false,
            onSelectTabIndex: { index in
                let pages = Page.all(for: model.mode)
                guard pages.indices.contains(index) else { return }
                model.page = pages[index]
            }
        ) {
            MainView(model: model).appLocale().modaAppearance()
        }
    }

    private func show() {
        if window == nil {
            window = Self.makeWindow(model: model)
        }
        if NSApp.isHidden { NSApp.unhide(nil) }
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        window?.present()
    }

    /// 没有菜单就没有拷贝、粘贴和全选的快捷键。
    private func menu() -> NSMenu {
        let bar = NSMenu()
        func add(_ title: String, _ items: [NSMenuItem]) {
            let menu = NSMenu(title: title)
            items.forEach(menu.addItem)
            let item = NSMenuItem()
            item.submenu = menu
            bar.addItem(item)
        }
        func own(_ title: String, _ action: Selector, _ key: String = "") -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.target = self
            return item
        }
        add("modaClean", [
            NSMenuItem(title: tr("关于 modaClean", "About modaClean"), action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: ""),
            own(tr("检测更新…", "Check for Updates…"), #selector(checkForUpdates)),
            .separator(),
            own(tr("设置…", "Settings…"), #selector(openSettings), ","),
            .separator(),
            NSMenuItem(title: tr("隐藏 modaClean", "Hide modaClean"), action: #selector(NSApplication.hide(_:)), keyEquivalent: "h"),
            NSMenuItem(title: tr("退出 modaClean", "Quit modaClean"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"),
        ])
        add(tr("编辑", "Edit"), [
            NSMenuItem(title: tr("剪切", "Cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x"),
            NSMenuItem(title: tr("拷贝", "Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c"),
            NSMenuItem(title: tr("粘贴", "Paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v"),
            NSMenuItem(title: tr("全选", "Select All"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"),
        ])
        return bar
    }
}
