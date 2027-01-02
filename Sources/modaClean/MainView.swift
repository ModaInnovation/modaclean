import AppKit
import CleanCore
import ModaAppCore
import ModaDesign
import ModaUpdate
import SwiftUI

struct MainView: View {
    @Bindable var model: CleanModel
    @State private var sheet: PlanSheet.Plan?
    @State private var hovered: MapTile?
    @State private var searchTrigger = 0
    @AppStorage("hideProtectedHint") private var hideProtectedHint = false
    @FocusState private var focus: Field?
    @Environment(\.accessibilityReduceMotion) private var reducedMotion

    private enum Field { case list, search }

    private var showsInspector: Bool {
        switch model.page {
        case .verdict, .macJunk, .largeFiles:
            true
        case .customFolder:
            model.customResult != nil
        case .folders:
            model.space.result != nil
        case .apps:
            model.apps.result != nil
        default:
            false
        }
    }

    private var showsFooter: Bool {
        switch model.page {
        case .general, .updates, .moreApps, .history:
            return false
        default:
            return model.scannedAt != nil && !model.scanning
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            Sidebar(model: model)
                .frame(width: 200)
            Rectangle().fill(ModaTheme.separator).frame(width: 0.75)
            VStack(spacing: 0) {
                switch model.page {
                case .overview:
                    OverviewView(model: model)
                case .macJunk:
                    MacJunkView(model: model, searchTrigger: searchTrigger)
                case .largeFiles:
                    LargeFilesView(model: model, searchTrigger: searchTrigger)
                case .folders:
                    FoldersView(model: model)
                case .apps:
                    AppsView(model: model, apps: model.apps, searchTrigger: searchTrigger)
                case .customFolder:
                    CustomFolderView(model: model, searchTrigger: searchTrigger)
                case .history:
                    HistoryView(model: model)
                case .general:
                    GeneralPage(model: model)
                case .updates:
                    UpdatesPage()
                        .environment(\.modaOpenMoreApps) { model.page = .moreApps }
                case .moreApps:
                    MoreAppsPage()
                case .verdict:
                    VStack(spacing: 0) {
                        header
                        if model.devZombieCount > 0 || model.devFilter != .all {
                            devFilterBar
                        }
                        map
                        list
                    }
                }
                if let next = model.pendingTrashResiduals.first, sheet == nil, model.progress == nil, model.report == nil {
                    Rectangle().fill(ModaTheme.separator).frame(height: 0.75)
                    ModaInlineBanner(
                        message: tr(
                            "检测到「\(next.appName)」被移入废纸篓，发现 \(next.items.count) 项关联残留（\(Wording.size(next.totalSize))）。",
                            "“\(next.appName)” was moved to Trash with \(next.items.count) leftover item\(next.items.count == 1 ? "" : "s") (\(Wording.size(next.totalSize)))."
                        ),
                        actionTitle: tr("查看残留…", "Review…"),
                        onAction: { model.openTrashResidual(next) },
                        onDismiss: { model.dismissPendingTrashResidual(next.id) }
                    )
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                }
                if model.progress != nil || model.report != nil {
                    Rectangle().fill(ModaTheme.separator).frame(height: 0.75)
                    CleanupStatus(model: model) { sheet = model.activePlan }
                } else if showsFooter {
                    Rectangle().fill(ModaTheme.separator).frame(height: 0.75)
                    footer
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(ModaTheme.surfaceWindow)
            if showsInspector {
                Rectangle().fill(ModaTheme.separator).frame(width: 0.75)
                SwiftUI.Group {
                    if model.page == .folders {
                        FolderDetail(model: model)
                    } else if model.page == .apps {
                        AppDetail(model: model) { sheet = .uninstall($0) }
                    } else {
                        DetailView(model: model) { sheet = .rescue($0) }
                    }
                }
                .frame(width: 280)
                .disabled(model.working || model.report != nil)
            }
        }
        .foregroundStyle(ModaTheme.textPrimary)
        .tint(ModaTheme.accentFill)
        .ignoresSafeArea()
        .animation(ModaMotion.animation(ModaMotion.quick, reducedMotion: reducedMotion), value: model.page)
        .sheet(item: $sheet, onDismiss: {
            if model.presentedTrashResidual != nil && !model.working {
                model.dismissPresentedTrashResidual()
            }
        }) { PlanSheet(plan: $0, model: model) }
        .onChange(of: model.presentedTrashResidual, initial: true) { _, residual in
            if let residual, sheet == nil, !model.working {
                sheet = .trashResiduals(residual)
            }
        }
        .alert(tr("上次废纸篓清理中断", "Trash cleanup was interrupted"), isPresented: $model.recoveredTrash) {
            Button(tr("查看清理记录", "View History")) { model.page = .history }
            Button(tr("好", "OK"), role: .cancel) {}
        } message: {
            Text(tr("部分内容可能已永久删除。请检查废纸篓和清理记录，重新扫描后再选择。", "Some contents may have been permanently deleted. Check Trash and History, then rescan before selecting items again."))
        }
        .onAppear { focus = .list }
        .onChange(of: model.page) { focus = .list; hovered = nil }
        .background {
            SwiftUI.Group {
                Button("") {
                    switch model.page {
                    case .verdict:
                        focus = .search
                    case .macJunk, .largeFiles, .customFolder, .apps:
                        searchTrigger += 1
                    case .folders:
                        break
                    default:
                        if model.mode == .mac {
                            model.page = .macJunk
                            searchTrigger += 1
                        } else {
                            model.section = .safe
                            focus = .search
                        }
                    }
                }.keyboardShortcut("f")
                Button("") {
                    if model.page == .customFolder && model.customResult == nil {
                        model.requestFolderPicker()
                    } else {
                        model.rescan()
                    }
                }
                .keyboardShortcut("r")
                .disabled(model.working || model.scanning)
            }
            .opacity(0)
            .accessibilityHidden(true)
        }
    }

    @ViewBuilder private var map: some View {
        if model.map.reduce(0, { $0 + $1.tiles.count }) > 2 {
            VStack(alignment: .leading, spacing: 0) {
                SpaceMap(blocks: model.map, model: model, hovered: $hovered) { tile in
                    model.open(tile)
                    focus = .list
                }
                .frame(height: 138)
                SpaceMapCaption(
                    hovered: hovered,
                    hint: tr("悬停查看路径与大小，点一块定位到列表。", "Hover for path and size. Click a tile to jump to it."),
                    showPath: true
                )
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 6)
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            SymbolTile(symbol: model.section.symbol, verdict: model.section, size: ModaSettingsLayout.headingHeight)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(model.section.title).font(ModaTypography.pageTitle).accessibilityAddTraits(.isHeader)
                    Text(Wording.size(model.summaries[model.section]?.freed ?? 0))
                        .font(.system(size: 21, weight: .bold, design: .rounded).monospacedDigit())
                        .foregroundStyle(model.section.color)
                        .contentTransition(reducedMotion ? .identity : .numericText())
                        .animation(reducedMotion ? nil : ModaMotion.quick, value: model.summaries[model.section])
                }
                Text(model.section.explanation).font(ModaTypography.body).foregroundStyle(ModaTheme.quiet)
            }
            Spacer(minLength: 8)
            SearchField(text: $model.query, onExit: { focus = .list })
                .focused($focus, equals: .search)
        }
        .padding(.horizontal, 18)
        .padding(.top, ModaSettingsLayout.titleBarHeight)
        .padding(.bottom, 14)
    }

