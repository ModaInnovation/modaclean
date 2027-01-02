import AppKit
import CleanCore
import ModaAppCore
import ModaDesign
import SwiftUI

/// Every installed app with its real footprint: the app, its caches, and its data.
struct AppsView: View {
    let model: CleanModel
    @Bindable var apps: AppsModel
    let searchTrigger: Int
    @State private var hovered: MapTile?
    @AppStorage("hideDiskAccessGuide") private var hideAccessHint = false
    @FocusState private var focus: Field?

    private enum Field { case list, search }
    /// The steps take the map’s place while the user is turning on access.
    private var guiding: Bool { model.access.asked && !model.access.granted && !hideAccessHint }

    var body: some View {
        VStack(spacing: 0) {
            header
            if apps.scanning {
                scanning
            } else if let result = apps.result {
                results(result)
            } else if let date = apps.restrictedScanDate {
                RestrictedScanView(model: model, date: date)
                beforeScan
            } else {
                ModaEmptyState(
                    symbol: "square.grid.3x3",
                    title: tr("看看每个应用实际占多少", "See what each app really takes up"),
                    message: tr("把应用本体、缓存和数据算在一起。扫描不会改动任何文件。", "Adds up the app, its caches, and its data. Scanning changes nothing."),
                    actionTitle: tr("开始扫描", "Start Scan"),
                    onAction: { model.rescan() }
                )
                .frame(maxHeight: .infinity)
                beforeScan
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onAppear {
            focus = .list
            AppIconCache.shared.prefetch(apps.visible.map(\.path))
        }
        .onChange(of: searchTrigger) { focus = .search }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            SymbolTile(symbol: "square.grid.3x3", color: ModaTheme.accentText, size: ModaSettingsLayout.headingHeight)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(tr("应用", "Apps")).font(ModaTypography.pageTitle).accessibilityAddTraits(.isHeader)
                    if apps.result != nil, !apps.scanning {
                        Text(Wording.size(apps.total))
                            .font(.system(size: 21, weight: .bold, design: .rounded).monospacedDigit())
                            .foregroundStyle(ModaTheme.accentText)
                    }
                }
                Text(tr("本体、缓存和数据加在一起，勾选可清理缓存。", "Select apps to clear caches."))
                    .font(ModaTypography.body)
                    .foregroundStyle(ModaTheme.quiet)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if apps.result != nil {
                SearchField(text: $apps.query, placeholder: tr("筛选应用", "Filter apps"), width: 152, onExit: { focus = .list })
                    .focused($focus, equals: .search)
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, ModaSettingsLayout.titleBarHeight)
        .padding(.bottom, 10)
    }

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
                Text(tr("正在统计每个应用", "Measuring your apps")).font(.system(size: 16, weight: .semibold))
                Text(tr("已检查 \(apps.stats.files.formatted()) 个文件", "\(apps.stats.files.formatted()) files checked"))
                    .font(ModaTypography.caption.monospacedDigit())
                    .foregroundStyle(ModaTheme.quiet)
            }
            Button(tr("取消", "Cancel")) { model.cancel() }.buttonStyle(ActionStyle())
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func results(_ result: AppsResult) -> some View {
        VStack(spacing: 0) {
            if apps.duplicateFamilyCount > 0 || apps.filter != .all {
                filterBar
            }
            VStack(alignment: .leading, spacing: 8) {
                if !result.fullDiskAccess && model.access.granted {
                    ModaInlineBanner(message: tr("上次扫描时权限有限，重新扫描可统计更多应用数据。", "The last scan had limited access. Rescan to include more app data."))
                } else if !result.fullDiskAccess, !hideAccessHint {
                    ModaSettingsCard(paddingHorizontal: 12, paddingVertical: 2) { DiskAccessGuide(model: model) { hideAccessHint = true } }
                }
                if !guiding, apps.filter == .all, apps.map.first.map({ $0.tiles.count > 1 }) == true {
                    VStack(alignment: .leading, spacing: 0) {
                        SpaceMap(blocks: apps.map, model: model, hovered: $hovered) { tile in
                            model.open(tile)
                            focus = .list
                        }
                        .frame(height: 138)
                        SpaceMapCaption(hovered: hovered, hint: tr("悬停查看大小，点一块查看这个应用。", "Hover for size. Click a tile to see that app."), showPath: true)
                    }
                }
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 6)
            Rectangle().fill(ModaTheme.separator).frame(height: 0.75)
            list(result)
        }
    }

