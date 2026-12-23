import CleanCore
import ModaAppCore
import ModaDesign
import SwiftUI

/// 打开后的第一眼：能腾出多少，都在哪。
struct OverviewView: View {
    let model: CleanModel
    @State private var hovered: MapTile?
    @Environment(\.accessibilityReduceMotion) private var reducedMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headline
            if model.disk.total > 0 {
                DiskBar(disk: model.disk, found: model.found, freeing: model.selected.freed).padding(.top, 16)
            }
            if model.overview.isEmpty {
                ModaEmptyState(symbol: "sparkle.magnifyingglass", title: tr("正在查找", "Looking"), message: tr("找到一个，图上就多一块。", "The map fills in as items are found."))
                    .frame(maxHeight: .infinity)
            } else {
                SpaceMap(blocks: model.overview, model: model, titled: true, hovered: $hovered) { model.open($0) }
                    .padding(.horizontal, -3)
                    .padding(.top, 14)
                caption
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 34)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(alignment: .top) { PageWash(color: Verdict.safe.glow) }
    }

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

    /// 悬停说明放在固定的一行，不用浮层挡住别的块。
    private var caption: some View {
        HStack(spacing: 6) {
            if let tile = hovered {
                Image(systemName: tile.symbol).foregroundStyle(tile.verdict.color)
                Text(tile.title).fontWeight(.semibold).foregroundStyle(ModaTheme.ink)
                Text(Wording.size(tile.bytes)).monospacedDigit()
                if let item = tile.item { Text(Wording.subtitle(item)).truncationMode(.middle) }
            } else {
                Text(tr("面积就是能腾出的大小。实心会被清理，浅色先留着。点一块查看依据。", "Area is the space it frees. Solid will be cleaned, tinted stays. Click for details."))
            }
        }
        .font(.system(size: 11.5))
        .foregroundStyle(ModaTheme.quiet)
        .lineLimit(1)
        .frame(height: 30)
    }
}

/// 每一页顶部很淡的一层颜色，让人知道自己在哪类内容里。
struct PageWash: View {
    let color: Color

    var body: some View {
        LinearGradient(colors: [color.opacity(0.13), color.opacity(0)], startPoint: .top, endPoint: .bottom)
            .frame(height: 200)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}