    private var devFilterBar: some View {
        HStack(spacing: 8) {
            ModaSegmentedPicker(
                tr("工作树筛选", "Worktree filter"),
                selection: $model.devFilter,
                options: DevItemFilter.allCases,
                label: { filter in
                    switch filter {
                    case .all:
                        tr("全部项目", "All items")
                    case .zombieWorktrees:
                        tr("已合入 / 僵尸工作树 (\(model.devZombieCount))", "Merged / Zombie (\(model.devZombieCount))")
                    }
                }
            )
            .controlSize(.small)
            Spacer(minLength: 8)
            ModaMenuPicker(
                tr("排序", "Sort"),
                selection: $model.devSort,
                options: DevItemSort.allCases,
                maxLabelWidth: 168,
                label: Wording.devSort
            )
        }
        .padding(.horizontal, 18)
        .padding(.bottom, 10)
    }

    private var list: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: .sectionHeaders) {
                    if model.section == .safe, !model.includesProtected, !hideProtectedHint {
                        ModaInlineBanner(
                            message: tr("桌面、文稿和下载还没检查，检查时系统会请你授权。", "Desktop, Documents, and Downloads aren’t included yet. macOS will ask for permission."),
                            actionTitle: tr("一起检查", "Include them"),
                            onAction: { model.rescan(includingProtected: true) },
                            onDismiss: { hideProtectedHint = true }
                        )
                        .padding(.horizontal, 14)
                        .padding(.bottom, 8)
                    }
                    ForEach(model.groups) { group in
                        Section {
                            ForEach(group.main, id: \.path) { row($0, group) }
                            if !group.small.isEmpty { smallRows(group) }
                        } header: {
                            GroupHeader(group: group, model: model)
                        }
                    }
                }
                .padding(.bottom, 12)
                if model.groups.isEmpty { empty }
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollIndicators(.automatic)
            .focusable()
            .focusEffectDisabled()
            .focused($focus, equals: .list)
            .onKeyPress(.upArrow) { model.move(-1); return .handled }
            .onKeyPress(.downArrow) { model.move(1); return .handled }
            .onKeyPress(.space) {
                guard let item = model.focusedItem, model.canSelect(item) else { return .ignored }
                model.toggle(item)
                return .handled
            }
            .onKeyPress(.return) {
                guard let item = model.focusedItem else { return .ignored }
                reveal(item)
                return .handled
            }
            .onKeyPress(keys: ["a"]) { press in
                guard press.modifiers == .command else { return .ignored }
                let all = model.all
                model.set(all, !all.allSatisfy(model.isSelected))
                return .handled
            }
            .onChange(of: model.focused) { _, path in if let path { proxy.scrollTo(path) } }
        }
    }

    private func row(_ item: Item, _ group: Group) -> some View {
        let topBytes = group.main.first.map { $0.isReadOnlyAdvisory ? $0.size : $0.freed } ?? 1
        let rowBytes = item.isReadOnlyAdvisory ? item.size : item.freed
        return ItemRow(
            item: item,
            share: Double(rowBytes) / Double(max(1, topBytes)),
            selected: model.isSelected(item),
            selectable: model.canSelect(item),
            focused: model.focused == item.path,
            showQuickLook: item.kind == .agentJunk && !item.isReadOnlyAdvisory && item.reasons.contains(.agentOversizedLog),
            toggle: { model.toggle(item) },
            focus: { model.focused = item.path; focus = .list }
        )
        .equatable()
        .id(item.path)
    }

    @ViewBuilder private func smallRows(_ group: Group) -> some View {
        let open = model.expanded.contains(group.kind)
        Button {
            if open { model.expanded.remove(group.kind) } else { model.expanded.insert(group.kind) }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).rotationEffect(.degrees(open ? 90 : 0)).frame(width: 16)
                Text(open ? tr("收起较小的项目", "Hide smaller items")
                    : tr("另有 \(group.small.count) 个较小的项目，共 \(Wording.size(group.small.reduce(0) { $0 + $1.freed }))",
                         "\(group.small.count) smaller items, \(Wording.size(group.small.reduce(0) { $0 + $1.freed })) in total"))
                Spacer()
            }
            .font(ModaTypography.caption)
            .foregroundStyle(ModaTheme.quiet)
            .padding(.horizontal, 18)
            .frame(height: 32)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        if open { ForEach(group.small, id: \.path) { row($0, group) } }
    }

    @ViewBuilder private var empty: some View {
        if model.scanning, model.scannedAt == nil {
            ModaEmptyState(symbol: "magnifyingglass", title: tr("正在查找", "Looking"), message: tr("找到的会立刻出现在这里，不用等扫完。", "Items show up here as they’re found. No need to wait."))
                .padding(.top, 60)
        } else if model.scannedAt == nil {
            ModaEmptyState(
                symbol: "sparkle.magnifyingglass",
                title: tr("准备就绪，开始扫描", "Ready to Scan"),
                message: tr("扫描不会修改或删除任何文件。", "Scanning is read-only and won’t modify or delete any files."),
                actionTitle: tr("开始扫描", "Start Scan"),
                onAction: { model.rescan() }
            )
            .padding(.top, 60)
        } else if !model.query.isEmpty || model.devFilter != .all {
            ModaEmptyState(symbol: "magnifyingglass", title: tr("没有匹配的项目", "No matches"), message: nil,
                           actionTitle: tr("清除筛选", "Clear filter"), onAction: { model.query = ""; model.devFilter = .all })
                .padding(.top, 60)
        } else {
            ModaEmptyState(symbol: model.section.symbol, title: model.section == .safe ? tr("很干净，没有可清理的", "All clean") : tr("这里没有项目", "Nothing here"))
                .padding(.top, 60)
        }
    }

    private var footer: some View {
        let hasTrashPermanent = model.selection.contains(where: \.isPermanentTrashDelete)
        return HStack(spacing: 12) {
            if model.page == .folders, let date = model.scannedAt {
                Text(tr("上次扫描 \(Wording.date(date))", "Last scan \(Wording.date(date))"))
                    .font(ModaTypography.caption)
                    .foregroundStyle(ModaTheme.quiet)
            } else {
                selectionSummary(hasTrashPermanent: hasTrashPermanent)
            }
            Spacer(minLength: 0)
            Button {
                model.rescan()
            } label: {
                Label(tr("重新扫描", "Rescan"), systemImage: "arrow.clockwise")
            }
            .buttonStyle(ActionStyle())
            .fixedSize()
            .help(tr("重新扫描（⌘R）", "Rescan (⌘R)"))
            .disabled(model.working)
            if model.page != .folders {
                Button(tr("清理…", "Clean…")) { sheet = .clean }
                    .buttonStyle(ActionStyle(prominent: true, destructive: hasTrashPermanent))
                    .disabled(model.working || model.selected.count == 0)
                    .keyboardShortcut(.return, modifiers: .command)
            }
        }
        .padding(.horizontal, model.page == .overview ? ModaSettingsLayout.contentInset : 18)
        .frame(height: 54)
    }

    private func selectionSummary(hasTrashPermanent: Bool) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(tr("已选 \(model.selected.count) 项", "\(model.selected.count) selected")).font(ModaTypography.caption).foregroundStyle(ModaTheme.quiet)
            Text(
                model.page == .overview
                    ? tr("动手前每一项都会再检查一遍", "Every item is checked again before it goes")
                    : hasTrashPermanent
                        ? tr("包含废纸篓永久删除项 · \(Wording.size(model.selected.freed))", "Includes permanent Trash delete · \(Wording.size(model.selected.freed))")
                        : tr("预计可腾出 \(Wording.size(model.selected.freed))", "Estimated \(Wording.size(model.selected.freed))")
            )
            .font(.system(size: model.page == .overview ? 12.5 : 14, weight: .semibold).monospacedDigit())
            .foregroundStyle(hasTrashPermanent ? ModaTheme.danger : ModaTheme.textPrimary)
        }
        .accessibilityElement(children: .combine)
    }
}

