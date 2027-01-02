import CleanCore
import ModaAppCore
import ModaDesign
import SwiftUI

/// First view for both Dev & AI and Mac modes:
/// idle "Ready to Scan" landing, live scan progress with cancel, or proportional space overview.
struct OverviewView: View {
    let model: CleanModel
    @State private var hovered: MapTile?
    @State private var inventoryTab: SystemInventoryTab?
    @Environment(\.accessibilityReduceMotion) private var reducedMotion

    private var activeBlocks: [MapBlock] {
        model.mode == .mac ? model.macOverview : model.overview
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if model.scannedAt == nil && !model.scanning {
                idleLanding
            } else if model.scannedAt == nil && model.scanning && activeBlocks.isEmpty {
                scanningLanding
            } else if model.mode == .mac {
                macOverviewContent
            } else {
                devOverviewContent
            }
        }
        .padding(.horizontal, ModaSettingsLayout.contentInset)
        .padding(.top, ModaSettingsLayout.titleBarHeight)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .sheet(item: $inventoryTab) { SystemInventorySheet(model: model, initialTab: $0) }
        .onAppear {
            model.inventory.refreshIfNeeded(fullDiskAccess: model.access.granted)
        }
        .onChange(of: model.mode) { _, _ in
            model.inventory.refreshIfNeeded(fullDiskAccess: model.access.granted)
        }
    }

    @ViewBuilder private var swapReminderBanner: some View {
        if let swap = model.inventory.inventory?.advisor?.swap, swap.needsRestartReminder {
            ModaInlineBanner(
                tone: .warning,
                message: Wording.swapOverviewNotice(swap),
                symbol: "memorychip",
                actionTitle: tr("空间顾问", "Space Advisor"),
                onAction: { inventoryTab = .spaceAdvisor }
            )
            .padding(.top, 10)
        }
    }

    // MARK: - Idle Ready-to-Scan

    private var idleLanding: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                SymbolTile(
                    symbol: model.mode == .mac ? "laptopcomputer" : "hammer.circle",
                    color: ModaTheme.accentText,
                    size: ModaSettingsLayout.headingHeight
                )
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.mode == .mac ? tr("本机清理", "Mac Cleanup") : tr("AI 开发清理", "Dev & AI Cleanup"))
                        .font(ModaTypography.pageTitle)
                        .accessibilityAddTraits(.isHeader)
                    Text(
                        model.mode == .mac
                            ? tr("查找应用缓存、浏览器缓存、日志与大文件。", "Find app caches, browser caches, logs, and large old files.")
                            : tr("查找构建产物、开发缓存、工作树与 AI 临时目录。", "Find build output, caches, worktrees, and AI scratch folders.")
                    )
                    .font(ModaTypography.body)
                    .foregroundStyle(ModaTheme.quiet)
                }
                Spacer()
            }

            if model.disk.total > 0 {
                DiskBar(disk: model.disk, found: 0, freeing: 0, showPurgeableCaption: true)
                    .padding(.top, 18)
            }

            if model.mode == .devAI {
                SystemInventoryStrip(model: model) { inventoryTab = $0 }
                    .padding(.top, 12)
            }
            swapReminderBanner

            Spacer(minLength: 24)

            ModaSettingsCard(paddingHorizontal: 28, paddingVertical: 28) {
                VStack(spacing: 14) {
                    Image(systemName: model.mode == .mac ? "sparkles" : "sparkle.magnifyingglass")
                        .font(.system(size: 30, weight: .medium))
                        .foregroundStyle(ModaTheme.accentText)
                        .frame(width: 56, height: 56)
                        .background(ModaTheme.accentSubtle, in: RoundedRectangle(cornerRadius: ModaRadius.panel, style: .continuous))
                        .accessibilityHidden(true)

                    VStack(spacing: 6) {
                        Text(tr("准备就绪，开始扫描", "Ready to Scan"))
                            .font(.system(size: 18, weight: .semibold))
                        Text(
                            model.mode == .mac
                                ? tr("点击开始只读扫描。系统目录、应用数据和运行中的应用会被自动保护。", "Run a read-only scan on demand. System files, app data, and running apps stay protected.")
                                : tr("点击开始只读扫描。包含未保存改动的仓库会被自动拦下。", "Run a read-only scan on demand. Repositories with unsaved work are always held back.")
                        )
                        .font(ModaTypography.body)
                        .foregroundStyle(ModaTheme.quiet)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 440)
                    }

                    HStack(spacing: 10) {
                        Button(tr("开始扫描", "Start Scan")) { model.rescan() }
                            .buttonStyle(ActionStyle(prominent: true))
                        Button(tr("选择目录…", "Choose Folder…")) { model.page = .customFolder }
                            .buttonStyle(ActionStyle())
                    }
                    .padding(.top, 4)
                }
                .frame(maxWidth: .infinity)
            }

            Spacer(minLength: 24)
        }
    }

    private var scanningLanding: some View {
        VStack(alignment: .leading, spacing: 0) {
            if model.disk.total > 0 {
                DiskBar(disk: model.disk, found: 0, freeing: 0, showPurgeableCaption: true)
            }
            Spacer()
            ModaSettingsCard(paddingHorizontal: 28, paddingVertical: 28) {
                VStack(spacing: 14) {
                    ProgressView().controlSize(.large)
                    VStack(spacing: 4) {
                        Text(tr("正在扫描\(Wording.mode(model.mode))", "Scanning \(Wording.mode(model.mode))"))
                            .font(.system(size: 16, weight: .semibold))
                        Text(tr("已检查 \(model.stats.files.formatted()) 个文件 · \(model.stats.directories.formatted()) 个目录", "\(model.stats.files.formatted()) files · \(model.stats.directories.formatted()) folders checked"))
                            .font(ModaTypography.caption.monospacedDigit())
                            .foregroundStyle(ModaTheme.quiet)
                    }
                    Button(tr("取消", "Cancel")) { model.cancel() }
                        .buttonStyle(ActionStyle())
                }
                .frame(maxWidth: .infinity)
            }
            Spacer()
        }
    }

    // MARK: - Dev & AI Overview

    private var devOverviewContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            headline
            if model.disk.total > 0 {
                DiskBar(disk: model.disk, found: model.found, freeing: model.selected.freed, showPurgeableCaption: true).padding(.top, 16)
            }
            SystemInventoryStrip(model: model) { inventoryTab = $0 }
                .padding(.top, 12)
            swapReminderBanner
            if model.devTotalZombieCount > 0 {
                ModaInlineBanner(
                    tone: .warning,
                    message: tr(
                        "发现 \(model.devTotalZombieCount) 个已合入 / 僵尸工作树（\(Wording.size(model.devTotalZombieFreed))），工作区干净可安全清理。",
                        "\(model.devTotalZombieCount) clean merged / zombie worktree\(model.devTotalZombieCount == 1 ? "" : "s") (\(Wording.size(model.devTotalZombieFreed))) ready to review."
                    ),
                    actionTitle: tr("查看工作树", "View Worktrees"),
                    onAction: { model.openZombieWorktrees() }
                )
                .padding(.top, 10)
            }
            if model.overview.isEmpty {
                ModaEmptyState(symbol: "checkmark.circle", title: tr("很干净，没有发现可清理内容", "All clean"), message: tr("可以切换模式或扫描指定目录。", "Switch modes or scan a custom folder."))
                    .frame(maxHeight: .infinity)
            } else {
                SpaceMap(blocks: model.overview, model: model, titled: true, hovered: $hovered) { model.open($0) }
                    .padding(.horizontal, -3)
                    .padding(.top, 14)
                SpaceMapCaption(hovered: hovered, height: 30)
            }
        }
    }

    // MARK: - Mac Mode Overview

    private var macOverviewContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            headline
            if model.disk.total > 0 {
                DiskBar(disk: model.disk, found: model.found, freeing: model.selected.freed, showPurgeableCaption: true).padding(.top, 14)
            }
            swapReminderBanner

            HStack(spacing: 12) {
                summaryCard(
                    title: tr("系统垃圾", "System Junk"),
                    symbol: "sparkles",
                    verdict: .safe,
                    primary: Wording.size(model.macSafeJunkTotal),
                    detail: model.macTrashIssue != nil
                        ? tr("废纸篓未读全 · 查看详情", "Trash scan incomplete · Details")
                        : tr("共发现 \(model.macJunkSummary.count) 项 · 总计 \(Wording.size(model.macJunkSummary.freed))", "\(model.macJunkSummary.count) items · \(Wording.size(model.macJunkSummary.freed)) total")
                ) { model.page = .macJunk }

                summaryCard(
                    title: tr("大文件", "Large & Old"),
                    symbol: "doc.badge.clock",
                    verdict: .review,
                    primary: Wording.size(model.macLargeSummary.freed),
                    detail: tr("\(model.macLargeSummary.count) 个文件（≥ 50 MB）· 默认不选", "\(model.macLargeSummary.count) files (50 MB+) · unchecked by default")
                ) { model.page = .largeFiles }
            }
            .padding(.top, 14)

            if model.macOverview.isEmpty, model.macTrashIssue != nil {
                ModaEmptyState(
                    symbol: "trash",
                    title: tr("未能完整读取废纸篓", "Trash scan incomplete"),
                    actionTitle: tr("查看系统垃圾", "View System Junk"),
                    onAction: { model.page = .macJunk }
                )
                .frame(maxHeight: .infinity)
            } else if model.macOverview.isEmpty {
                ModaEmptyState(symbol: "checkmark.circle", title: tr("很干净，没有发现垃圾或大文件", "All clean"))
                    .frame(maxHeight: .infinity)
            } else {
                SpaceMap(blocks: model.macOverview, model: model, titled: true, hovered: $hovered) { model.open($0) }
                    .padding(.horizontal, -3)
                    .padding(.top, 14)
                SpaceMapCaption(hovered: hovered, height: 30)
            }
        }
    }

    private func summaryCard(
        title: String,
        symbol: String,
        verdict: Verdict,
        primary: String,
        detail: String,
        action: @escaping () -> Void
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: ModaRadius.card, style: .continuous)
        return Button(action: action) {
            HStack(spacing: 12) {
                SymbolTile(symbol: symbol, verdict: verdict, size: 36)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(ModaTheme.textPrimary)
                    Text(detail).font(.system(size: 11)).foregroundStyle(ModaTheme.quiet).lineLimit(1)
                }
                Spacer(minLength: 6)
                Text(primary)
                    .font(.system(size: 20, weight: .bold, design: .rounded).monospacedDigit())
                    .foregroundStyle(verdict.color)
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(ModaTheme.textTertiary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(ModaTheme.surfaceElevated, in: shape)
            .overlay(shape.strokeBorder(ModaTheme.separator, lineWidth: 0.75))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
    }

    // MARK: - Shared Header & Caption

    private var headline: some View {
        HStack(alignment: .lastTextBaseline, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                Text(tr("现在可以腾出", "Ready to free up")).font(.system(size: 13, weight: .medium)).foregroundStyle(ModaTheme.quiet)
                Text(Wording.size(model.selected.freed))
                    .font(.system(size: 44, weight: .bold, design: .rounded).monospacedDigit())
                    .foregroundStyle(Verdict.safe.color)
                    .contentTransition(reducedMotion ? .identity : .numericText())
                    .animation(reducedMotion ? nil : ModaMotion.quick, value: model.selected.freed)
                    .accessibilityAddTraits(.isHeader)
            }
            Spacer()
            if model.disk.total > 0 {
                HStack(spacing: 8) {
                    amount(tr("可用空间", "Free space"), model.disk.free, ModaTheme.ink)
                    Image(systemName: "arrow.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(ModaTheme.textTertiary).padding(.top, 14).accessibilityLabel(tr("清理后", "after cleaning"))
                    amount(tr("清理后", "After"), model.disk.free + model.selected.freed, Verdict.safe.color)
                }
            }
        }
    }

    private func amount(_ name: String, _ bytes: Int64, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(name).font(.system(size: 11.5)).foregroundStyle(ModaTheme.quiet)
            Text(Wording.size(bytes)).font(.system(size: 18, weight: .semibold, design: .rounded).monospacedDigit()).foregroundStyle(color)
        }
        .accessibilityElement(children: .combine)
    }
}
