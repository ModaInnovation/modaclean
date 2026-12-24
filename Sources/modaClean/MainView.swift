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
    @AppStorage("hideProtectedHint") private var hideProtectedHint = false
    @FocusState private var focus: Field?
    @Environment(\.accessibilityReduceMotion) private var reducedMotion

    private enum Field { case list, search }

    var body: some View {
        HStack(spacing: 0) {
            Sidebar(model: model)
                .frame(width: 200)
            Rectangle().fill(ModaTheme.separator).frame(width: 0.75)
            VStack(spacing: 0) {
                if model.page == .overview {
                    OverviewView(model: model)
                } else if model.page == .history {
                    HistoryView(model: model)
                } else if model.page == .general {
                    GeneralPage(model: model)
                } else if model.page == .updates {
                    UpdatesPage()
                } else {
                    VStack(spacing: 0) {
                        header
                        map
                        list
                    }
                }
                if model.page != .general, model.page != .updates {
                    Rectangle().fill(ModaTheme.separator).frame(height: 0.75)
                    footer
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(ModaTheme.surfaceWindow)
            if case .verdict = model.page {
                Rectangle().fill(ModaTheme.separator).frame(width: 0.75)
                DetailView(model: model) { sheet = .rescue($0) }
                    .frame(width: 280)
            }
        }
        .foregroundStyle(ModaTheme.textPrimary)
        .tint(ModaTheme.accentFill)
        .ignoresSafeArea()
        .animation(ModaMotion.animation(ModaMotion.quick, reducedMotion: reducedMotion), value: model.page)
        .sheet(item: $sheet) { PlanSheet(plan: $0, model: model) }
        .onAppear { focus = .list }
        .onChange(of: model.page) { focus = .list; hovered = nil }
        .background {
            // 快捷键不占界面位置，辅助功能也不读。
            SwiftUI.Group {
                Button("") { if case .verdict = model.page {} else { model.section = .safe }; focus = .search }.keyboardShortcut("f")
                Button("") { model.rescan() }.keyboardShortcut("r")
            }
            .opacity(0)
            .accessibilityHidden(true)
        }
    }

    /// 只有一两项时看列表就够了，图没有信息量。
    @ViewBuilder private var map: some View {
        if model.map.reduce(0, { $0 + $1.tiles.count }) > 2 {
            SpaceMap(blocks: model.map, model: model, hovered: $hovered) { tile in
                model.open(tile)
                focus = .list
            }
            .frame(height: 138)
            .padding(.horizontal, 18)
            .padding(.bottom, 10)
        }
    }

    private var header: some View {
        let searchShape = RoundedRectangle(cornerRadius: ModaRadius.control, style: .continuous)
        return HStack(alignment: .center, spacing: 12) {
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
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(ModaTheme.textTertiary)
                    .accessibilityHidden(true)
                TextField(tr("筛选名称或路径", "Filter by name or path"), text: $model.query)
                    .textFieldStyle(.plain)
                    .font(ModaTypography.caption)
                    .focused($focus, equals: .search)
                    .onExitCommand { model.query = ""; focus = .list }
                    .onSubmit { focus = .list }
                if !model.query.isEmpty {
                    Button {
                        model.query = ""
                        focus = .list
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
            .frame(width: 176, height: 28)
            .background(ModaTheme.surfaceWell, in: searchShape)
            .overlay(searchShape.strokeBorder(ModaTheme.separator, lineWidth: 0.75))
        }
        .padding(.horizontal, 18)
        .padding(.top, ModaSettingsLayout.titleBarHeight)
        .padding(.bottom, 14)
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
        ItemRow(
            item: item, share: Double(item.freed) / Double(max(1, group.main.first?.freed ?? 1)), selected: model.isSelected(item), selectable: model.canSelect(item), focused: model.focused == item.path,
            toggle: { model.toggle(item) }, focus: { model.focused = item.path; focus = .list }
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
        } else if !model.query.isEmpty {
            ModaEmptyState(symbol: "magnifyingglass", title: tr("没有匹配的项目", "No matches"), message: nil,
                           actionTitle: tr("清除筛选", "Clear filter"), onAction: { model.query = "" })
                .padding(.top, 60)
        } else {
            ModaEmptyState(symbol: model.section.symbol, title: model.section == .safe ? tr("很干净，没有可清理的", "All clean") : tr("这里没有项目", "Nothing here"))
                .padding(.top, 60)
        }
    }

    private var footer: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 1) {
                Text(tr("已选 \(model.selected.count) 项", "\(model.selected.count) selected")).font(ModaTypography.caption).foregroundStyle(ModaTheme.quiet)
                // 总览上方已经有大字，这里换成让人放心的话。
                Text(model.page == .overview ? tr("动手前每一项都会再检查一遍", "Every item is checked again before it goes") : tr("可腾出 \(Wording.size(model.selected.freed))", "Frees \(Wording.size(model.selected.freed))"))
                    .font(.system(size: model.page == .overview ? 12.5 : 14, weight: .semibold).monospacedDigit())
            }
            .accessibilityElement(children: .combine)
            Spacer()
            Button(tr("清理…", "Clean…")) { sheet = .clean }
                .buttonStyle(ActionStyle(prominent: true))
                .disabled(model.selected.count == 0)
                .keyboardShortcut(.return, modifiers: .command)
        }
        .padding(.horizontal, model.page == .overview || model.page == .history ? ModaSettingsLayout.contentInset : 18)
        .frame(height: 54)
    }
}

