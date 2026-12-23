import AppKit
import CleanCore
import ModaAppCore
import ModaDesign
import SwiftUI

@MainActor
final class AppController: NSObject, NSApplicationDelegate {
    static let windowSize = CGSize(width: 1080, height: 720)
    private let model = makeModel()
    private var window: ModaSettingsWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        ModaAppearancePreference.shared.applyToApplication()
        NSApp.mainMenu = Self.menu()
        show()
        model.start()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        show()
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    private static func makeModel() -> CleanModel {
        #if DEBUG
        // 端到端测试用：把扫描、清理和记录全部限制在一个假的用户目录里。
        if let folder = ProcessInfo.processInfo.environment["MODACLEAN_SANDBOX"].map(URL.init(fileURLWithPath:)) {
            var options = ScanOptions()
            options.home = folder.appendingPathComponent("home").path
            options.temporaryRoots = [folder.appendingPathComponent("tmp").path]
            options.userTemporary = nil
            let support = folder.appendingPathComponent("support")
            return CleanModel(store: ScanStore(url: support.appendingPathComponent("last-scan.json")), options: options, support: support)
        }
        #endif
        return CleanModel(store: .standard, defaults: .standard)
    }

    private func show() {
        if window == nil {
            window = ModaSettingsWindow(
                title: "modaClean",
                size: Self.windowSize,
                minSize: CGSize(width: 940, height: 580),
                maxSize: CGSize(width: 1600, height: 1400),
                tabCount: Page.all.count,
                onSelectTabIndex: { [weak self] in self?.model.page = Page.all[$0] }
            ) {
                MainView(model: model).appLocale().modaAppearance()
            }
        }
        window?.present()
    }

    /// 没有菜单就没有拷贝、粘贴和全选的快捷键。
    private static func menu() -> NSMenu {
        let bar = NSMenu()
        func add(_ title: String, _ items: [NSMenuItem]) {
            let menu = NSMenu(title: title)
            items.forEach(menu.addItem)
            let item = NSMenuItem()
            item.submenu = menu
            bar.addItem(item)
        }
        add("modaClean", [NSMenuItem(title: tr("退出 modaClean", "Quit modaClean"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")])
        add(tr("编辑", "Edit"), [
            NSMenuItem(title: tr("剪切", "Cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x"),
            NSMenuItem(title: tr("拷贝", "Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c"),
            NSMenuItem(title: tr("粘贴", "Paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v"),
            NSMenuItem(title: tr("全选", "Select All"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"),
        ])
        return bar
    }
}
