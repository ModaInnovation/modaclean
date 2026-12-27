import CleanCore
import ModaAppCore
import ModaDesign
import SwiftUI

/// Shows which folders take up the most space. Cleaning always goes through Custom Folder.
struct FoldersView: View {
    let model: CleanModel
    @State private var hovered: MapTile?
    @AppStorage("hideDiskAccessGuide") private var hideAccessHint = false
    @FocusState private var focused: Bool

    private var space: SpaceModel { model.space }
    /// The steps take the map’s place while the user is turning on access.
    private var guiding: Bool { model.access.asked && !model.access.granted && !hideAccessHint }

    var body: some View {
        VStack(spacing: 0) {
            header
            if space.scanning {
                scanning
            } else if let result = space.result {
                results(result)
            } else if let date = space.restrictedScanDate {
                RestrictedScanView(model: model, date: date)
                beforeScan
            } else {
                ModaEmptyState(
                    symbol: "chart.pie",
                    title: tr("看看空间都去哪了", "See where your space went"),
                    message: tr("统计个人目录和「应用程序」里每个文件夹的大小，不会改动任何文件。", "Measures every folder in your home folder and Applications. Nothing is changed."),
                    actionTitle: tr("开始扫描", "Start Scan"),
                    onAction: { model.rescan() }
                )
                .frame(maxHeight: .infinity)
                beforeScan
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onAppear { focused = true }
        .onChange(of: space.current) { hovered = nil }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            SymbolTile(symbol: "chart.pie", color: ModaTheme.accentText, size: ModaSettingsLayout.headingHeight)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(tr("大目录", "Folder Sizes")).font(ModaTypography.pageTitle).accessibilityAddTraits(.isHeader)
                    if space.result != nil, !space.scanning {
                        Text(Wording.size(space.currentSize))
                            .font(.system(size: 21, weight: .bold, design: .rounded).monospacedDigit())
                            .foregroundStyle(ModaTheme.accentText)
                    }
                }
                Text(tr("从大到小看每个文件夹占了多少，这里只看不删。", "Every folder, largest first. Nothing is deleted from here."))
                    .font(ModaTypography.body)
                    .foregroundStyle(ModaTheme.quiet)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 18)
        .padding(.top, ModaSettingsLayout.titleBarHeight)
        .padding(.bottom, 10)
    }

    /// Offered up front, so the first scan can already be complete.
    @ViewBuilder private var beforeScan: some View {
        if !model.access.granted, !hideAccessHint {
            ModaSettingsCard(paddingHorizontal: 12, paddingVertical: 2) { DiskAccessGuide(model: model) { hideAccessHint = true } }
                .padding(18)
        }
    }

