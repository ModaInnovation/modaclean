import CleanCore
import ModaAppCore
import ModaDesign
import SwiftUI

struct MacJunkView: View {
    @Bindable var model: CleanModel
    let searchTrigger: Int
    @FocusState private var focus: Field?
    @Environment(\.accessibilityReduceMotion) private var reducedMotion

    private enum Field { case list, search }

    var body: some View {
        VStack(spacing: 0) {
            header
            list
        }
        .onAppear { focus = .list }
        .onChange(of: searchTrigger) { focus = .search }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            SymbolTile(symbol: "sparkles", verdict: .safe, size: ModaSettingsLayout.headingHeight)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(tr("系统垃圾", "System Junk")).font(ModaTypography.pageTitle).accessibilityAddTraits(.isHeader)
                    Text(Wording.size(model.macSafeJunkTotal))
                        .font(.system(size: 21, weight: .bold, design: .rounded).monospacedDigit())
                        .foregroundStyle(Verdict.safe.color)
                        .contentTransition(reducedMotion ? .identity : .numericText())
                }
                Text(tr("AI 代理垃圾、更新残留、缓存、日志、旧安装包和废纸篓。", "Agent junk, updater residuals, caches, logs, old installers, and Trash."))
                    .font(ModaTypography.body)
                    .foregroundStyle(ModaTheme.quiet)
            }
            Spacer(minLength: 8)
            SearchField(text: $model.macJunkQuery, onExit: { focus = .list })
                .focused($focus, equals: .search)
        }
        .padding(.horizontal, 18)
        .padding(.top, ModaSettingsLayout.titleBarHeight)
        .padding(.bottom, 14)
    }

    private var list: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: .sectionHeaders) {
                    if let issue = model.macTrashIssue {
                        trashNotice(issue)
                            .padding(.horizontal, 14)
                            .padding(.bottom, 8)
                    }
                    if model.macScannedAt != nil && model.macSkippedDownloads {
                        ModaInlineBanner(
                            message: tr("「下载」目录尚未开启扫描，旧安装包已跳过。可在「通用」中启用或通过「指定目录」单独检查。", "Downloads is skipped until enabled in General, or scan it via Custom Folder."),
                            actionTitle: tr("包含下载", "Include Downloads"),
                            onAction: { model.rescan(includingProtected: true) }
                        )
                        .padding(.horizontal, 14)
                        .padding(.bottom, 8)
                    }
                    ForEach(model.macJunkGroups) { group in
                        Section {
                            ForEach(group.main, id: \.path) { row($0, group) }
                            if !group.small.isEmpty { smallRows(group) }
                        } header: {
                            GroupHeader(group: group, model: model)
                        }
                    }
                }
                .padding(.bottom, 12)
                if model.macJunkGroups.isEmpty { empty }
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
                let targets = model.all.filter { model.canSelect($0) && !$0.isPermanentTrashDelete }
                guard !targets.isEmpty else { return .handled }
                model.set(targets, !targets.allSatisfy(model.isSelected))
                return .handled
            }
            .onChange(of: model.focused) { _, path in if let path { proxy.scrollTo(path) } }
        }
    }

    @ViewBuilder private func trashNotice(_ issue: TrashReadIssue) -> some View {
        if issue == .accessDenied {
            ModaSettingsCard(paddingHorizontal: 12, paddingVertical: 2) {
                DiskAccessGuide(model: model, forTrash: true)
            }
        } else {
            ModaInlineBanner(
                tone: .warning,
                message: tr("未能完整读取废纸篓。请在访达中检查废纸篓后重新扫描。", "Trash couldn’t be read in full. Check it in Finder and scan again."),
                actionTitle: tr("重新扫描", "Rescan"),
                onAction: { model.rescanMac() }
            )
            .disabled(model.macScanning || model.working)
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
            showQuickLook: item.kind == .oldInstaller || item.kind == .appLog || (item.kind == .agentJunk && !item.isReadOnlyAdvisory && item.reasons.contains(.agentOversizedLog)),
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
        if model.macScanning {
            ModaEmptyState(symbol: "magnifyingglass", title: tr("正在扫描系统垃圾", "Scanning System Junk"), message: tr("不会修改或删除任何文件。", "Scanning is read-only and safe."))
                .padding(.top, 60)
        } else if model.macScannedAt == nil {
            ModaEmptyState(
                symbol: "sparkles",
                title: tr("准备就绪，开始扫描", "Ready to Scan"),
                message: tr("点击开始查找应用缓存、浏览器缓存、日志与旧安装包。", "Start a scan to check app caches, browser caches, logs, and old installers."),
                actionTitle: tr("开始扫描", "Start Scan"),
                onAction: { model.rescan() }
            )
            .padding(.top, 60)
        } else if !model.macJunkQuery.isEmpty {
            ModaEmptyState(symbol: "magnifyingglass", title: tr("没有匹配的项目", "No matches"), actionTitle: tr("清除筛选", "Clear filter"), onAction: { model.macJunkQuery = "" })
                .padding(.top, 60)
        } else if model.macTrashIssue == nil {
            ModaEmptyState(symbol: "checkmark.circle", title: tr("很干净，没有发现系统垃圾", "All clean"))
                .padding(.top, 60)
        }
    }
}
