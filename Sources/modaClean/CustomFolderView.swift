import AppKit
import CleanCore
import ModaAppCore
import ModaDesign
import SwiftUI
import UniformTypeIdentifiers

struct CustomFolderView: View {
    @Bindable var model: CleanModel
    let searchTrigger: Int
    @State private var isDropTargeted = false
    @State private var hovered: MapTile?
    @FocusState private var focus: Field?

    private enum Field { case list, search }

    var body: some View {
        VStack(spacing: 0) {
            if let error = model.customError {
                ModaInlineBanner(
                    tone: .warning,
                    message: error,
                    onDismiss: { model.clearCustomFolderError() }
                )
                .padding(.horizontal, 18)
                .padding(.top, ModaSettingsLayout.titleBarHeight)
                .padding(.bottom, 4)
            }
            if model.customScanning {
                scanningState
            } else if model.customResult == nil {
                idleState
            } else {
                resultsState
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted, perform: handleDrop)
        .onAppear { focus = .list }
        .onChange(of: searchTrigger) { focus = .search }
        .onChange(of: model.folderPickerTrigger) { pickFolders() }
    }

    // MARK: - Idle Drop Zone & Recent Folders

    private var idleState: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: ModaSpacing.lg) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(tr("指定目录", "Custom Folder"))
                        .font(ModaTypography.pageTitle)
                        .accessibilityAddTraits(.isHeader)
                    Text(tr("拖入或选择任意目录（支持外置硬盘），同时识别 Git 仓库、构建产物和大文件。", "Choose or drop any folder (including external drives) to inspect Git repos, dev artifacts, and large files."))
                        .font(ModaTypography.body)
                        .foregroundStyle(ModaTheme.quiet)
                }
                .padding(.top, model.customError == nil ? ModaSettingsLayout.titleBarHeight : 12)

                let dropShape = RoundedRectangle(cornerRadius: ModaRadius.card, style: .continuous)
                VStack(spacing: 14) {
                    Image(systemName: isDropTargeted ? "folder.badge.plus" : "folder")
                        .font(.system(size: 30, weight: .medium))
                        .foregroundStyle(isDropTargeted ? ModaTheme.accentText : ModaTheme.textSecondary)
                        .frame(width: 56, height: 56)
                        .background(isDropTargeted ? ModaTheme.selectedFill : ModaTheme.surfaceWell, in: RoundedRectangle(cornerRadius: ModaRadius.panel, style: .continuous))
                        .accessibilityHidden(true)

                    VStack(spacing: 4) {
                        Text(isDropTargeted ? tr("松开以扫描目录", "Release to scan folder") : tr("把目录拖到这里，或点击选择", "Drop a folder here or choose one"))
                            .font(.system(size: 15, weight: .semibold))
                        Text(tr("不会在启动时自动扫描。系统目录、资源库与废纸篓会被自动拒绝。", "Never scanned automatically on launch. System roots, Library, and Trash are blocked for safety."))
                            .font(ModaTypography.caption)
                            .foregroundStyle(ModaTheme.quiet)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 420)
                    }

                    Button(tr("选择目录…", "Choose Folder…")) { pickFolders() }
                        .buttonStyle(ActionStyle(prominent: true))
                }
                .padding(.vertical, 34)
                .padding(.horizontal, 24)
                .frame(maxWidth: .infinity)
                .background(isDropTargeted ? ModaTheme.accentSubtle : ModaTheme.surfaceElevated, in: dropShape)
                .overlay(dropShape.strokeBorder(isDropTargeted ? ModaTheme.accentFill : ModaTheme.separator, lineWidth: isDropTargeted ? 1.5 : 0.75))

                if !model.recentCustomFolders.isEmpty {
                    ModaSettingsSection(tr("最近扫描的目录", "Recent Folders")) {
                        ForEach(Array(model.recentCustomFolders.enumerated()), id: \.element) { index, path in
                            if index > 0 { ModaSettingsDivider() }
                            recentRow(path)
                        }
                    }
                }
            }
            .padding(.horizontal, ModaSettingsLayout.contentInset)
            .padding(.bottom, 20)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    private func recentRow(_ path: String) -> some View {
        HStack(spacing: 10) {
            Button {
                model.scanCustomFolders([path])
            } label: {
                HStack(spacing: 10) {
                    SymbolTile(symbol: "folder", color: ModaTheme.accentText, size: 26)
                    VStack(alignment: .leading, spacing: 1) {
                        Text((path as NSString).lastPathComponent)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(ModaTheme.textPrimary)
                            .lineLimit(1)
                        Text(Wording.path(path))
                            .font(.system(size: 11))
                            .foregroundStyle(ModaTheme.quiet)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer()
                    Text(tr("扫描", "Scan"))
                        .font(ModaTypography.caption)
                        .foregroundStyle(ModaTheme.accentText)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            IconAction(title: tr("移除记录", "Remove from recent"), symbol: "xmark") {
                model.removeRecentCustomFolder(path)
            }
        }
        .padding(.vertical, 6)
        .frame(minHeight: 44)
    }

    // MARK: - Scanning

    private var scanningState: some View {
        VStack(spacing: 14) {
            Spacer()
            ModaSettingsCard(paddingHorizontal: 28, paddingVertical: 28) {
                VStack(spacing: 14) {
                    ProgressView().controlSize(.large)
                    VStack(spacing: 4) {
                        Text(tr("正在扫描指定目录", "Scanning Custom Folder")).font(.system(size: 16, weight: .semibold))
                        Text(tr("已检查 \(model.customStats.files.formatted()) 个文件 · \(model.customStats.directories.formatted()) 个目录", "\(model.customStats.files.formatted()) files · \(model.customStats.directories.formatted()) folders checked"))
                            .font(ModaTypography.caption.monospacedDigit())
                            .foregroundStyle(ModaTheme.quiet)
                    }
                    Button(tr("取消", "Cancel")) { model.cancel() }.buttonStyle(ActionStyle())
                }
                .frame(maxWidth: .infinity)
            }
            .padding(.horizontal, ModaSettingsLayout.contentInset)
            Spacer()
        }
    }

    // MARK: - Results

    private var resultsState: some View {
        VStack(spacing: 0) {
            resultsHeader
            breadcrumbsAndFilters
            if !model.customMap.isEmpty && model.customVisibleItems.count > 1 {
                VStack(alignment: .leading, spacing: 0) {
                    SpaceMap(blocks: model.customMap, model: model, hovered: $hovered) { tile in
                        model.open(tile)
                        hovered = nil
                        focus = .list
                    }
                    .frame(height: 132)
                    SpaceMapCaption(
                        hovered: hovered,
                        hint: tr("悬停查看路径与大小，点目录块深入查看。", "Hover for path and size. Click a folder tile to open it."),
                        showPath: true,
                        drillable: { model.canDrillCustomFolder($0.path) }
                    )
                }
                .padding(.horizontal, 18)
                .padding(.bottom, 6)
            }
            Rectangle().fill(ModaTheme.separator).frame(height: 0.75)
            resultsList
        }
        .onChange(of: model.customCurrentPath) { hovered = nil }
    }

    private var resultsHeader: some View {
        let titleText: String = {
            if let current = model.customCurrentPath {
                return (current as NSString).lastPathComponent
            }
            return tr("已选 \(model.customRoots.count) 个目录", "\(model.customRoots.count) folders")
        }()
        return HStack(alignment: .center, spacing: 10) {
            SymbolTile(symbol: "folder.badge.plus", color: ModaTheme.accentText, size: ModaSettingsLayout.headingHeight)
            VStack(alignment: .leading, spacing: 2) {
                Text(titleText).font(ModaTypography.pageTitle).lineLimit(1).accessibilityAddTraits(.isHeader)
                Text(tr("含未保存改动可保全，其余清理前会再确认", "Unsaved repos offer Rescue; other items stay safe"))
                    .font(ModaTypography.caption)
                    .foregroundStyle(ModaTheme.quiet)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Button(tr("选择目录…", "Choose Folder…")) { pickFolders() }
                .buttonStyle(ActionStyle(size: .small))
            SearchField(text: $model.customQuery, width: 152, onExit: { focus = .list })
                .focused($focus, equals: .search)
        }
        .padding(.horizontal, 18)
        .padding(.top, model.customError == nil ? ModaSettingsLayout.titleBarHeight : 10)
        .padding(.bottom, 8)
    }

    private var breadcrumbsAndFilters: some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.customBreadcrumbs.count > 1 || model.customRoots.count > 1 {
                HStack(spacing: 8) {
                    if model.canNavigateCustomParent {
                        Button {
                            model.navigateCustomParent()
                        } label: {
                            Label(tr("返回", "Back"), systemImage: "chevron.left")
                        }
                        .buttonStyle(ActionStyle(size: .small))
                    }
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 4) {
                            if model.customRoots.count > 1 {
                                Button(tr("全部目录", "All folders")) { model.navigateCustomBreadcrumb(nil) }
                                    .buttonStyle(.plain)
                                    .foregroundStyle(ModaTheme.accentText)
                                Image(systemName: "chevron.right").font(.system(size: 9)).foregroundStyle(ModaTheme.textTertiary)
                            }
                            ForEach(Array(model.customBreadcrumbs.enumerated()), id: \.element.path) { index, crumb in
                                if index > 0 {
                                    Image(systemName: "chevron.right").font(.system(size: 9)).foregroundStyle(ModaTheme.textTertiary)
                                }
                                let isLast = index == model.customBreadcrumbs.count - 1
                                Button(crumb.name) { model.navigateCustomBreadcrumb(crumb.path) }
                                    .buttonStyle(.plain)
                                    .fontWeight(isLast ? .semibold : .regular)
                                    .foregroundStyle(isLast ? ModaTheme.textPrimary : ModaTheme.accentText)
                            }
                        }
                        .font(ModaTypography.caption)
                    }
                }
            }

            HStack(spacing: 8) {
                ModaSegmentedPicker(
                    tr("内容筛选", "Content filter"),
                    selection: $model.customFilter,
                    options: CustomFilter.allCases,
                    label: Wording.customFilter
                )
                .controlSize(.small)
                Spacer(minLength: 8)
                ModaMenuPicker(
                    tr("排序", "Sort"),
                    selection: $model.customSort,
                    options: CustomSort.allCases,
                    maxLabelWidth: 110,
                    label: Wording.customSort
                )
            }
        }
        .padding(.horizontal, 18)
        .padding(.bottom, 10)
    }

    private var resultsList: some View {
        let items = model.customVisibleItems
        let maxSize = max(1, items.map(\.size).max() ?? 1)
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(items, id: \.path) { item in
                        let canDrill = model.canDrillCustomFolder(item.path)
                        ItemRow(
                            item: item,
                            share: Double(item.size) / Double(maxSize),
                            selected: model.isSelected(item),
                            selectable: model.canSelect(item),
                            focused: model.focused == item.path,
                            showQuickLook: item.kind == .largeFile,
                            useTotalSize: true,
                            titleOverride: Wording.customTitle(item),
                            toggle: { model.toggle(item) },
                            focus: { model.focused = item.path; focus = .list },
                            onDoubleClick: canDrill ? { model.enterCustomFolder(item.path) } : nil,
                            trailingAction: canDrill ? { model.enterCustomFolder(item.path) } : nil
                        )
                        .equatable()
                        .id(item.path)
                    }
                }
                .padding(.vertical, 6)
                if items.isEmpty {
                    ModaEmptyState(symbol: "folder", title: tr("此视图下没有项目", "Nothing here"))
                        .padding(.top, 50)
                }
            }
            .scrollBounceBehavior(.basedOnSize)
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
                if model.canDrillCustomFolder(item.path) {
                    model.enterCustomFolder(item.path)
                } else {
                    reveal(item)
                }
                return .handled
            }
            .onChange(of: model.focused) { _, path in if let path { proxy.scrollTo(path) } }
        }
    }

    // MARK: - Folder Picker & Drop

    private func pickFolders() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = tr("扫描", "Scan")
        if panel.runModal() == .OK {
            model.scanCustomFolders(panel.urls.map(\.path))
        }
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        let valid = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !valid.isEmpty else { return false }
        let group = DispatchGroup()
        let lock = NSLock()
        var urls: [URL] = []

        for provider in valid {
            group.enter()
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                defer { group.leave() }
                let resolved: URL?
                if let data = item as? Data {
                    resolved = URL(dataRepresentation: data, relativeTo: nil)
                } else if let url = item as? URL {
                    resolved = url
                } else if let string = item as? String {
                    resolved = URL(string: string)
                } else {
                    resolved = nil
                }
                if let resolved {
                    lock.withLock { urls.append(resolved) }
                }
            }
        }

        group.notify(queue: .main) {
            let paths = urls.map(\.path)
            if !paths.isEmpty {
                model.scanCustomFolders(paths)
            }
        }
        return true
    }
}
