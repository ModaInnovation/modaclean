import AppKit
import CleanCore
import ModaAppCore
import ModaDesign
import SwiftUI

enum SystemInventoryTab: String, CaseIterable, Identifiable {
    case docker
    case apfs

    var id: String { rawValue }

    var title: String {
        switch self {
        case .docker: tr("Docker", "Docker")
        case .apfs: tr("APFS 快照", "APFS Snapshots")
        }
    }
}

/// Compact read-only Docker & APFS snapshot overview strip shown in Dev & AI mode.
struct SystemInventoryStrip: View {
    let model: CleanModel
    let onOpen: (SystemInventoryTab) -> Void

    private var inv: SystemInventory? { model.inventory.inventory }
    private var loading: Bool { model.inventory.loading }

    var body: some View {
        HStack(spacing: 12) {
            card(
                title: tr("Docker 虚拟磁盘", "Docker Virtual Disk"),
                symbol: "shippingbox",
                primary: dockerPrimary,
                detail: dockerDetail
            ) { onOpen(.docker) }

            card(
                title: tr("APFS 本地快照", "APFS Local Snapshots"),
                symbol: "clock.arrow.circlepath",
                primary: apfsPrimary,
                detail: apfsDetail
            ) { onOpen(.apfs) }
        }
    }

    private var dockerPrimary: String {
        guard let docker = inv?.docker else {
            return loading ? "…" : "—"
        }
        switch docker.status {
        case .available:
            if docker.totalSizeBytes > 0 { return Wording.size(docker.totalSizeBytes) }
            if docker.totalVMDiskBytes > 0 { return Wording.size(docker.totalVMDiskBytes) }
            return Wording.size(0)
        case .daemonStopped:
            return docker.totalVMDiskBytes > 0
                ? Wording.size(docker.totalVMDiskBytes)
                : tr("未运行", "Stopped")
        case .notInstalled:
            return docker.totalVMDiskBytes > 0
                ? Wording.size(docker.totalVMDiskBytes)
                : tr("未安装", "Not installed")
        case .timedOut:
            return docker.totalVMDiskBytes > 0
                ? Wording.size(docker.totalVMDiskBytes)
                : tr("超时", "Timed out")
        case .error:
            return docker.totalVMDiskBytes > 0
                ? Wording.size(docker.totalVMDiskBytes)
                : tr("未读取", "Unavailable")
        }
    }

    private var dockerDetail: String {
        guard let docker = inv?.docker else {
            return loading
                ? tr("正在只读检查…", "Inspecting…")
                : tr("点击只读检查容器与磁盘占用", "Click to inspect read-only")
        }
        switch docker.status {
        case .available:
            if docker.totalReclaimableBytes > 0 {
                return tr(
                    "可回收 \(Wording.size(docker.totalReclaimableBytes)) · 查看明细",
                    "\(Wording.size(docker.totalReclaimableBytes)) reclaimable"
                )
            }
            if docker.totalVMDiskBytes > 0 {
                return tr(
                    "镜像磁盘 \(Wording.size(docker.totalVMDiskBytes)) · 查看明细",
                    "VM disk \(Wording.size(docker.totalVMDiskBytes))"
                )
            }
            return tr("已连接守护进程 · 点击查看明细", "Daemon connected · View details")
        case .daemonStopped:
            return docker.vmDisks.isEmpty
                ? tr("守护进程未运行 · 点击查看引导", "Daemon stopped · View guide")
                : tr("守护进程未运行 · 已读取镜像文件大小", "Daemon stopped · VM disk size shown")
        case .notInstalled:
            return docker.vmDisks.isEmpty
                ? tr("未检测到 Docker CLI", "Docker CLI not found")
                : tr("未检测到 Docker CLI · 保留有磁盘镜像", "CLI not found · VM disk present")
        case .timedOut:
            return tr("读取超时，未阻塞界面 · 点击重试", "Timed out safely · Click to retry")
        case .error:
            return tr("读取失败 · 点击查看详情", "Could not inspect · View details")
        }
    }