    private var scanning: some View {
        VStack(spacing: 14) {
            ProgressView().controlSize(.large)
            VStack(spacing: 4) {
                Text(tr("正在统计每个文件夹的大小", "Measuring every folder")).font(.system(size: 16, weight: .semibold))
                Text(tr("已检查 \(space.stats.files.formatted()) 个文件 · \(space.stats.directories.formatted()) 个目录", "\(space.stats.files.formatted()) files · \(space.stats.directories.formatted()) folders checked"))
                    .font(ModaTypography.caption.monospacedDigit())
                    .foregroundStyle(ModaTheme.quiet)
            }
            Button(tr("取消", "Cancel")) { model.cancel() }.buttonStyle(ActionStyle())
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Results

    private func results(_ result: SpaceResult) -> some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                if (!result.fullDiskAccess && model.access.granted) || (result.skippedProtected && model.includesProtected) {
                    ModaInlineBanner(message: tr("上次扫描范围较小，重新扫描可统计更多目录。", "The last scan covered fewer folders. Rescan to include more."))
                } else if !result.fullDiskAccess, !hideAccessHint {
                    ModaSettingsCard(paddingHorizontal: 12, paddingVertical: 2) { DiskAccessGuide(model: model) { hideAccessHint = true } }
                } else if result.skippedProtected {
                    ModaInlineBanner(
                        message: result.fullDiskAccess
                            ? tr("桌面、文稿和下载还没统计。", "Desktop, Documents, and Downloads aren’t counted yet.")
                            : tr("桌面、文稿和下载还没统计，统计时系统会请你授权。", "Desktop, Documents, and Downloads aren’t counted yet. macOS will ask for permission."),
                        actionTitle: tr("一起统计", "Include them"),
                        onAction: { model.rescan(includingProtected: true) }
                    )
                }
                BreadcrumbBar(
                    crumbs: space.crumbs,
                    back: space.current == SpaceResult.top ? nil : { model.leaveFolder() },
                    open: { model.openFolder($0 ?? SpaceResult.top) }
                )
                if !guiding, space.map.first.map({ $0.tiles.count > 1 }) == true {
                    VStack(alignment: .leading, spacing: 0) {
                        SpaceMap(blocks: space.map, model: model, hovered: $hovered) { tile in
                            model.open(tile)
                            focused = true
                        }
                        .frame(height: 170)
                        SpaceMapCaption(
                            hovered: hovered,
                            hint: tr("悬停查看路径与大小，点目录块深入查看。", "Hover for path and size. Click a folder tile to open it."),
                            showPath: true,
                            drillable: { space.canOpen($0.path) }
                        )
                    }
                }
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 6)
            Rectangle().fill(ModaTheme.separator).frame(height: 0.75)
            list
        }
    }

    private var list: some View {
        let items = space.visible, largest = max(1, items.first?.size ?? 1)
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(items, id: \.path) { item in
                        let opens = space.canOpen(item.path)
                        ItemRow(
                            item: item,
                            share: Double(item.size) / Double(largest),
                            selected: false,
                            selectable: false,
                            focused: model.focused == item.path,
                            showQuickLook: item.fileKind != nil,
                            useTotalSize: true,
                            titleOverride: space.title(item),
                            viewOnly: true,
                            toggle: {},
                            focus: { model.focused = item.path; focused = true },
                            onDoubleClick: opens ? { model.openFolder(item.path) } : nil,
                            trailingAction: opens ? { model.openFolder(item.path) } : nil
                        )
                        .equatable()
                        .id(item.path)
                    }
                    if space.smallerSize > 0 {
                        Text(tr("其余较小的内容共 \(Wording.size(space.smallerSize))", "Smaller items add up to \(Wording.size(space.smallerSize))"))
                            .font(ModaTypography.caption)
                            .foregroundStyle(ModaTheme.quiet)
                            .padding(.horizontal, 20)
                            .padding(.vertical, 10)
                    }
                }
                .padding(.vertical, 6)
            }
            .scrollBounceBehavior(.basedOnSize)
            .focusable()
            .focusEffectDisabled()
            .focused($focused)
            .onKeyPress(.upArrow) { model.move(-1); return .handled }
            .onKeyPress(.downArrow) { model.move(1); return .handled }
            .onKeyPress(.leftArrow) { model.leaveFolder(); return .handled }
            .onKeyPress(.rightArrow) { model.focused.map(model.openFolder); return .handled }
            .onKeyPress(.return) {
                guard let item = model.focusedItem else { return .ignored }
                if space.canOpen(item.path) { model.openFolder(item.path) } else { reveal(item) }
                return .handled
            }
            .onChange(of: model.focused) { _, path in if let path { proxy.scrollTo(path) } }
        }
    }
}

/// What the focused folder is, and where to go from here.
struct FolderDetail: View {
    let model: CleanModel