@MainActor func reveal(_ item: Item) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)]) }

// MARK: - 左侧

private struct Sidebar: View {
    let model: CleanModel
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
            .padding(.bottom, 8)

            VStack(alignment: .leading, spacing: 2) {
                SidebarRow(title: tr("总览", "Overview"), symbol: "square.grid.2x2", note: tr("找到 \(Wording.size(model.found))", "\(Wording.size(model.found)) found"),
                           selected: model.page == .overview) { model.page = .overview }
                    .padding(.bottom, 4)
                ForEach(Verdict.allCases, id: \.self) { verdict in
                    let summary = model.summaries[verdict] ?? Summary()
                    SidebarRow(title: verdict.title, symbol: verdict.symbol, verdict: verdict,
                               note: summary.count == 0 ? tr("没有", "None") : tr("\(summary.count) 项 · \(Wording.size(summary.freed))", "\(summary.count) · \(Wording.size(summary.freed))"),
                               selected: model.page == .verdict(verdict)) { model.section = verdict }
                }
                SidebarRow(title: tr("清理记录", "History"), symbol: "clock.arrow.circlepath", note: model.history.isEmpty ? tr("还没有", "Nothing yet") : tr("\(model.history.count) 项", "\(model.history.count)"),
                           selected: model.page == .history) { model.page = .history }
                    .padding(.top, 4)

                Rectangle()
                    .fill(ModaTheme.separator)
                    .frame(height: 0.75)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)

                SystemRow(title: tr("通用"), symbol: "gearshape", selected: model.page == .general) { model.page = .general }
                SystemRow(title: tr("更新"), symbol: "arrow.triangle.2.circlepath", badge: updates.availableVersion != nil, selected: model.page == .updates) { model.page = .updates }
            }
            .focusable()
            .focusEffectDisabled()
            .onKeyPress(.upArrow) {
                model.page = Page.adjacent(to: model.page, delta: -1)
                return .handled
            }
            .onKeyPress(.downArrow) {
                model.page = Page.adjacent(to: model.page, delta: 1)
                return .handled
            }

            Spacer(minLength: 8)

            Rectangle()
                .fill(ModaTheme.separator)
                .frame(height: 0.75)
                .padding(.horizontal, 4)
                .padding(.bottom, 8)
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
                } else if let date = model.scannedAt {
                    TimelineView(.periodic(from: .now, by: 30)) { _ in
                        Text(tr("\(Wording.ago(date))扫描", "Scanned \(Wording.ago(date))"))
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(ModaTheme.textSecondary)
                            .lineLimit(1)
                    }
                    Text(tr("\(Wording.count(model.stats.files)) 个文件 · \(Int(model.stats.seconds.rounded())) 秒", "\(Wording.count(model.stats.files)) files in \(Int(model.stats.seconds.rounded())) s"))
                        .font(.system(size: 10.5).monospacedDigit())
                        .foregroundStyle(ModaTheme.textTertiary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            if model.scanning {
                ProgressView().controlSize(.small).accessibilityLabel(tr("正在扫描", "Scanning"))
            } else {
                IconAction(title: tr("重新扫描（⌘R）", "Scan again (⌘R)"), symbol: "arrow.clockwise") { model.rescan() }
            }
        }
        .padding(.leading, 8)
        .padding(.trailing, 2)
        .frame(minHeight: 34)
    }
}

