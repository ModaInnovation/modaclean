import AppKit
import CleanCore
import ModaAppCore
import ModaDesign
import SwiftUI

@MainActor
final class AppController: NSObject, NSApplicationDelegate {
    static let windowSize = CGSize(width: 1040, height: 680)
    private let model = CleanModel(store: .standard)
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

    private func show() {
        if window == nil {
            window = ModaSettingsWindow(
                title: "modaClean",
                size: Self.windowSize,
                minSize: CGSize(width: 900, height: 520),
                maxSize: CGSize(width: 1600, height: 1400),
                tabCount: Verdict.allCases.count,
                onSelectTabIndex: { [weak self] in self?.model.section = Verdict.allCases[$0] }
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