    var body: some View {
        SwiftUI.Group {
            if let item = model.focusedItem {
                ScrollView { detail(item) }.scrollBounceBehavior(.basedOnSize)
            } else {
                VStack(spacing: 6) {
                    Text(tr("选一项查看详情", "Pick an item for details")).font(ModaTypography.body)
                    Text(tr("↑ ↓ 移动，→ 进入，← 返回", "↑ ↓ to move, → to open, ← to go back")).font(.system(size: 11)).multilineTextAlignment(.center)
                }
                .foregroundStyle(ModaTheme.quiet)
                .padding(20)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ModaTheme.surfaceWindow)
    }

    private func detail(_ item: Item) -> some View {
        let uncounted = item.reasons == [.notCounted]
        return VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 5) {
                SymbolTile(symbol: Wording.symbol(item), verdict: uncounted ? .inUse : .safe, size: 44).padding(.bottom, 5)
                Text(model.space.title(item)).font(.system(size: 16, weight: .semibold)).fixedSize(horizontal: false, vertical: true)
                Text(Wording.path(item.path)).font(.system(size: 11, design: .monospaced)).foregroundStyle(ModaTheme.quiet).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            if !uncounted {
                VStack(alignment: .leading, spacing: 6) {
                    fact(tr("占用空间", "Size"), Wording.size(item.size))
                    if model.space.currentSize > 0 {
                        fact(tr("占上一级", "Share of folder"), (Double(item.size) / Double(model.space.currentSize)).formatted(.percent.precision(.fractionLength(0))))
                    }
                    if item.fileKind == nil { fact(tr("文件数", "Files"), item.files.formatted()) }
                    if let date = item.modified { fact(tr("最后改动", "Last modified"), Wording.date(date)) }
                }
            }
            note(item, uncounted)
            if uncounted, !model.access.granted {
                Button(tr("去打开权限", "Turn on access")) { model.access.openSettings(from: model.page) }.buttonStyle(ActionStyle(size: .small))
            }
            VStack(alignment: .leading, spacing: 8) {
                if model.space.cleanableFolder(for: item) != nil {
                    Button(item.fileKind == nil ? tr("检查能清理什么", "Check what can go") : tr("检查所在文件夹", "Check its folder")) { model.inspect(item) }
                        .buttonStyle(ActionStyle(prominent: true))
                        .disabled(model.working)
                }
                HStack(spacing: 8) {
                    Button(tr("在访达中显示", "Show in Finder")) { reveal(item) }
                    Button(tr("拷贝路径", "Copy path")) { copyPath(item) }
                }
                .buttonStyle(ActionStyle(size: .small))
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, ModaSettingsLayout.titleBarHeight)
        .padding(.bottom, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func note(_ item: Item, _ uncounted: Bool) -> some View {
        let text = if uncounted {
            tr("没有读取权限，大小未知，也没有算进总数。", "modaClean can’t read this, so its size is unknown and isn’t in the total.")
        } else if model.space.cleanableFolder(for: item) != nil {
            tr("会先检查里面有没有没保存的改动，再由你决定清理哪些。", "Checks for unsaved work first, then you choose what goes.")
        } else {
            tr("这里由系统或应用管理，手动删除可能丢数据，所以只能查看。", "macOS or an app manages this. Deleting it by hand can lose data, so it’s view only.")
        }
        return Text(text).font(ModaTypography.caption).foregroundStyle(ModaTheme.quiet).fixedSize(horizontal: false, vertical: true)
    }

    private func fact(_ name: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(name).foregroundStyle(ModaTheme.quiet)
            Spacer(minLength: 0)
            Text(value).monospacedDigit().multilineTextAlignment(.trailing).textSelection(.enabled)
        }
        .font(ModaTypography.caption)
    }
}

/// Back button plus a clickable path. A nil path is the first level.
struct BreadcrumbBar: View {
    let crumbs: [(name: String, path: String?)]
    let back: (() -> Void)?
    let open: (String?) -> Void

    var body: some View {
        HStack(spacing: 8) {
            if let back {
                Button(action: back) { Label(tr("返回", "Back"), systemImage: "chevron.left") }
                    .buttonStyle(ActionStyle(size: .small))
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(Array(crumbs.enumerated()), id: \.offset) { index, crumb in
                        if index > 0 {
                            Image(systemName: "chevron.right").font(.system(size: 9)).foregroundStyle(ModaTheme.textTertiary)
                        }
                        let isLast = index == crumbs.count - 1
                        Button(crumb.name) { open(crumb.path) }
                            .buttonStyle(.plain)
                            .fontWeight(isLast ? .semibold : .regular)
                            .foregroundStyle(isLast ? ModaTheme.textPrimary : ModaTheme.accentText)
                    }
                }
                .font(ModaTypography.caption)
            }
        }
    }
}