    private var filterBar: some View {
        HStack(spacing: 8) {
            ModaSegmentedPicker(
                tr("应用筛选", "App filter"),
                selection: $apps.filter,
                options: AppsFilter.allCases,
                label: { filter in
                    switch filter {
                    case .all:
                        tr("全部应用", "All Apps")
                    case .multiVersion:
                        tr("多版本重复 (\(apps.duplicateFamilyCount))", "Multi-Version (\(apps.duplicateFamilyCount))")
                    }
                }
            )
            .controlSize(.small)
            if apps.filter == .multiVersion {
                Text(tr("按最近使用时间排序（保护在用旧版）", "Ranked by last used date (protects active older copies)"))
                    .font(ModaTypography.caption)
                    .foregroundStyle(ModaTheme.quiet)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
        }
        .padding(.horizontal, 18)
        .padding(.bottom, 8)
    }

    private func list(_ result: AppsResult) -> some View {
        let largest = max(1, apps.visible.map(\.size).max() ?? 1)
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: apps.filter == .multiVersion ? .sectionHeaders : []) {
                    if apps.filter == .multiVersion {
                        ForEach(apps.visibleFamilies) { family in
                            Section {
                                ForEach(family.apps) { app in
                                    appRow(app, largest: largest, family: family)
                                }
                            } header: {
                                FamilyGroupHeader(family: family)
                            }
                        }
                    } else {
                        ForEach(apps.visible) { app in
                            appRow(app, largest: largest, family: apps.family(for: app))
                        }
                        if apps.showsUnclaimed {
                            UnclaimedRow(count: result.unclaimed.count, bytes: apps.unclaimedSize, focused: model.focused == AppsModel.unclaimed) {
                                model.focused = AppsModel.unclaimed
                                focus = .list
                            }
                            .id(AppsModel.unclaimed)
                        }
                    }
                }
                .padding(.vertical, 6)
                if apps.visible.isEmpty {
                    ModaEmptyState(symbol: "magnifyingglass", title: tr("没有匹配的应用", "No matching apps")).padding(.top, 50)
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .focusable()
            .focusEffectDisabled()
            .focused($focus, equals: .list)
            .onKeyPress(.upArrow) { model.move(-1); return .handled }
            .onKeyPress(.downArrow) { model.move(1); return .handled }
            .onKeyPress(.space) {
                guard let app = apps.visible.first(where: { $0.path == model.focused }), check(app) != nil else { return .ignored }
                toggle(app)
                return .handled
            }
            .onKeyPress(.return) {
                guard let item = model.focusedItem else { return .ignored }
                reveal(item)
                return .handled
            }
            .onChange(of: model.focused) { _, path in if let path { proxy.scrollTo(path) } }
            .onAppear { AppIconCache.shared.prefetch(apps.visible.map(\.path)) }
            .onChange(of: apps.visible.map(\.path)) { _, paths in AppIconCache.shared.prefetch(paths) }
        }
    }

    /// Nil when the app has no caches that can go right now. Caches that need a closer look are only picked one by one.
    private func check(_ app: InstalledApp) -> CheckMark.State? {
        let safe = app.caches.filter { $0.verdict == .safe }
        let picked = app.caches.filter(model.isSelected)
        guard !safe.isEmpty || !picked.isEmpty else { return nil }
        return picked.isEmpty ? .off : safe.allSatisfy(model.isSelected) ? .on : .mixed
    }

    private func appRow(_ app: InstalledApp, largest: Int64, family: AppVersionFamily?) -> some View {
        let badge: AppRow.Badge? = {
            guard let family else { return nil }
            if family.mostRecentlyUsedPath == app.path {
                return .mostRecentlyUsed
            }
            if family.hasActiveUsageLeader {
                return app.lastUsed == nil ? .duplicateUnused : .duplicateOlder
            }
            return .multiVersion
        }()
        return AppRow(
            app: app,
            share: Double(app.size) / Double(largest),
            check: check(app),
            badge: badge,
            focused: model.focused == app.path,
            toggle: { toggle(app) },
            focus: { model.focused = app.path; focus = .list }
        )
        .id(app.path)
    }

    private func toggle(_ app: InstalledApp) {
        if check(app) == .on { model.set(app.caches, false) } else { model.set(app.caches.filter { $0.verdict == .safe }, true) }
    }
}