struct RestrictedScanView: View {
    let model: CleanModel
    let date: Date

    var body: some View {
        ModaEmptyState(
            symbol: "lock",
            title: tr("扫描范围已变", "Scan scope changed"),
            message: tr("上次扫描（\(Wording.date(date))）包含当前范围外的位置。请按当前权限和设置重新扫描。", "The scan from \(Wording.date(date)) includes locations outside the current scope. Rescan with your current access and settings."),
            actionTitle: tr("重新扫描", "Rescan"),
            onAction: { model.rescan() }
        )
        .frame(maxHeight: .infinity)
    }
}

private struct CleanupStatus: View {
    let model: CleanModel
    let open: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            if let progress = model.progress {
                ProgressView().controlSize(.small)
                VStack(alignment: .leading, spacing: 2) {
                    Text(progress.title).font(.system(size: 13, weight: .semibold))
                    Text(progress.removed > 0 ? progress.files : progress.detail)
                        .font(ModaTypography.caption).foregroundStyle(ModaTheme.quiet).lineLimit(1)
                }
                Spacer(minLength: 0)
                Button(tr("查看", "Details"), action: open).buttonStyle(ActionStyle(size: .small))
                Button(tr("停止", "Stop")) { model.stop() }.buttonStyle(ActionStyle(size: .small)).disabled(progress.stopping)
            } else {
                Text(model.report?.stopped == true ? tr("清理已停止", "Cleanup stopped") : tr("清理结果", "Cleanup results"))
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Button(tr("查看结果", "View Results"), action: open).buttonStyle(ActionStyle(prominent: true, size: .small))
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 54)
    }
}