/// 设置类入口与 ModaSettingsNavRow 保持同一网格和层次。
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
                    .font(.system(size: 14, weight: .medium))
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
            .frame(height: 32)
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
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(iconColor)
                    .frame(width: 18)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.system(size: 13, weight: selected ? .semibold : .medium))
                        .foregroundStyle(selected ? ModaTheme.selectedText : ModaTheme.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text(note)
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(selected ? ModaTheme.selectedText.opacity(0.82) : ModaTheme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .frame(height: 42)
            .background(selected ? ModaTheme.selectedFill : hovered ? ModaTheme.surfaceWell : .clear, in: shape)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// MARK: - 列表

private struct GroupHeader: View {
    let group: Group
    let model: CleanModel

    var body: some View {
        let list = group.main + group.small
        let chosen = list.reduce(0) { $0 + (model.isSelected($1) ? 1 : 0) }
        HStack(spacing: 8) {
            if let first = list.first, model.canSelect(first) {
                CheckMark(state: chosen == 0 ? .off : chosen == list.count ? .on : .mixed, label: tr("选中全部\(Wording.kind(group.kind))", "Select all \(Wording.kind(group.kind).lowercased())")) {
                    model.set(list, chosen != list.count)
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

/// 只在内容、选中或焦点变化时重画，几百行滚动时不重复计算。
private struct ItemRow: View, Equatable {
    let item: Item
    /// 相对本组最大一项的比例。
    let share: Double
    let selected: Bool
    let selectable: Bool
    let focused: Bool
    let toggle: () -> Void
    let focus: () -> Void
    @State private var hovered = false

    static func == (a: ItemRow, b: ItemRow) -> Bool {
        a.item.path == b.item.path && a.share == b.share && a.item.freed == b.item.freed && a.item.reasons == b.item.reasons
            && a.selected == b.selected && a.selectable == b.selectable && a.focused == b.focused
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: ModaRadius.control, style: .continuous)
        HStack(spacing: 8) {
            if selectable {
                CheckMark(state: selected ? .on : .off, label: Wording.title(item), action: toggle)
            } else {
                Image(systemName: item.verdict == .inUse ? "play.circle" : "lock").font(.system(size: 12)).foregroundStyle(ModaTheme.quiet).frame(width: 16).accessibilityHidden(true)
            }
            SymbolTile(symbol: Wording.symbol(item), verdict: item.verdict ?? .inUse, size: 28).padding(.leading, 2)
            VStack(alignment: .leading, spacing: 1) {
                Text(Wording.title(item)).font(.system(size: 13, weight: .medium)).lineLimit(1).truncationMode(.middle)
                Text(Wording.subtitle(item)).font(.system(size: 11.5)).foregroundStyle(ModaTheme.quiet).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 5) {
                Text(Wording.size(item.freed)).font(.system(size: 12.5, weight: .medium).monospacedDigit())
                SizeBar(share: share, verdict: item.verdict ?? .inUse)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 46)
        .background(focused ? ModaTheme.selectedFill : hovered ? ModaTheme.well : .clear, in: shape)
        .contentShape(shape)
        .padding(.horizontal, 8)
        .onHover { hovered = $0 }
        .onTapGesture(perform: focus)
        .contextMenu {
            Button(tr("在访达中显示", "Show in Finder")) { reveal(item) }
            Button(tr("拷贝路径", "Copy path")) { copyPath(item) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default, focus)
        .accessibilityAction(named: Text(tr("选中或取消", "Toggle selection")), toggle)
    }
}

@MainActor func copyPath(_ item: Item) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(item.path, forType: .string)
    ModaHUD.shared.show(symbol: "checkmark.circle", message: tr("已拷贝路径", "Path copied"), tone: .success)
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
                // 点击范围比图形大，不用瞄准。
                .padding(6)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(-6)
        .accessibilityLabel(label)
        .accessibilityValue(state == .on ? tr("已选中", "Selected") : state == .mixed ? tr("部分选中", "Partly selected") : tr("未选中", "Not selected"))
    }
}