    private var apfsPrimary: String {
        guard let apfs = inv?.apfs else {
            return loading ? "…" : "—"
        }
        switch apfs.status {
        case .available:
            return tr("\(apfs.count) 个", "\(apfs.count)")
        case .timedOut:
            return tr("超时", "Timed out")
        case .unavailable:
            return tr("未读取", "Unavailable")
        }
    }

    private var apfsDetail: String {
        guard let apfs = inv?.apfs else {
            return loading
                ? tr("正在只读检查…", "Inspecting…")
                : tr("点击查看本地快照与系统数据说明", "Click to inspect local snapshots")
        }
        switch apfs.status {
        case .available:
            if apfs.count == 0 {
                return tr("当前没有本地快照", "No local snapshots")
            }
            if let newest = apfs.newestDate {
                return tr("最新 \(Wording.date(newest)) · 点击查看", "Latest \(Wording.date(newest)) · View")
            }
            return tr("可能计入「系统数据」 · 点击查看", "May count as System Data · View")
        case .timedOut:
            return tr("读取超时 · 点击重试", "Timed out · Click to retry")
        case .unavailable:
            return tr("无法读取快照列表 · 点击查看", "Could not list snapshots · View")
        }
    }

    private func card(
        title: String,
        symbol: String,
        primary: String,
        detail: String,
        action: @escaping () -> Void
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: ModaRadius.card, style: .continuous)
        return Button(action: action) {
            HStack(spacing: 12) {
                SymbolTile(symbol: symbol, color: ModaTheme.accentText, size: 34)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(ModaTheme.textPrimary)
                        .lineLimit(1)
                    Text(detail)
                        .font(.system(size: 11))
                        .foregroundStyle(ModaTheme.quiet)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer(minLength: 6)
                Text(primary)
                    .font(.system(size: 16, weight: .bold, design: .rounded).monospacedDigit())
                    .foregroundStyle(ModaTheme.accentText)
                    .lineLimit(1)
                    .fixedSize()
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(ModaTheme.textTertiary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(ModaTheme.surfaceElevated, in: shape)
            .overlay(shape.strokeBorder(ModaTheme.separator, lineWidth: 0.75))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title), \(primary), \(detail)")
    }
}

/// Read-only detail sheet for Docker storage / VM disks and APFS local snapshots.
struct SystemInventorySheet: View {
    let model: CleanModel
    @State private var tab: SystemInventoryTab
    @Environment(\.dismiss) private var dismiss