@MainActor func reveal(_ item: Item) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)]) }

@MainActor func copyPath(_ item: Item) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(item.path, forType: .string)
    ModaHUD.shared.show(symbol: "checkmark.circle", message: tr("已拷贝路径", "Path copied"), tone: .success)
}

// MARK: - Shared Search Field

struct SearchField: View {
    @Binding var text: String
    var placeholder: String = tr("筛选名称或路径", "Filter by name or path")
    var width: CGFloat = 176
    var onExit: (() -> Void)? = nil

    var body: some View {
        let searchShape = RoundedRectangle(cornerRadius: ModaRadius.control, style: .continuous)
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(ModaTheme.textTertiary)
                .accessibilityHidden(true)
            TextField(placeholder, text: $text)
                .textFieldStyle(.plain)
                .font(ModaTypography.caption)
                .onExitCommand { text = ""; onExit?() }
                .onSubmit { onExit?() }
            if !text.isEmpty {
                Button {
                    text = ""
                    onExit?()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11.5))
                        .foregroundStyle(ModaTheme.textTertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(tr("清除筛选", "Clear filter"))
            }
        }
        .padding(.horizontal, 9)
        .frame(width: width, height: 28)
        .background(ModaTheme.surfaceWell, in: searchShape)
        .overlay(searchShape.strokeBorder(ModaTheme.separator, lineWidth: 0.75))
    }
}

// MARK: - Sidebar