private struct FamilyGroupHeader: View {
    let family: AppVersionFamily

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "square.stack.3d.up")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(ModaTheme.accentText)
                .accessibilityHidden(true)
            Text(family.displayName)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(ModaTheme.textPrimary)
            Text(tr("\(family.apps.count) 个版本", "\(family.apps.count) versions"))
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(ModaTheme.quiet)
            Spacer()
            Text(Wording.size(family.totalBytes))
                .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                .foregroundStyle(ModaTheme.textSecondary)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 6)
        .background(ModaTheme.surfaceWindow.opacity(0.96))
        .overlay(alignment: .bottom) {
            Rectangle().fill(ModaTheme.separator).frame(height: 0.5)
        }
    }
}

struct AppIcon: View {
    let path: String
    let size: CGFloat
    @State private var image: NSImage?

    var body: some View {
        let shown = image ?? AppIconCache.shared.peek(path)
        SwiftUI.Group {
            if let shown {
                Image(nsImage: shown).resizable().scaledToFit()
            } else {
                Color.clear
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
        .task(id: path) {
            image = await AppIconCache.shared.image(for: path)
        }
    }
}

private struct AppRow: View {
    enum Badge {
        case mostRecentlyUsed
        case duplicateUnused
        case duplicateOlder
        case multiVersion
    }

    let app: InstalledApp
    let share: Double
    let check: CheckMark.State?
    let badge: Badge?
    let focused: Bool
    let toggle: () -> Void
    let focus: () -> Void
    @State private var hovered = false

    private var parts: String {
        let common = app.caches.reduce(Int64(0)) { app.shared.contains($1.path) ? $0 + $1.size : $0 }
        let lastUsedText: String? = {
            if let lastUsed = app.lastUsed {
                return Wording.lastUsedSummary(lastUsed)
            }
            if badge == .duplicateUnused {
                return Wording.lastUsedSummary(nil, neverOpened: true)
            }
            return nil
        }()
        return [
            tr("本体 \(Wording.size(app.body.size))", "App \(Wording.size(app.body.size))"),
            app.cacheSize > 0 ? tr("缓存 \(Wording.size(app.cacheSize))", "Caches \(Wording.size(app.cacheSize))") : nil,
            common > 0 ? tr("共用 \(Wording.size(common))", "Shared \(Wording.size(common))") : nil,
            app.dataSize > 0 ? tr("数据 \(Wording.size(app.dataSize))", "Data \(Wording.size(app.dataSize))") : nil,
            lastUsedText,
        ].compactMap { $0 }.joined(separator: " · ")
    }

    @ViewBuilder private var badgePill: some View {
        switch badge {
        case .mostRecentlyUsed:
            pill(tr("最近使用", "Most recently used"), color: Verdict.safe.color, glow: Verdict.safe.glow)
        case .duplicateUnused:
            pill(tr("多版本 · 未打开", "Duplicate · Never opened"), color: Verdict.review.color, glow: Verdict.review.glow)
        case .duplicateOlder:
            pill(tr("多版本 · 较少使用", "Duplicate · Older use"), color: Verdict.review.color, glow: Verdict.review.glow)
        case .multiVersion:
            pill(tr("多版本", "Multi-version"), color: ModaTheme.textSecondary, glow: ModaTheme.textTertiary)
        case nil:
            EmptyView()
        }
    }

    private func pill(_ text: String, color: Color, glow: Color) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 5.5)
            .padding(.vertical, 1.5)
            .background(glow.opacity(0.16), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            .lineLimit(1)
            .fixedSize()
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: ModaRadius.control, style: .continuous)
        HStack(spacing: 8) {
            if let check {
                CheckMark(state: check, label: tr("清理\(app.name)的缓存", "Clean \(app.name)’s caches"), action: toggle)
            } else {
                Color.clear.frame(width: 16, height: 16)
            }
            AppIcon(path: app.path, size: 30).padding(.leading, 2)
            VStack(alignment: .leading, spacing: 1.5) {
                HStack(spacing: 6) {
                    Text(app.name).font(.system(size: 13, weight: .medium)).lineLimit(1).truncationMode(.middle)
                    badgePill
                    if app.officialUninstaller != nil {
                        Image(systemName: "wrench.and.screwdriver")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(Verdict.review.color)
                            .accessibilityLabel(tr("建议使用官方卸载器", "Official uninstaller recommended"))
                    }
                }
                Text(parts).font(.system(size: 11).monospacedDigit()).foregroundStyle(ModaTheme.quiet).lineLimit(1).truncationMode(.tail)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 5) {
                Text(Wording.size(app.size) + (app.incomplete ? "+" : "")).font(.system(size: 12.5, weight: .medium).monospacedDigit())
                    .accessibilityLabel(app.incomplete ? tr("至少 \(Wording.size(app.size))", "At least \(Wording.size(app.size))") : Wording.size(app.size))
                SizeBar(share: share, verdict: .safe)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 48)
        .background(focused ? ModaTheme.selectedFill : hovered ? ModaTheme.well : .clear, in: shape)
        .contentShape(shape)
        .padding(.horizontal, 8)
        .onHover { hovered = $0 }
        .onTapGesture(perform: focus)
        .contextMenu {
            Button(tr("在访达中显示", "Show in Finder")) { reveal(app.body) }
            Button(tr("拷贝路径", "Copy path")) { copyPath(app.body) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default, focus)
        .accessibilityAction(named: Text(tr("选中或取消", "Toggle selection"))) { if check != nil { toggle() } }
    }
}

private struct UnclaimedRow: View {
    let count: Int
    let bytes: Int64
    let focused: Bool
    let action: () -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: ModaRadius.control, style: .continuous)
        Button(action: action) {
            HStack(spacing: 8) {
                Color.clear.frame(width: 16, height: 16)
                SymbolTile(symbol: "questionmark.folder", verdict: .inUse, size: 28).padding(.leading, 3)
                VStack(alignment: .leading, spacing: 1) {
                    Text(tr("未归属", "Not matched to an app")).font(.system(size: 13, weight: .medium))
                    Text(tr("\(count) 个目录，没算进上面的总数", "\(count) folder\(count == 1 ? "" : "s"), not in the total above")).font(.system(size: 11.5)).foregroundStyle(ModaTheme.quiet)
                }
                Spacer(minLength: 8)
                Text(Wording.size(bytes)).font(.system(size: 12.5, weight: .medium).monospacedDigit())
            }
            .padding(.horizontal, 10)
            .frame(height: 46)
            .background(focused ? ModaTheme.selectedFill : .clear, in: shape)
            .contentShape(shape)
            .padding(.horizontal, 8)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(focused ? .isSelected : [])
    }
}

// MARK: - Inspector

struct AppDetail: View {
    let model: CleanModel
    let uninstall: (InstalledApp) -> Void

