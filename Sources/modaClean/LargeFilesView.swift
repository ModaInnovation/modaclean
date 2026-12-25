import CleanCore
import ModaAppCore
import ModaDesign
import SwiftUI

struct LargeFilesView: View {
    @Bindable var model: CleanModel
    let searchTrigger: Int
    @FocusState private var focus: Field?
    @Environment(\.accessibilityReduceMotion) private var reducedMotion

    private enum Field { case list, search }

    var body: some View {
        VStack(spacing: 0) {
            header
            filterBar
            Rectangle().fill(ModaTheme.separator).frame(height: 0.75)
            list
        }
        .onAppear { focus = .list }
        .onChange(of: searchTrigger) { focus = .search }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            SymbolTile(symbol: "doc.badge.clock", verdict: .review, size: ModaSettingsLayout.headingHeight)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(tr("大文件", "Large & Old")).font(ModaTypography.pageTitle).accessibilityAddTraits(.isHeader)
                    Text(Wording.size(model.macFilteredLargeSummary.freed))
                        .font(.system(size: 21, weight: .bold, design: .rounded).monospacedDigit())
                        .foregroundStyle(Verdict.review.color)
                        .contentTransition(reducedMotion ? .identity : .numericText())
                }
                Text(tr("所有大文件默认不选，确认后将移至废纸篓。", "All files start unchecked and are moved to the Trash only when selected."))
                    .font(ModaTypography.body)
                    .foregroundStyle(ModaTheme.quiet)
            }
            Spacer(minLength: 8)
            SearchField(text: $model.largeQuery, onExit: { focus = .list })
                .focused($focus, equals: .search)
        }
        .padding(.horizontal, 18)
        .padding(.top, ModaSettingsLayout.titleBarHeight)
        .padding(.bottom, 10)
    }

    private var filterBar: some View {
        HStack(spacing: 8) {
            ModaMenuPicker(
                tr("大小", "Size"),
                selection: $model.largeSizeFilter,
                options: LargeSizeFilter.allCases,
                maxLabelWidth: 110,
                label: Wording.sizeFilter
            )
            ModaMenuPicker(
                tr("时间", "Age"),
                selection: $model.largeAgeFilter,
                options: LargeAgeFilter.allCases,
                maxLabelWidth: 120,
                label: Wording.ageFilter
            )
            ModaMenuPicker(
                tr("类型", "Kind"),
                selection: $model.largeKindFilter,
                options: LargeKindFilter.allCases,
                maxLabelWidth: 130,
                label: Wording.kindFilter
            )
            Spacer(minLength: 8)
            ModaMenuPicker(
                tr("排序", "Sort"),
                selection: $model.largeSort,
                options: LargeSort.allCases,
                maxLabelWidth: 110,
                label: Wording.largeSort
            )
        }
        .padding(.horizontal, 18)
        .padding(.bottom, 10)
    }

    private var list: some View {
        let items = model.filteredLargeFiles
        let maxSize = max(1, items.map(\.size).max() ?? 1)
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if !items.isEmpty {
                        HStack {
                            Text(tr("筛选结果 \(items.count) 项", "\(items.count) matching file\(items.count == 1 ? "" : "s")"))
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(ModaTheme.quiet)
                            Spacer()
                            if items.contains(where: { model.isSelected($0) }) {
                                Button(tr("取消全部选择", "Clear selection")) { model.set(items, false) }
                                    .buttonStyle(ActionStyle(size: .small))
                            }
                        }
                        .padding(.horizontal, 18)
                        .padding(.vertical, 8)
                    }

                    ForEach(items, id: \.path) { item in
                        ItemRow(
                            item: item,
                            share: Double(item.size) / Double(maxSize),
                            selected: model.isSelected(item),
                            selectable: model.canSelect(item),
                            focused: model.focused == item.path,
                            showQuickLook: true,
                            useTotalSize: true,
                            toggle: { model.toggle(item) },
                            focus: { model.focused = item.path; focus = .list },
                            onDoubleClick: { QuickLookCoordinator.shared.preview(item.path) }
                        )
                        .equatable()
                        .id(item.path)
                    }
                }
                .padding(.bottom, 12)
                if items.isEmpty { empty }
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
                QuickLookCoordinator.shared.preview(item.path)
                return .handled
            }
            .onChange(of: model.focused) { _, path in if let path { proxy.scrollTo(path) } }
        }
    }

    @ViewBuilder private var empty: some View {
        if model.macScanning {
            ModaEmptyState(symbol: "doc.badge.clock", title: tr("正在查找大文件", "Scanning large files"), message: tr("不会触发云端文件下载。", "Cloud-only placeholders are skipped."))
                .padding(.top, 60)
        } else if model.macScannedAt == nil {
            ModaEmptyState(
                symbol: "doc.badge.clock",
                title: tr("准备就绪，开始扫描", "Ready to Scan"),
                message: tr("点击开始查找 50 MB 以上的文件。你可以随时调整筛选条件。", "Start a scan to find files over 50 MB. Filters update instantly without rescanning."),
                actionTitle: tr("开始扫描", "Start Scan"),
                onAction: { model.rescan() }
            )
            .padding(.top, 60)
        } else {
            ModaEmptyState(
                symbol: "line.3.horizontal.decrease.circle",
                title: tr("没有符合筛选条件的文件", "No matching files"),
                actionTitle: tr("重置筛选", "Reset filters"),
                onAction: {
                    model.largeSizeFilter = .mb50
                    model.largeAgeFilter = .any
                    model.largeKindFilter = .all
                    model.largeQuery = ""
                }
            )
            .padding(.top, 60)
        }
    }
}