private struct Sidebar: View {
    @Bindable var model: CleanModel
    @ObservedObject private var updates = UpdateCenter.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(nsImage: AppController.appIcon)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 30, height: 30)
                    .accessibilityHidden(true)
                BrandName("Clean", size: 18)
            }
            .frame(height: ModaSettingsLayout.headingHeight)
            .padding(.horizontal, 6)
            .padding(.top, ModaSettingsLayout.titleBarHeight)
            .padding(.bottom, 6)

            ModeSwitcher(selection: $model.mode)
                .padding(.bottom, 10)

            VStack(alignment: .leading, spacing: 2) {
                if model.mode == .devAI {
                    devSidebarItems
                } else {
                    macSidebarItems
                }

                Rectangle()
                    .fill(ModaTheme.separator)
                    .frame(height: 0.75)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)

                SystemRow(title: tr("通用", "General"), symbol: "gearshape", selected: model.page == .general) { model.page = .general }
                SystemRow(title: tr("更新", "Updates"), symbol: "arrow.triangle.2.circlepath", badge: updates.availableVersion != nil, selected: model.page == .updates) { model.page = .updates }
                SystemRow(title: tr("更多 Moda 应用", "More Moda Apps"), symbol: "square.grid.2x2", selected: model.page == .moreApps) { model.page = .moreApps }
            }
            .focusable()
            .focusEffectDisabled()
            .onKeyPress(.upArrow) {
                model.page = Page.adjacent(to: model.page, delta: -1, mode: model.mode)
                return .handled
            }
            .onKeyPress(.downArrow) {
                model.page = Page.adjacent(to: model.page, delta: 1, mode: model.mode)
                return .handled
            }

            Spacer(minLength: 6)

            Rectangle()
                .fill(ModaTheme.separator)
                .frame(height: 0.75)
                .padding(.horizontal, 4)
                .padding(.bottom, 6)
            status
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 10)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .background {
            ModaVisualEffectView(
                material: .sidebar,
                blendingMode: .behindWindow,
                state: .followsWindowActiveState
            )
            .overlay(ModaTheme.sidebarTint)
        }
    }

    @ViewBuilder private var devSidebarItems: some View {
        SidebarRow(
            title: tr("总览", "Overview"),
            symbol: "square.grid.2x2",
            note: model.devScannedAt == nil ? tr("尚未扫描", "Not scanned") : tr("找到 \(Wording.size(model.found))", "\(Wording.size(model.found)) found"),
            selected: model.page == .overview
        ) { model.page = .overview }
        .padding(.bottom, 2)

        ForEach(Verdict.allCases, id: \.self) { verdict in
            let summary = model.summaries[verdict] ?? Summary()
            SidebarRow(
                title: verdict.title,
                symbol: verdict.symbol,
                verdict: verdict,
                note: summary.count == 0 ? tr("没有", "None") : tr("\(summary.count) 项 · \(Wording.size(summary.freed))", "\(summary.count) · \(Wording.size(summary.freed))"),
                selected: model.page == .verdict(verdict)
            ) { model.section = verdict }
        }

        Rectangle()
            .fill(ModaTheme.separator)
            .frame(height: 0.75)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)

        SidebarRow(
            title: tr("指定目录", "Custom Folder"),
            symbol: "folder.badge.plus",
            note: model.customResult == nil ? tr("拖入或选择", "Choose or drop") : tr("\(model.customResult!.roots.count) 个目录", "\(model.customResult!.roots.count) folder\(model.customResult!.roots.count == 1 ? "" : "s")"),
            selected: model.page == .customFolder
        ) { model.page = .customFolder }

        SidebarRow(
            title: tr("清理记录", "History"),
            symbol: "clock.arrow.circlepath",
            note: model.history.isEmpty ? tr("还没有", "Nothing yet") : tr("\(model.history.count) 项", "\(model.history.count)"),
            selected: model.page == .history
        ) { model.page = .history }
    }

    @ViewBuilder private var macSidebarItems: some View {
        SidebarRow(
            title: tr("总览", "Overview"),
            symbol: "square.grid.2x2",
            note: model.macScannedAt == nil ? tr("尚未扫描", "Not scanned") : tr("找到 \(Wording.size(model.found))", "\(Wording.size(model.found)) found"),
            selected: model.page == .overview
        ) { model.page = .overview }
        .padding(.bottom, 2)

        SidebarRow(
            title: tr("系统垃圾", "System Junk"),
            symbol: "sparkles",
            verdict: .safe,
            note: model.macJunkSummary.count == 0
                ? (model.macTrashIssue == nil ? tr("没有", "None") : tr("废纸篓未读全", "Trash scan incomplete"))
                : tr("\(model.macJunkSummary.count) 项 · \(Wording.size(model.macJunkSummary.freed))", "\(model.macJunkSummary.count) · \(Wording.size(model.macJunkSummary.freed))"),
            selected: model.page == .macJunk
        ) { model.page = .macJunk }

        SidebarRow(
            title: tr("大文件", "Large & Old"),
            symbol: "doc.badge.clock",
            verdict: .review,
            note: model.macLargeSummary.count == 0 ? tr("没有", "None") : tr("\(model.macLargeSummary.count) 项 · \(Wording.size(model.macLargeSummary.freed))", "\(model.macLargeSummary.count) · \(Wording.size(model.macLargeSummary.freed))"),
            selected: model.page == .largeFiles
        ) { model.page = .largeFiles }

        SidebarRow(
            title: tr("大目录", "Folder Sizes"),
            symbol: "chart.pie",
            note: model.space.result.map { tr("共 \(Wording.size($0.total))", "\(Wording.size($0.total)) in total") }
                ?? missingScanNote(restricted: model.space.restrictedScanDate != nil),
            selected: model.page == .folders
        ) { model.page = .folders }

        SidebarRow(
            title: tr("应用", "Apps"),
            symbol: "square.grid.3x3",
            note: model.apps.result.map { tr("\($0.apps.count) 个 · \(Wording.size(model.apps.total))", "\($0.apps.count) · \(Wording.size(model.apps.total))") }
                ?? missingScanNote(restricted: model.apps.restrictedScanDate != nil),
            selected: model.page == .apps
        ) { model.page = .apps }

        SidebarRow(
            title: tr("指定目录", "Custom Folder"),
            symbol: "folder.badge.plus",
            note: model.customResult == nil ? tr("拖入或选择", "Choose or drop") : tr("\(model.customResult!.roots.count) 个目录", "\(model.customResult!.roots.count) folder\(model.customResult!.roots.count == 1 ? "" : "s")"),
            selected: model.page == .customFolder
        ) { model.page = .customFolder }

        SidebarRow(
            title: tr("清理记录", "History"),
            symbol: "clock.arrow.circlepath",
            note: model.history.isEmpty ? tr("还没有", "Nothing yet") : tr("\(model.history.count) 项", "\(model.history.count)"),
            selected: model.page == .history
        ) { model.page = .history }
    }

    private func missingScanNote(restricted: Bool) -> String {
        restricted ? tr("扫描范围已变", "Scan scope changed") : tr("尚未扫描", "Not scanned")
    }

    private var status: some View {
        HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 2) {
                if model.scanning {
                    Text(model.scannedAt == nil ? tr("正在扫描", "Scanning") : tr("正在更新", "Updating"))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(ModaTheme.textSecondary)
                        .lineLimit(1)
                    Text(tr("已看过 \(model.stats.files.formatted()) 个文件", "\(model.stats.files.formatted()) files checked"))
                        .font(.system(size: 10.5).monospacedDigit())
                        .foregroundStyle(ModaTheme.textTertiary)
                        .lineLimit(1)
                } else if let date = model.restrictedScanDate {
                    Text(tr("扫描范围已变", "Scan scope changed"))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(ModaTheme.textSecondary)
                    Text(Wording.date(date))
                        .font(.system(size: 10.5))
                        .foregroundStyle(ModaTheme.textTertiary)
                } else if let date = model.scannedAt {
                    TimelineView(.periodic(from: .now, by: 30)) { _ in
                        Text(tr("\(Wording.ago(date))扫描", "Scanned \(Wording.ago(date))"))
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(ModaTheme.textSecondary)
                            .lineLimit(1)
                    }
                    Text(
                        model.stats.seconds < 1
                            ? tr("\(Wording.count(model.stats.files)) 个文件 · < 1 秒", "\(Wording.count(model.stats.files)) files in < 1 s")
                            : tr("\(Wording.count(model.stats.files)) 个文件 · \(Int(model.stats.seconds.rounded())) 秒", "\(Wording.count(model.stats.files)) files in \(Int(model.stats.seconds.rounded())) s")
                    )
                        .font(.system(size: 10.5).monospacedDigit())
                        .foregroundStyle(ModaTheme.textTertiary)
                        .lineLimit(1)
                } else if model.page == .customFolder {
                    Text(tr("未选择目录", "No folder selected"))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(ModaTheme.textSecondary)
                        .lineLimit(1)
                    Text(tr("拖入或点击右侧选择", "Drop or choose a folder"))
                        .font(.system(size: 10.5))
                        .foregroundStyle(ModaTheme.textTertiary)
                        .lineLimit(1)
                } else {
                    Text(tr("尚未扫描", "Not scanned yet"))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(ModaTheme.textSecondary)
                        .lineLimit(1)
                    Text(tr("按 ⌘R 或点右侧开始", "Press ⌘R to scan"))
                        .font(.system(size: 10.5))
                        .foregroundStyle(ModaTheme.textTertiary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            if model.scanning {
                IconAction(title: tr("取消扫描", "Cancel scan"), symbol: "xmark.circle") { model.cancel() }
            } else if model.page == .customFolder && model.customResult == nil {
                IconAction(title: tr("选择目录…（⌘R）", "Choose Folder… (⌘R)"), symbol: "folder.badge.plus") { model.requestFolderPicker() }
            } else {
                let firstScan = model.scannedAt == nil && model.restrictedScanDate == nil
                IconAction(
                    title: firstScan ? tr("开始扫描（⌘R）", "Start Scan (⌘R)") : tr("重新扫描（⌘R）", "Scan again (⌘R)"),
                    symbol: firstScan ? "play.circle" : "arrow.clockwise"
                ) { model.rescan() }.disabled(model.working)
            }
        }
        .padding(.leading, 8)
        .padding(.trailing, 2)
        .frame(minHeight: 34)
    }
}