    var body: some View {
        SwiftUI.Group {
            if model.focused == AppsModel.unclaimed, let result = model.apps.result {
                page {
                    VStack(alignment: .leading, spacing: 5) {
                        SymbolTile(symbol: "questionmark.folder", verdict: .inUse, size: 44).padding(.bottom, 5)
                        Text(tr("未归属", "Not matched to an app")).font(.system(size: 16, weight: .semibold))
                        Text(tr("可能来自命令行工具、系统组件或已经删掉的应用。拿不准，所以只能查看。", "These may come from command-line tools, macOS, or apps you’ve removed. We can’t be sure, so they’re view only."))
                            .font(ModaTypography.caption).foregroundStyle(ModaTheme.quiet).fixedSize(horizontal: false, vertical: true)
                    }
                    section(tr("目录", "Folders"), model.apps.unclaimedSize, result.unclaimed)
                }
            } else if let app = model.apps.visible.first(where: { $0.path == model.focused }) {
                page { detail(app) }
            } else {
                VStack(spacing: 6) {
                    Text(tr("选一个应用查看详情", "Pick an app for details")).font(ModaTypography.body)
                    Text(tr("↑ ↓ 移动，空格选中缓存", "↑ ↓ to move, Space to select caches")).font(.system(size: 11)).multilineTextAlignment(.center)
                }
                .foregroundStyle(ModaTheme.quiet)
                .padding(20)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ModaTheme.surfaceWindow)
    }

    private func page(@ViewBuilder _ content: () -> some View) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16, content: content)
                .padding(.horizontal, 16)
                .padding(.top, ModaSettingsLayout.titleBarHeight)
                .padding(.bottom, 16)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    @ViewBuilder private func detail(_ app: InstalledApp) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            AppIcon(path: app.path, size: 52).padding(.bottom, 4)
            Text(app.name).font(.system(size: 16, weight: .semibold)).fixedSize(horizontal: false, vertical: true)
            if let version = app.version { Text(tr("版本 \(version)", "Version \(version)")).font(.system(size: 11.5)).foregroundStyle(ModaTheme.quiet) }
            Text(Wording.lastUsedSummary(app.lastUsed, neverOpened: model.apps.family(for: app)?.hasActiveUsageLeader == true && app.lastUsed == nil))
                .font(.system(size: 11.5))
                .foregroundStyle(app.lastUsed != nil ? ModaTheme.textSecondary : ModaTheme.quiet)
            Text(app.bundleID).font(.system(size: 11, design: .monospaced)).foregroundStyle(ModaTheme.quiet).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
        if let family = model.apps.family(for: app) {
            multiVersionCard(family, current: app)
        }
        if let advice = app.officialUninstaller {
            officialUninstallerCard(advice)
        }
        if app.showsIMMediaGuidance, let imKind = app.imMediaKind {
            imGuidanceCard(imKind)
        }
        section(tr("本体", "App"), app.body.size, [app.body])
        if !app.caches.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                section(tr("缓存与日志", "Caches and logs"), app.cacheSize, app.caches, shared: app.shared)
                if app.caches.contains(where: { $0.verdict == .inUse }) {
                    hint(tr("应用正在运行，退出后重新扫描才能清理缓存。", "The app is running. Quit it and scan again to clean its caches."))
                }
            }
        }
        let counted = app.data.filter { $0.reasons != [.notCounted] }, missing = app.data.count - counted.count
        if !app.data.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                section(tr("数据", "Data"), app.dataSize, counted, shared: app.shared)
                if missing > 0 {
                    hint(tr("另有 \(missing) 个位置没有读取权限，未统计。", "\(missing) more location\(missing == 1 ? "" : "s") can’t be read and \(missing == 1 ? "isn’t" : "aren’t") counted."))
                    if !model.access.granted {
                        Button(tr("去打开权限", "Turn on access")) { model.access.openSettings(from: model.page) }.buttonStyle(ActionStyle(size: .small))
                    }
                }
                hint(tr("数据里可能有设置、登录状态和聊天记录，只在卸载时由你选择要不要移走。", "Data can include settings, sign-ins, and messages. It only goes if you choose it when uninstalling."))
            }
        }
        VStack(alignment: .leading, spacing: 8) {
            if app.canUninstall {
                Button(tr("卸载…", "Uninstall…")) { uninstall(app) }
                    .buttonStyle(ActionStyle(destructive: true))
                    .disabled(model.working || model.scanning)
            } else if app.needsAdmin {
                hint(tr("卸载这个应用需要管理员密码。请在访达中把它移到废纸篓。", "Removing this app takes an administrator password. Move it to the Trash in Finder."))
            }
            HStack(spacing: 8) {
                Button(tr("在访达中显示", "Show in Finder")) { reveal(app.body) }
                Button(tr("拷贝路径", "Copy path")) { copyPath(app.body) }
            }
            .buttonStyle(ActionStyle(size: .small))
        }
    }

    private func multiVersionCard(_ family: AppVersionFamily, current: InstalledApp) -> some View {
        let shape = RoundedRectangle(cornerRadius: ModaRadius.card, style: .continuous)
        return VStack(alignment: .leading, spacing: 7) {
            Label(
                tr("检测到 \(family.apps.count) 个版本（按最近使用排序）", "\(family.apps.count) versions installed (ranked by last used)"),
                systemImage: "square.stack.3d.up"
            )
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(ModaTheme.accentText)

            ForEach(family.apps) { member in
                let isLeader = family.mostRecentlyUsedPath == member.path
                let isCurrent = member.path == current.path
                Button {
                    model.focused = member.path
                } label: {
                    HStack(alignment: .center, spacing: 6) {
                        VStack(alignment: .leading, spacing: 1.5) {
                            HStack(spacing: 5) {
                                Text(member.name)
                                    .font(.system(size: 11.5, weight: isCurrent ? .semibold : .medium))
                                    .foregroundStyle(ModaTheme.textPrimary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Spacer(minLength: 2)
                                if isLeader {
                                    Text(tr("最近使用", "Most recent"))
                                        .font(.system(size: 9.5, weight: .semibold))
                                        .foregroundStyle(Verdict.safe.color)
                                        .padding(.horizontal, 4.5)
                                        .padding(.vertical, 1.5)
                                        .background(Verdict.safe.glow.opacity(0.16), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                                        .fixedSize()
                                } else if family.hasActiveUsageLeader {
                                    Text(member.lastUsed == nil ? tr("未打开", "Unused") : tr("较旧", "Older"))
                                        .font(.system(size: 9.5, weight: .semibold))
                                        .foregroundStyle(Verdict.review.color)
                                        .padding(.horizontal, 4.5)
                                        .padding(.vertical, 1.5)
                                        .background(Verdict.review.glow.opacity(0.16), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                                        .fixedSize()
                                }
                            }
                            Text(Wording.lastUsedSummary(member.lastUsed, neverOpened: family.hasActiveUsageLeader && member.lastUsed == nil))
                                .font(.system(size: 10))
                                .foregroundStyle(isLeader ? Verdict.safe.color : ModaTheme.quiet)
                                .lineLimit(1)
                        }
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 5)
                    .background(isCurrent ? ModaTheme.selectedFill : ModaTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: ModaRadius.control, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ModaTheme.accentSubtle.opacity(0.45), in: shape)
        .overlay(shape.strokeBorder(ModaTheme.accentText.opacity(0.25), lineWidth: 0.75))
    }

    private func officialUninstallerCard(_ advice: OfficialUninstallerAdvice) -> some View {
        let shape = RoundedRectangle(cornerRadius: ModaRadius.card, style: .continuous)
        return VStack(alignment: .leading, spacing: 6) {
            Label(Wording.officialUninstallerTitle(advice), systemImage: "wrench.and.screwdriver")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Verdict.review.color)
            Text(Wording.officialUninstallerDetail(advice))
                .font(.system(size: 11))
                .foregroundStyle(ModaTheme.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
            if let uninstallerPath = advice.uninstallerPath {
                Button(tr("在访达中显示卸载器", "Show Uninstaller in Finder")) {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: uninstallerPath)])
                }
                .buttonStyle(ActionStyle(size: .small))
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Verdict.review.glow.opacity(0.12), in: shape)
        .overlay(shape.strokeBorder(Verdict.review.color.opacity(0.32), lineWidth: 0.75))
    }

    private func imGuidanceCard(_ kind: IMMediaAppKind) -> some View {
        let shape = RoundedRectangle(cornerRadius: ModaRadius.card, style: .continuous)
        return VStack(alignment: .leading, spacing: 5) {
            Label(tr("内置媒体缓存清理引导", "Built-in Media Cleanup Guide"), systemImage: "bubble.left.and.bubble.right")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(ModaTheme.accentText)
            Text(Wording.imBuiltinPath(kind))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(ModaTheme.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
            Text(Wording.imGuidanceNote(kind))
                .font(.system(size: 10.5))
                .foregroundStyle(ModaTheme.quiet)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ModaTheme.surfaceElevated, in: shape)
        .overlay(shape.strokeBorder(ModaTheme.separator, lineWidth: 0.75))
    }

    private func hint(_ text: String) -> some View {
        Text(text).font(.system(size: 11.5)).foregroundStyle(ModaTheme.quiet).fixedSize(horizontal: false, vertical: true)
    }

    private func section(_ title: String, _ bytes: Int64, _ items: [Item], shared: Set<String> = []) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).font(.system(size: 12, weight: .semibold))
                Spacer()
                Text(Wording.size(bytes)).font(.system(size: 12, weight: .semibold).monospacedDigit())
            }
            ForEach(items, id: \.path) { item in
                HStack(spacing: 6) {
                    if model.canSelect(item) {
                        CheckMark(state: model.isSelected(item) ? .on : .off, label: item.label) { model.toggle(item) }
                    }
                    Text(shared.contains(item.path) ? tr("\(place(item)) · 与其他版本共用", "\(place(item)) · shared") : place(item))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(Wording.path(item.path))
                    Spacer(minLength: 6)
                    Text(item.reasons == [.notCounted] ? tr("未统计", "Not counted") : Wording.size(item.size)).monospacedDigit().fixedSize()
                }
                .font(.system(size: 11.5))
                .foregroundStyle(ModaTheme.quiet)
                .frame(minHeight: 20)
                .contextMenu {
                    Button(tr("在访达中显示", "Show in Finder")) { reveal(item) }
                    Button(tr("拷贝路径", "Copy path")) { copyPath(item) }
                }
            }
        }
    }

    private func place(_ item: Item) -> String { Wording.place(item.path) }
}