    init(model: CleanModel, initialTab: SystemInventoryTab) {
        self.model = model
        _tab = State(initialValue: initialTab)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(tr("虚拟磁盘与本地快照", "Virtual Disk & Local Snapshots"))
                        .font(.system(size: 17, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                    Text(tr("仅只读检查，不会自动清理。", "Read-only inspection. Never cleans automatically."))
                        .font(ModaTypography.caption)
                        .foregroundStyle(ModaTheme.quiet)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                ModaSegmentedPicker(
                    tr("盘点类型", "Inventory section"),
                    selection: $tab,
                    options: SystemInventoryTab.allCases,
                    label: \.title
                )
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if tab == .docker {
                        dockerContent
                    } else {
                        apfsContent
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 640)
            .scrollBounceBehavior(.basedOnSize)

            Rectangle().fill(ModaTheme.separator).frame(height: 0.75)

            HStack(spacing: 10) {
                if let scannedAt = model.inventory.inventory?.scannedAt {
                    Text(tr("上次检查 \(Wording.date(scannedAt))", "Checked \(Wording.date(scannedAt))"))
                        .font(ModaTypography.caption)
                        .foregroundStyle(ModaTheme.quiet)
                } else {
                    Text(tr("仅只读检查，不会自动清理 Docker 数据或删除快照。", "Read-only inspection. Never prunes Docker data or deletes snapshots automatically."))
                        .font(ModaTypography.caption)
                        .foregroundStyle(ModaTheme.quiet)
                        .lineLimit(1)
                }
                Spacer()
                Button {
                    model.inventory.refresh(fullDiskAccess: model.access.granted)
                } label: {
                    if model.inventory.loading {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text(tr("检查中…", "Checking…"))
                        }
                    } else {
                        Label(tr("重新检查", "Refresh"), systemImage: "arrow.clockwise")
                    }
                }
                .buttonStyle(ActionStyle())
                .disabled(model.inventory.loading)

                Button(tr("完成", "Done")) { dismiss() }
                    .buttonStyle(ActionStyle(prominent: true))
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 680)
        .foregroundStyle(ModaTheme.textPrimary)
        .background(ModaTheme.surfaceWindow)
        .tint(ModaTheme.accentFill)
        .onAppear {
            if model.inventory.inventory == nil && !model.inventory.loading && model.inventory.autoInspectEnabled {
                model.inventory.refresh(fullDiskAccess: model.access.granted)
            }
        }
    }

    // MARK: - Docker Tab

    @ViewBuilder private var dockerContent: some View {
        if model.inventory.loading && model.inventory.inventory == nil {
            ModaSettingsCard(paddingHorizontal: 14, paddingVertical: 18) {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(tr("正在读取 Docker 占用与虚拟磁盘大小…", "Inspecting Docker usage and VM disk files…"))
                        .font(ModaTypography.body)
                        .foregroundStyle(ModaTheme.quiet)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else if let docker = model.inventory.inventory?.docker {
            dockerStatusCard(docker)

            if docker.status == .available, let volumeBreakdown = docker.volumeBreakdown {
                dockerVolumeGuardCard(volumeBreakdown)
            }

            if docker.status == .available, let imageBreakdown = docker.imageBreakdown {
                dockerImageBreakdownCard(imageBreakdown)
            }

            if docker.status == .available && !docker.entries.isEmpty {
                dockerEntriesCard(docker.entries)
            }

            if !docker.vmDisks.isEmpty {
                dockerVMDisksCard(docker.vmDisks)
            }

            if docker.vmDisksNeedFullDiskAccess && !model.access.granted {
                ModaInlineBanner(
                    message: tr(
                        "开启「完全磁盘访问权限」后，可读取 Docker Desktop 与 OrbStack 虚拟磁盘文件大小。",
                        "Turn on Full Disk Access to read Docker Desktop and OrbStack VM disk file sizes."
                    ),
                    actionTitle: tr("打开权限设置", "Open Permissions"),
                    onAction: {
                        dismiss()
                        model.page = .general
                    }
                )
            }

            dockerCommandsCard
        } else {
            ModaSettingsCard(paddingHorizontal: 14, paddingVertical: 18) {
                Text(tr("点击右下角「重新检查」以只读方式读取 Docker 占用和虚拟磁盘文件。", "Click Refresh to inspect Docker storage and VM disk files read-only."))
                    .font(ModaTypography.body)
                    .foregroundStyle(ModaTheme.quiet)
            }
            dockerCommandsCard
        }
    }

    private func dockerStatusCard(_ docker: DockerInventory) -> some View {
        ModaSettingsCard(paddingHorizontal: 14, paddingVertical: 12) {
            HStack(spacing: 12) {
                SymbolTile(symbol: "shippingbox", color: ModaTheme.accentText, size: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text(Wording.dockerStatusTitle(docker.status))
                        .font(.system(size: 13.5, weight: .semibold))
                    Text(Wording.dockerStatusDetail(docker))
                        .font(ModaTypography.caption)
                        .foregroundStyle(ModaTheme.quiet)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                if docker.status == .available {
                    VStack(alignment: .trailing, spacing: 1) {
                        Text(Wording.size(docker.totalSizeBytes))
                            .font(.system(size: 16, weight: .bold, design: .rounded).monospacedDigit())
                        if docker.totalReclaimableBytes > 0 {
                            Text(tr("可回收 \(Wording.size(docker.totalReclaimableBytes))", "\(Wording.size(docker.totalReclaimableBytes)) reclaimable"))
                                .font(.system(size: 11).monospacedDigit())
                                .foregroundStyle(ModaTheme.accentText)
                        }
                    }
                }
            }
        }
    }

    private func dockerVolumeGuardCard(_ breakdown: DockerVolumeBreakdown) -> some View {
        let warningShape = RoundedRectangle(cornerRadius: ModaRadius.control, style: .continuous)
        return VStack(alignment: .leading, spacing: 6) {
            Text(tr("悬空数据卷安全护栏（docker volume ls -f dangling=true）", "Dangling Volume Safety Guard (docker volume ls -f dangling=true)"))
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(ModaTheme.textSecondary)
            ModaSettingsCard(paddingHorizontal: 12, paddingVertical: 8) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .center, spacing: 10) {
                        SymbolTile(symbol: "checkmark.shield", color: ModaTheme.accentText, size: 28)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(tr("匿名临时卷（64 位十六进制，安全可删）", "Anonymous Temporary Volumes (64-char hex, safe to remove)"))
                                .font(.system(size: 12.5, weight: .semibold))
                            Text(tr("严格匹配 ^[0-9a-f]{64}$，不含具名持久化卷。", "Matches ^[0-9a-f]{64}$ strictly; excludes named volumes."))
                                .font(.system(size: 11))
                                .foregroundStyle(ModaTheme.quiet)
                        }
                        Spacer(minLength: 8)
                        VStack(alignment: .trailing, spacing: 1) {
                            Text(tr("\(breakdown.anonymousCount) 个", "\(breakdown.anonymousCount)"))
                                .font(.system(size: 13.5, weight: .bold, design: .rounded).monospacedDigit())
                                .foregroundStyle(breakdown.anonymousCount > 0 ? ModaTheme.accentText : ModaTheme.quiet)
                            if breakdown.anonymousCount > 0 {
                                Text(Wording.dockerVolumeSize(breakdown.anonymousKnownSizeBytes, complete: breakdown.hasCompleteAnonymousSizes))
                                    .font(.system(size: 10.5).monospacedDigit())
                                    .foregroundStyle(ModaTheme.quiet)
                            }
                        }
                    }

                    if let command = breakdown.safeAnonymousCleanupCommand {
                        HStack(alignment: .top, spacing: 10) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(tr("仅删除匿名悬空卷（兼容 macOS）", "Remove anonymous dangling volumes only (macOS-portable)"))
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(ModaTheme.textSecondary)
                                Text(command)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(ModaTheme.textPrimary)
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 6)
                            Button(tr("拷贝", "Copy")) {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(command, forType: .string)
                                ModaHUD.shared.show(symbol: "checkmark.circle", message: tr("已拷贝命令", "Command copied"), tone: .success)
                            }
                            .buttonStyle(ActionStyle(size: .small))
                            .fixedSize()
                        }
                        .padding(9)
                        .background(ModaTheme.surfaceWell, in: warningShape)
                        .overlay(warningShape.strokeBorder(ModaTheme.separator, lineWidth: 0.75))
                    } else {
                        Text(tr("当前没有可清理的匿名悬空卷。", "No anonymous dangling volumes to remove."))
                            .font(.system(size: 11))
                            .foregroundStyle(ModaTheme.quiet)
                    }
                }
                .padding(.vertical, 2)

                ModaSettingsDivider()
                    .padding(.vertical, 4)

                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .center, spacing: 10) {
                        SymbolTile(
                            symbol: "shield.lefthalf.filled",
                            color: breakdown.namedProtectedCount > 0 ? Verdict.keep.color : ModaTheme.quiet,
                            size: 28
                        )
                        VStack(alignment: .leading, spacing: 1) {
                            Text(tr("具名数据卷（强制保护，已排除）", "Named Data Volumes (Force-Protected)"))
                                .font(.system(size: 12.5, weight: .semibold))
                            Text(
                                breakdown.namedProtectedCount > 0
                                    ? tr("未匹配 64 位十六进制，已自动排除。", "Does not match 64-char hex; excluded from cleanup.")
                                    : tr("当前没有具名悬空卷，规则始终强制保护具名卷。", "No named dangling volumes found; named volumes stay protected.")
                            )
                            .font(.system(size: 11))
                            .foregroundStyle(ModaTheme.quiet)
                        }
                        Spacer(minLength: 8)
                        VStack(alignment: .trailing, spacing: 1) {
                            Text(tr("\(breakdown.namedProtectedCount) 个", "\(breakdown.namedProtectedCount)"))
                                .font(.system(size: 13.5, weight: .bold, design: .rounded).monospacedDigit())
                                .foregroundStyle(breakdown.namedProtectedCount > 0 ? Verdict.keep.color : ModaTheme.quiet)
                            if breakdown.namedProtectedCount > 0 {
                                Text(Wording.dockerVolumeSize(breakdown.namedProtectedKnownSizeBytes, complete: breakdown.hasCompleteNamedSizes))
                                    .font(.system(size: 10.5).monospacedDigit())
                                    .foregroundStyle(ModaTheme.quiet)
                            }
                        }
                    }