/// Full-width equal-segment mode switcher matching ModaKit design tokens and sidebar row width.
private struct ModeSwitcher: View {
    @Binding var selection: CleanMode
    @Environment(\.accessibilityReduceMotion) private var reducedMotion
    @State private var hovered: CleanMode?

    var body: some View {
        let outerShape = RoundedRectangle(cornerRadius: ModaRadius.control, style: .continuous)
        let innerShape = RoundedRectangle(cornerRadius: ModaRadius.control - 2, style: .continuous)
        HStack(spacing: 2) {
            ForEach(CleanMode.allCases, id: \.self) { option in
                let isSelected = option == selection
                Button { selection = option } label: {
                    Text(Wording.mode(option))
                        .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? .white : hovered == option ? ModaTheme.textPrimary : ModaTheme.textSecondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.9)
                        .frame(maxWidth: .infinity)
                        .frame(height: 24)
                        .background {
                            if isSelected {
                                innerShape.fill(ModaTheme.accentFill)
                            } else if hovered == option {
                                innerShape.fill(ModaTheme.surfaceElevated.opacity(0.65))
                            }
                        }
                        .contentShape(innerShape)
                }
                .buttonStyle(.plain)
                .focusable(false)
                .onHover { inside in
                    if inside { hovered = option } else if hovered == option { hovered = nil }
                }
            }
        }
        .padding(2)
        .frame(maxWidth: .infinity)
        .background(ModaTheme.surfaceWell, in: outerShape)
        .overlay(outerShape.strokeBorder(ModaTheme.separator, lineWidth: 0.75))
        .focusable(true, interactions: .activate)
        .onKeyPress(.leftArrow) {
            guard let idx = CleanMode.allCases.firstIndex(of: selection), idx > 0 else { return .ignored }
            selection = CleanMode.allCases[idx - 1]
            return .handled
        }
        .onKeyPress(.rightArrow) {
            guard let idx = CleanMode.allCases.firstIndex(of: selection), idx + 1 < CleanMode.allCases.count else { return .ignored }
            selection = CleanMode.allCases[idx + 1]
            return .handled
        }
        .animation(ModaMotion.animation(ModaMotion.quick, reducedMotion: reducedMotion), value: selection)
        .accessibilityRepresentation {
            Picker(tr("清理模式", "Cleaning mode"), selection: $selection) {
                ForEach(CleanMode.allCases, id: \.self) { Text(Wording.mode($0)).tag($0) }
            }
            .pickerStyle(.radioGroup)
        }
    }
}

private struct SystemRow: View {
    let title: String
    let symbol: String
    var badge = false
    let selected: Bool
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: ModaRadius.control, style: .continuous)
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(selected ? ModaTheme.accentText : ModaTheme.textPrimary)
                    .frame(width: 18)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.system(size: 13, weight: selected ? .semibold : .medium))
                    .foregroundStyle(selected ? ModaTheme.selectedText : ModaTheme.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                if badge {
                    Circle()
                        .fill(selected ? ModaTheme.accentText : ModaTheme.accent)
                        .frame(width: 6, height: 6)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(selected ? ModaTheme.selectedFill : hovered ? ModaTheme.surfaceWell : .clear, in: shape)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(title)
        .accessibilityValue(badge ? tr("有新版本", "Update available") : "")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct SidebarRow: View {
    let title: String
    let symbol: String
    var verdict: Verdict?
    let note: String
    let selected: Bool
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: ModaRadius.control, style: .continuous)
        let iconColor: Color = if let verdict {
            (verdict == .inUse && selected) ? ModaTheme.accentText : verdict.color
        } else {
            selected ? ModaTheme.accentText : ModaTheme.textPrimary
        }
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(iconColor)
                    .frame(width: 18)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 0.5) {
                    Text(title)
                        .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
                        .foregroundStyle(selected ? ModaTheme.selectedText : ModaTheme.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text(note)
                        .font(.system(size: 10.5).monospacedDigit())
                        .foregroundStyle(selected ? ModaTheme.selectedText.opacity(0.82) : ModaTheme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .frame(height: 38)
            .background(selected ? ModaTheme.selectedFill : hovered ? ModaTheme.surfaceWell : .clear, in: shape)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// MARK: - Shared List Components

struct GroupHeader: View {
    let group: Group
    let model: CleanModel

    var body: some View {
        let list = group.main + group.small
        let selectable = list.filter(model.canSelect)
        let chosen = selectable.reduce(0) { $0 + (model.isSelected($1) ? 1 : 0) }
        HStack(spacing: 8) {
            if !selectable.isEmpty {
                CheckMark(
                    state: chosen == 0 ? .off : chosen == selectable.count ? .on : .mixed,
                    label: tr("选中全部\(Wording.kind(group.kind))", "Select all \(Wording.kind(group.kind).lowercased())")
                ) {
                    model.set(selectable, chosen != selectable.count)
                }
            }
            Text(Wording.kind(group.kind)).font(.system(size: 12, weight: .semibold))
            Text("\(list.count)").font(.system(size: 11).monospacedDigit()).foregroundStyle(ModaTheme.quiet)
            Spacer()
            Text(Wording.size(group.freed)).font(.system(size: 12, weight: .medium).monospacedDigit()).foregroundStyle(ModaTheme.quiet)
        }
        .padding(.horizontal, 18)
        .frame(height: 34)
        .background(ModaTheme.surfaceWindow.opacity(0.96))
    }
}

struct ZombieWorktreeBadge: View {
    var compact = true

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 4.5, style: .continuous)
        HStack(spacing: 4) {
            Image(systemName: "arrow.triangle.merge")
                .font(.system(size: compact ? 9 : 10, weight: .semibold))
                .accessibilityHidden(true)
            Text(Wording.zombieBadge(compact: compact))
                .font(.system(size: compact ? 10 : 10.5, weight: .semibold))
                .lineLimit(1)
        }
        .foregroundStyle(Verdict.review.color)
        .padding(.horizontal, compact ? 5.5 : 7)
        .padding(.vertical, compact ? 1.5 : 2.5)
        .background(Verdict.review.glow.opacity(0.16), in: shape)
        .overlay(shape.strokeBorder(Verdict.review.color.opacity(0.32), lineWidth: 0.75))
        .fixedSize()
    }
}

struct ItemRow: View, Equatable {
    let item: Item
    let share: Double
    let selected: Bool
    let selectable: Bool
    let focused: Bool
    var showQuickLook: Bool = false
    var useTotalSize: Bool = false
    var titleOverride: String? = nil
    /// For lists that only show sizes: no check mark and no verdict color.
    var viewOnly = false
    let toggle: () -> Void
    let focus: () -> Void
    var onDoubleClick: (() -> Void)? = nil
    var trailingAction: (() -> Void)? = nil
    @State private var hovered = false

    static func == (a: ItemRow, b: ItemRow) -> Bool {
        a.item == b.item && a.share == b.share && a.selected == b.selected && a.selectable == b.selectable
            && a.focused == b.focused && a.useTotalSize == b.useTotalSize && a.showQuickLook == b.showQuickLook
            && a.titleOverride == b.titleOverride
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: ModaRadius.control, style: .continuous)
        let bytes = (useTotalSize || item.isReadOnlyAdvisory) ? item.size : item.freed
        let displayTitle = titleOverride ?? Wording.title(item)
        let uncounted = item.reasons == [.notCounted]
        HStack(spacing: 8) {
            if viewOnly {
                EmptyView()
            } else if selectable {
                CheckMark(state: selected ? .on : .off, label: displayTitle, action: toggle)
            } else {
                Image(systemName: item.isReadOnlyAdvisory ? "info.circle" : (item.verdict == .inUse ? "play.circle" : "lock"))
                    .font(.system(size: 12))
                    .foregroundStyle(ModaTheme.quiet)
                    .frame(width: 16)
                    .accessibilityHidden(true)
            }
            SymbolTile(symbol: Wording.symbol(item), verdict: item.verdict ?? (viewOnly && !uncounted ? .safe : .inUse), size: 28).padding(.leading, 2)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(displayTitle).font(.system(size: 13, weight: .medium)).lineLimit(1).truncationMode(.middle)
                    if item.isZombieWorktree {
                        ZombieWorktreeBadge(compact: true)
                    }
                }
                Text(Wording.subtitle(item))
                    .font(.system(size: 11.5))
                    .foregroundStyle(item.isPermanentTrashDelete ? ModaTheme.danger : ModaTheme.quiet)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 5) {
                if uncounted {
                    Text(tr("未统计", "Not counted")).font(.system(size: 12.5)).foregroundStyle(ModaTheme.quiet)
                } else {
                    Text(Wording.size(bytes)).font(.system(size: 12.5, weight: .medium).monospacedDigit())
                    SizeBar(share: share, verdict: item.verdict ?? (viewOnly ? .safe : .inUse))
                }
            }
            if let trailingAction {
                Button(action: trailingAction) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(ModaTheme.textTertiary)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(tr("打开目录", "Open folder"))
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 46)
        .background(focused ? ModaTheme.selectedFill : hovered ? ModaTheme.well : .clear, in: shape)
        .contentShape(shape)
        .padding(.horizontal, 8)
        .onHover { hovered = $0 }
        .onTapGesture(count: 2) {
            if let onDoubleClick { onDoubleClick() } else { focus() }
        }
        .onTapGesture(count: 1, perform: focus)
        .contextMenu {
            if showQuickLook {
                Button(tr("快速查看", "Quick Look")) { QuickLookCoordinator.shared.preview(item.path) }
            }
            Button(tr("在访达中显示", "Show in Finder")) { reveal(item) }
            Button(tr("拷贝路径", "Copy path")) { copyPath(item) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default, focus)
        .accessibilityAction(named: Text(tr("选中或取消", "Toggle selection")), toggle)
    }
}

struct CheckMark: View {
    enum State { case on, off, mixed }
    let state: State
    let label: String
    let action: () -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 4, style: .continuous)
        Button(action: action) {
            shape.fill(state == .off ? ModaTheme.card : ModaTheme.accentFill)
                .overlay(shape.strokeBorder(state == .off ? ModaTheme.textTertiary : .clear, lineWidth: 1))
                .overlay {
                    if state != .off {
                        Image(systemName: state == .on ? "checkmark" : "minus").font(.system(size: 9, weight: .bold)).foregroundStyle(.white)
                    }
                }
                .frame(width: 16, height: 16)
                .padding(6)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(-6)
        .accessibilityLabel(label)
        .accessibilityValue(state == .on ? tr("已选中", "Selected") : state == .mixed ? tr("部分选中", "Partly selected") : tr("未选中", "Not selected"))
    }
}