                    if breakdown.namedProtectedCount > 0 {
                        Text(Wording.dockerNamedVolumePreview(breakdown.namedProtected))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(ModaTheme.textPrimary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 6)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(ModaTheme.surfaceWell, in: warningShape)
                            .overlay(warningShape.strokeBorder(ModaTheme.separator, lineWidth: 0.75))

                        HStack(alignment: .top, spacing: 7) {
                            Image(systemName: "exclamationmark.shield")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(Verdict.keep.color)
                                .accessibilityHidden(true)
                            Text(
                                tr(
                                    "具名数据卷已从匿名清理命令中强制排除。请勿直接执行 docker volume prune，否则可能误删本地数据库等持久化数据卷。",
                                    "Named data volumes are excluded from anonymous cleanup. Never run bare docker volume prune, which can destroy local databases and persistent volumes."
                                )
                            )
                            .font(.system(size: 11))
                            .foregroundStyle(ModaTheme.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(9)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Verdict.keep.glow.opacity(0.12), in: warningShape)
                        .overlay(warningShape.strokeBorder(Verdict.keep.color.opacity(0.32), lineWidth: 0.75))
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }

    private func dockerImageBreakdownCard(_ images: DockerImageBreakdown) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(tr("镜像使用分类（docker system df -v）", "Image Usage Breakdown (docker system df -v)"))
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(ModaTheme.textSecondary)
            ModaSettingsCard(paddingHorizontal: 12, paddingVertical: 6) {
                imageRow(
                    title: tr("活跃镜像", "Active images"),
                    detail: tr("正被现有容器使用", "Used by existing containers"),
                    count: images.activeCount,
                    bytes: images.activeSizeBytes,
                    color: ModaTheme.textSecondary
                )
                ModaSettingsDivider()
                imageRow(
                    title: tr("悬空无标签镜像 (<none>:<none>)", "Dangling untagged (<none>:<none>)"),
                    detail: tr("可由 docker image prune 清理", "Cleaned by docker image prune"),
                    count: images.danglingCount,
                    bytes: images.danglingSizeBytes,
                    color: images.danglingCount > 0 ? ModaTheme.accentText : ModaTheme.quiet
                )
                ModaSettingsDivider()
                imageRow(
                    title: tr("未使用带标签镜像", "Unused non-dangling tagged"),
                    detail: images.unusedTaggedSamples.isEmpty
                        ? tr("未被容器引用，清理前请先确认", "Not referenced by any container; review before removing")
                        : images.unusedTaggedSamples.joined(separator: ", "),
                    count: images.unusedTaggedCount,
                    bytes: images.unusedTaggedSizeBytes,
                    color: images.unusedTaggedCount > 0 ? Verdict.review.color : ModaTheme.quiet
                )
                ModaSettingsDivider()
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "info.circle")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(ModaTheme.quiet)
                        .accessibilityHidden(true)
                    Text(
                        tr(
                            "docker image prune 仅清理 <none>:<none> 悬空镜像；未使用的带标签镜像不会被其删除，请先确认不再需要后再执行 docker image rm <镜像> 或 docker image prune -a。",
                            "docker image prune only removes dangling <none>:<none> images. Review unused tagged images before running docker image rm <image> or docker image prune -a."
                        )
                    )
                    .font(.system(size: 11))
                    .foregroundStyle(ModaTheme.quiet)
                    .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 5)
            }
        }
    }

    private func imageRow(title: String, detail: String, count: Int, bytes: Int64, color: Color) -> some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundStyle(ModaTheme.quiet)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            Text(tr("\(count) 个", "\(count)"))
                .font(.system(size: 11.5).monospacedDigit())
                .foregroundStyle(color)
                .frame(width: 52, alignment: .trailing)
            Text(Wording.size(bytes))
                .font(.system(size: 12.5, weight: .semibold).monospacedDigit())
                .frame(width: 82, alignment: .trailing)
        }
        .frame(minHeight: 34)
    }

    private func dockerEntriesCard(_ entries: [DockerDFEntry]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(tr("数据分类（docker system df）", "Storage Breakdown (docker system df)"))
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(ModaTheme.textSecondary)
            ModaSettingsCard(paddingHorizontal: 12, paddingVertical: 4) {
                ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                    if index > 0 { ModaSettingsDivider() }
                    HStack(spacing: 10) {
                        Text(Wording.dockerCategory(entry.category))
                            .font(.system(size: 13, weight: .medium))
                            .frame(width: 118, alignment: .leading)
                        Text(tr("\(entry.activeCount)／\(entry.totalCount) 活跃", "\(entry.activeCount)/\(entry.totalCount) active"))
                            .font(.system(size: 11.5).monospacedDigit())
                            .foregroundStyle(ModaTheme.quiet)
                        Spacer(minLength: 8)
                        Text(Wording.size(entry.sizeBytes))
                            .font(.system(size: 12.5, weight: .semibold).monospacedDigit())
                            .frame(width: 78, alignment: .trailing)
                        Text(
                            entry.reclaimableBytes > 0
                                ? tr("可回收 \(Wording.size(entry.reclaimableBytes))", "\(Wording.size(entry.reclaimableBytes)) free")
                                : tr("无可回收", "0 reclaimable")
                        )
                        .font(.system(size: 11.5).monospacedDigit())
                        .foregroundStyle(entry.reclaimableBytes > 0 ? ModaTheme.accentText : ModaTheme.quiet)
                        .frame(width: 118, alignment: .trailing)
                    }
                    .frame(minHeight: 34)
                }
            }
        }
    }

    private func dockerVMDisksCard(_ disks: [DockerVMDisk]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(tr("虚拟磁盘文件", "VM Disk Files"))
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(ModaTheme.textSecondary)
            ModaSettingsCard(paddingHorizontal: 12, paddingVertical: 4) {
                ForEach(Array(disks.enumerated()), id: \.element.id) { index, disk in
                    if index > 0 { ModaSettingsDivider() }
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(disk.label)
                                .font(.system(size: 13, weight: .medium))
                            Text(Wording.path(disk.path))
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(ModaTheme.quiet)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(Wording.path(disk.path))
                        }
                        Spacer(minLength: 8)
                        VStack(alignment: .trailing, spacing: 1) {
                            Text(Wording.size(disk.allocatedBytes))
                                .font(.system(size: 12.5, weight: .semibold).monospacedDigit())
                            if disk.logicalBytes > disk.allocatedBytes {
                                Text(tr("上限 \(Wording.size(disk.logicalBytes))", "Max \(Wording.size(disk.logicalBytes))"))
                                    .font(.system(size: 10.5).monospacedDigit())
                                    .foregroundStyle(ModaTheme.quiet)
                            }
                        }
                        Button(tr("在访达中显示", "Show in Finder")) {
                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: disk.path)])
                        }
                        .buttonStyle(ActionStyle(size: .small))
                    }
                    .frame(minHeight: 42)
                }
            }
        }
    }

    private var dockerCommandsCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(tr("安全清理命令（仅拷贝，不自动执行）", "Safe Cleanup Commands (Copy Only)"))
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(ModaTheme.textSecondary)
            ModaSettingsCard(paddingHorizontal: 12, paddingVertical: 4) {
                commandRow("docker system df -v", tr("查看每个镜像、容器与数据卷的详细占用。", "Inspect detailed usage for images, containers, and volumes."))
                ModaSettingsDivider()
                commandRow("docker builder prune", tr("清理未使用的构建缓存，不影响运行中容器。", "Clean unused build cache without affecting running containers."))
                ModaSettingsDivider()
                commandRow("docker image prune", tr("仅移除悬空（dangling）的无标签镜像。", "Remove dangling untagged images only."))
                ModaSettingsDivider()
                commandRow("docker system prune", tr("清理已停止容器、未用网络与悬空镜像；默认不删数据卷。", "Prune stopped containers, unused networks, and dangling images. Volumes stay untouched."))
            }
        }
    }

    // MARK: - APFS Tab

    @ViewBuilder private var apfsContent: some View {
        if model.inventory.loading && model.inventory.inventory == nil {
            ModaSettingsCard(paddingHorizontal: 14, paddingVertical: 18) {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(tr("正在读取 APFS 本地快照…", "Inspecting APFS local snapshots…"))
                        .font(ModaTypography.body)
                        .foregroundStyle(ModaTheme.quiet)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else if let apfs = model.inventory.inventory?.apfs {
            apfsStatusCard(apfs)
            if apfs.status == .available {
                apfsListCard(apfs)
            }
            apfsCommandsCard(apfs)
        } else {
            ModaSettingsCard(paddingHorizontal: 14, paddingVertical: 18) {
                Text(tr("点击右下角「重新检查」以只读方式读取 APFS 本地快照。", "Click Refresh to inspect APFS local snapshots read-only."))
                    .font(ModaTypography.body)
                    .foregroundStyle(ModaTheme.quiet)
            }
            apfsCommandsCard(nil)
        }
    }

    private func apfsStatusCard(_ apfs: APFSSnapshotsInventory) -> some View {
        ModaSettingsCard(paddingHorizontal: 14, paddingVertical: 12) {
            HStack(spacing: 12) {
                SymbolTile(symbol: "clock.arrow.circlepath", color: ModaTheme.accentText, size: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text(apfsTitle(apfs))
                        .font(.system(size: 13.5, weight: .semibold))
                    Text(
                        tr(
                            "时间机器和系统更新会保留 APFS 本地快照，导致「系统数据」偏大。macOS 会在空间紧张时自动回收，也可按需在终端安全精简。",
                            "Time Machine and macOS updates keep APFS local snapshots that can inflate System Data. macOS reclaims them automatically when space runs low, or you can thin them manually."
                        )
                    )
                    .font(ModaTypography.caption)
                    .foregroundStyle(ModaTheme.quiet)
                    .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                if apfs.status == .available {
                    Text(tr("\(apfs.count) 个", "\(apfs.count)"))
                        .font(.system(size: 16, weight: .bold, design: .rounded).monospacedDigit())
                        .foregroundStyle(ModaTheme.accentText)
                        .fixedSize()
                }
            }
        }
    }

    private func apfsTitle(_ apfs: APFSSnapshotsInventory) -> String {
        switch apfs.status {
        case .available:
            if apfs.count == 0 { return tr("当前没有 APFS 本地快照", "No APFS local snapshots") }
            return tr("检测到 \(apfs.count) 个本地快照", "\(apfs.count) local snapshot\(apfs.count == 1 ? "" : "s") found")
        case .timedOut:
            return tr("读取 APFS 快照超时", "APFS snapshot check timed out")
        case .unavailable:
            return tr("无法读取 APFS 本地快照", "APFS snapshots unavailable")
        }
    }

    @ViewBuilder private func apfsListCard(_ apfs: APFSSnapshotsInventory) -> some View {
        if apfs.snapshots.isEmpty {
            ModaSettingsCard(paddingHorizontal: 14, paddingVertical: 14) {
                Text(tr("启动盘根目录目前没有本地快照。", "No local snapshots exist on the startup volume right now."))
                    .font(ModaTypography.caption)
                    .foregroundStyle(ModaTheme.quiet)
            }
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Text(tr("快照列表", "Snapshots"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(ModaTheme.textSecondary)
                ModaSettingsCard(paddingHorizontal: 12, paddingVertical: 4) {
                    ForEach(Array(apfs.snapshots.enumerated()), id: \.element.id) { index, snapshot in
                        if index > 0 { ModaSettingsDivider() }
                        HStack(spacing: 8) {
                            Text(snapshot.name)
                                .font(.system(size: 11.5, design: .monospaced))
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                            Spacer(minLength: 8)
                            Text(snapshot.isTimeMachine ? tr("时间机器", "Time Machine") : tr("系统", "System"))
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(ModaTheme.textSecondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(ModaTheme.surfaceWell, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                                .fixedSize()
                            if let date = snapshot.date {
                                Text(Wording.date(date))
                                    .font(.system(size: 11).monospacedDigit())
                                    .foregroundStyle(ModaTheme.quiet)
                                    .fixedSize()
                            }
                        }
                        .frame(minHeight: 32)
                    }
                }
            }
        }
    }

    private func apfsCommandsCard(_ apfs: APFSSnapshotsInventory?) -> some View {
        let token = apfs?.oldestDateToken ?? "YYYY-MM-DD-HHMMSS"
        return VStack(alignment: .leading, spacing: 6) {
            Text(tr("安全引导命令（仅拷贝，不自动删除）", "Guided Cleanup Commands (Copy Only)"))
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(ModaTheme.textSecondary)
            ModaSettingsCard(paddingHorizontal: 12, paddingVertical: 4) {
                commandRow("tmutil listlocalsnapshots /", tr("在终端重新列出当前启动盘的本地快照。", "List all local snapshots on the startup volume."))
                ModaSettingsDivider()
                commandRow("tmutil thinlocalsnapshots / 10000000000 4", tr("请求系统安全回收约 10 GB 的本地快照空间。", "Ask macOS to safely thin up to ~10 GB of local snapshots."))
                ModaSettingsDivider()
                commandRow("sudo tmutil deletelocalsnapshots \(token)", tr("仅删除指定时间点的时间机器快照（需要管理员密码）。", "Delete a single Time Machine snapshot by timestamp (requires admin password)."))
            }
        }
    }

    // MARK: - Shared Command Row

    private func commandRow(_ command: String, _ note: String) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(command)
                    .font(.system(size: 11.5, design: .monospaced))
                    .textSelection(.enabled)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(note)
                    .font(.system(size: 11))
                    .foregroundStyle(ModaTheme.quiet)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button(tr("拷贝", "Copy")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(command, forType: .string)
                ModaHUD.shared.show(symbol: "checkmark.circle", message: tr("已拷贝命令", "Command copied"), tone: .success)
            }
            .buttonStyle(ActionStyle(size: .small))
            .fixedSize()
        }
        .padding(.vertical, 6)
    }
}
