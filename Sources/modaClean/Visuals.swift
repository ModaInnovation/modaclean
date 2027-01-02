import AppKit
import CleanCore
import ModaAppCore
import ModaDesign
import SwiftUI

/// 颜色只表达「该怎么处理」，类型用图标区分。两种含义都用颜色时，色盲用户分不开，看着也乱。
/// 会被清理的用品牌靛蓝，和勾选框、主按钮是同一种含义。改动后须重新校验色觉差异和文字对比度。
extension Verdict {
    private static let reviewNSColor = ModaTheme.dynamicNSColor(
        name: "modaClean.review",
        light: NSColor(hex: 0xA8590B),
        dark: NSColor(hex: 0xF5B04A),
        lightHighContrast: NSColor(hex: 0x824100),
        darkHighContrast: NSColor(hex: 0xFFC766)
    )
    private static let keepNSColor = ModaTheme.dynamicNSColor(
        name: "modaClean.keep",
        light: NSColor(hex: 0xB0326B),
        dark: NSColor(hex: 0xFF93BC),
        lightHighContrast: NSColor(hex: 0x8A1C50),
        darkHighContrast: NSColor(hex: 0xFFB0CE)
    )
    private static let safeColorToken = Color(nsColor: ModaTheme.nsAccentText)
    private static let reviewColorToken = Color(nsColor: reviewNSColor)
    private static let keepColorToken = Color(nsColor: keepNSColor)
    private static let inUseColorToken = Color(nsColor: ModaTheme.nsQuiet)

    /// Cached dynamic text/icon color token for this verdict.
    var nsColor: NSColor {
        switch self {
        case .safe: ModaTheme.nsAccentText
        case .review: Self.reviewNSColor
        case .keep: Self.keepNSColor
        case .inUse: ModaTheme.nsQuiet
        }
    }

    var color: Color {
        switch self {
        case .safe: Self.safeColorToken
        case .review: Self.reviewColorToken
        case .keep: Self.keepColorToken
        case .inUse: Self.inUseColorToken
        }
    }

    /// 浅色块的底色。取更亮的同一色相，直接把深色调淡会发灰发脏。
    var glow: Color {
        switch self {
        case .safe: Color(nsColor: NSColor(hex: 0x6E78FF))
        case .review: Color(nsColor: NSColor(hex: 0xFFB03A))
        case .keep: Color(nsColor: NSColor(hex: 0xFF6FA5))
        case .inUse: Color(nsColor: NSColor(hex: 0x8B95AA))
        }
    }

    /// 实心块。depth 从 0 到 1，越大的块颜色越深，整片才有层次。
    func fill(_ depth: Double = 0.6) -> Color {
        let (deep, soft) = switch self {
        case .safe: (0x4650CF, 0x7E87F0)
        case .review: (0xA8590B, 0xC97A25)
        case .keep: (0xB0326B, 0xCF5E90)
        case .inUse: (0x5F6675, 0x858C9B)
        }
        return Color(nsColor: NSColor(hex: soft).blended(withFraction: depth, of: NSColor(hex: deep)) ?? NSColor(hex: deep))
    }
}

private extension NSColor {
    convenience init(hex: Int) {
        self.init(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: 1)
    }
}

/// 图标加浅色底，用在页头和列表里。
struct SymbolTile: View {
    let symbol: String
    let color: Color
    var glow: Color?
    var size: CGFloat = 28

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.46, weight: .semibold))
            .foregroundStyle(color)
            .frame(width: size, height: size)
            .background((glow ?? color).opacity(0.18), in: RoundedRectangle(cornerRadius: size * 0.27, style: .continuous))
            .accessibilityHidden(true)
    }

    init(symbol: String, color: Color, size: CGFloat = 28) {
        (self.symbol, self.color, self.size) = (symbol, color, size)
    }

    init(symbol: String, verdict: Verdict, size: CGFloat = 28) {
        (self.symbol, color, glow, self.size) = (symbol, verdict.color, verdict.glow, size)
    }
}

// MARK: - 面积图

/// 实心表示会被清理，浅色表示留着。勾选时图上立刻看得到变化。
struct SpaceMap: View {
    /// 总览按结论分区；单页只有一个区。
    let blocks: [MapBlock]
    let model: CleanModel
    /// 总览里每个区域带标题；单页里只有一种颜色，不需要。
    var titled = false
    @Binding var hovered: MapTile?
    let open: (MapTile) -> Void
    @Environment(\.accessibilityReduceMotion) private var reducedMotion

    private struct Placed: Identifiable {
        let tile: MapTile
        let frame: CGRect
        /// 0 到 1，越大的块颜色越深。
        let depth: Double
        let corners: RectangleCornerRadii
        var id: String { tile.id }
    }

    private struct TileSignature: Equatable {
        let id: String
        let bytes: Int64
        let verdict: Verdict
        let title: String
        let count: Int
    }

    private var tileSignatures: [TileSignature] {
        blocks.flatMap(\.tiles).map { TileSignature(id: $0.id, bytes: $0.bytes, verdict: $0.verdict, title: $0.title, count: $0.items.count) }
    }

    static func reconciledHover(_ current: MapTile?, in blocks: [MapBlock]) -> MapTile? {
        guard let current else { return nil }
        return blocks.flatMap(\.tiles).first { $0.id == current.id }
    }

    var body: some View {
        GeometryReader { space in
            let (areas, tiles) = place(space.size)
            ZStack(alignment: .topLeading) {
                if titled {
                    ForEach(areas, id: \.block.id) { area in
                        if area.frame.width > 90, area.header > 0 {
                            Label(area.block.displayTitle, systemImage: area.block.customSymbol ?? area.block.verdict.symbol)
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(area.block.verdict.color)
                                .lineLimit(1)
                                .frame(width: area.frame.width - 4, height: area.header, alignment: .leading)
                                .offset(x: area.frame.minX + 2, y: area.frame.minY)
                                .accessibilityHidden(true)
                        }
                    }
                }
                ForEach(tiles) { placed in
                    TileView(tile: placed.tile, depth: placed.depth, corners: placed.corners, on: model.isSelected(placed.tile), focused: placed.tile.item != nil && placed.tile.id == model.focused,
                             hovered: hovered?.id == placed.tile.id, size: placed.frame.size) { open(placed.tile) }
                        .frame(width: placed.frame.width, height: placed.frame.height)
                        .offset(x: placed.frame.minX, y: placed.frame.minY)
                        .transition(.opacity)
                }
            }
            .animation(reducedMotion ? nil : .smooth(duration: 0.35), value: tiles.map(\.frame))
            .frame(width: space.size.width, height: space.size.height, alignment: .topLeading)
            .contentShape(Rectangle())
            // 不能给每块挂 onHover：系统会按 offset 之前的位置算悬停区，所有块都叠在左上角，高亮就跑到别的块上。
            .onContinuousHover(coordinateSpace: .local) { phase in
                let tile: MapTile? = if case .active(let point) = phase { tiles.first { $0.frame.contains(point) }?.tile } else { nil }
                if hovered?.id != tile?.id || hovered?.bytes != tile?.bytes { hovered = tile }
            }
            .onChange(of: tileSignatures) { _, _ in
                hovered = Self.reconciledHover(hovered, in: blocks)
            }
            .onDisappear { hovered = nil }
        }
    }

    private func place(_ size: CGSize) -> ([(block: MapBlock, frame: CGRect, header: CGFloat)], [Placed]) {
        let regions = Treemap.layout(blocks.map { Double($0.bytes) }, in: CGRect(origin: .zero, size: size))
        var areas: [(block: MapBlock, frame: CGRect, header: CGFloat)] = [], tiles: [Placed] = []
        for (block, region) in zip(blocks, regions) {
            // 区域之间留得比块之间宽，不靠颜色也看得出分组。
            let frame = region.insetBy(dx: blocks.count > 1 ? 3 : 0, dy: blocks.count > 1 ? 3 : 0)
            let header: CGFloat = titled && frame.height > 70 ? 22 : 0
            areas.append((block, frame, header))
            let inner = CGRect(x: frame.minX, y: frame.minY + header, width: max(0, frame.width), height: max(0, frame.height - header))
            // 块一多，大圆角和宽缝会切出满屏缺口，看着很碎。越密就收得越小，只有整片区域的外角保持圆润。
            let radius = min(7, max(1.5, 80 / CGFloat(max(1, block.tiles.count)))), gap: CGFloat = radius > 4 ? 1 : 0.5
            for (tile, cell) in zip(block.tiles, Treemap.layout(block.tiles.map { Double($0.bytes) }, in: inner)) {
                let visible = cell.insetBy(dx: min(gap, cell.width / 4), dy: min(gap, cell.height / 4))
                if visible.width > 0.5, visible.height > 0.5 { tiles.append(Placed(tile: tile, frame: visible, depth: (Double(tile.bytes) / Double(max(1, block.tiles[0].bytes))).squareRoot(), corners: corners(of: cell, in: inner, radius))) }
            }
        }
        return (areas, tiles)
    }

    private func corners(of cell: CGRect, in region: CGRect, _ radius: CGFloat) -> RectangleCornerRadii {
        let left = cell.minX - region.minX < 0.5, right = region.maxX - cell.maxX < 0.5
        let top = cell.minY - region.minY < 0.5, bottom = region.maxY - cell.maxY < 0.5
        // 小块按自身大小收小，否则会变成药丸。
        let side = min(cell.width, cell.height)
        func corner(_ outer: Bool) -> CGFloat { outer ? min(9, side * 0.3) : min(radius, side * 0.14) }
        return RectangleCornerRadii(topLeading: corner(top && left), bottomLeading: corner(bottom && left), bottomTrailing: corner(bottom && right), topTrailing: corner(top && right))
    }
}

struct SpaceMapCaption: View {
    let hovered: MapTile?
    var hint: String = tr("面积就是能腾出的大小。实心会被清理，浅色先留着。点一块查看依据。", "Area is the space it frees. Solid will be cleaned, tinted stays. Click for details.")
    var showPath = false
    var height: CGFloat = 28
    var drillable: ((Item) -> Bool)? = nil

    var body: some View {
        HStack(spacing: 6) {
            if let tile = hovered {
                Image(systemName: tile.symbol).foregroundStyle(tile.verdict.color)
                Text(tile.title).fontWeight(.semibold).foregroundStyle(ModaTheme.ink).layoutPriority(1)
                Text(Wording.size(tile.bytes)).monospacedDigit().fixedSize().layoutPriority(2)
                if let item = tile.item {
                    Text(showPath ? Wording.path(item.path) : Wording.subtitle(item))
                        .truncationMode(.middle)
                    if drillable?(item) == true {
                        Spacer(minLength: 6)
                        Text(tr("点击进入", "Click to open"))
                            .foregroundStyle(ModaTheme.accentText)
                            .fixedSize()
                            .layoutPriority(1)
                    }
                }
            } else {
                Text(hint)
            }
        }
        .font(.system(size: 11.5))
        .foregroundStyle(ModaTheme.quiet)
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: height)
    }
}

private struct TileView: View {
    let tile: MapTile
    let depth: Double
    let corners: RectangleCornerRadii
    let on: Bool
    let focused: Bool
    let hovered: Bool
    let size: CGSize
    let action: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    var body: some View {
        let shape = UnevenRoundedRectangle(cornerRadii: corners, style: .continuous)
        let large = size.width > 150 && size.height > 84
        Button(action: action) {
            ZStack(alignment: .topLeading) {
                if on {
                    shape.fill(tile.verdict.fill(depth))
                } else {
                    shape.fill(tile.verdict.glow.opacity(0.10 + 0.12 * depth))
                }
                if hovered { shape.fill(on ? Color.white.opacity(0.10) : tile.verdict.glow.opacity(0.16)) }
                if focused || hovered { shape.strokeBorder(focused ? ModaTheme.ink : ModaTheme.ink.opacity(0.35), lineWidth: focused ? 2 : 1) }
            }
            // 文字放在叠层里，再长也不会把块撑大。
            .overlay {
                if size.width > 58, size.height > 32 {
                    label(large).padding(large ? 11 : 7)
                } else if min(size.width, size.height) > 30 {
                    tileIcon(pointSize: 11, whiteAlpha: 0.9)
                }
            }
            .clipShape(shape)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(tile.items.contains { $0.verdict != nil } ? "\(tile.title), \(Wording.size(tile.bytes)), \(tile.verdict.title)" : "\(tile.title), \(Wording.size(tile.bytes))")
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private var appearanceName: NSAppearance.Name {
        switch (colorScheme, colorSchemeContrast) {
        case (.dark, .increased): .accessibilityHighContrastDarkAqua
        case (.dark, _): .darkAqua
        case (_, .increased): .accessibilityHighContrastAqua
        default: .aqua
        }
    }

    private func resolvedIconNSColor(whiteAlpha: CGFloat = 1) -> NSColor {
        if on { return NSColor.white.withAlphaComponent(whiteAlpha) }
        let base = tile.verdict.nsColor
        var resolved = base
        NSAppearance(named: appearanceName)?.performAsCurrentDrawingAppearance {
            resolved = base.usingColorSpace(.sRGB) ?? base
        }
        return resolved
    }

    @ViewBuilder private func tileIcon(pointSize: CGFloat, whiteAlpha: CGFloat = 1) -> some View {
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .semibold, scale: .medium)
            .applying(NSImage.SymbolConfiguration(paletteColors: [resolvedIconNSColor(whiteAlpha: whiteAlpha)]))
        if let symbol = NSImage(systemSymbolName: tile.symbol, accessibilityDescription: nil)?.withSymbolConfiguration(config) {
            let _ = (symbol.isTemplate = false)
            Image(nsImage: symbol)
                .accessibilityHidden(true)
        } else {
            Image(systemName: tile.symbol)
                .symbolRenderingMode(.monochrome)
                .font(.system(size: pointSize, weight: .semibold))
                .foregroundStyle(on ? .white.opacity(whiteAlpha) : tile.verdict.color)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder private func label(_ large: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if size.height > 62 {
                tileIcon(pointSize: large ? 17 : 12)
                Spacer(minLength: 0)
            }
            Text(tile.title)
                .font(.system(size: large ? 14 : 11.5, weight: .semibold))
                .foregroundStyle(on ? .white : ModaTheme.ink)
                .lineLimit(1)
                .truncationMode(.middle)
            if size.height > 44 {
                Text(Wording.size(tile.bytes))
                    .font(.system(size: large ? 12.5 : 10.5).monospacedDigit())
                    .foregroundStyle(on ? .white : ModaTheme.ink)
                    .opacity(on ? 0.9 : 0.75)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }
}

// MARK: - 磁盘条

/// 整块磁盘的占用，以及清理后会变成什么样。
struct DiskBar: View {
    let disk: Disk
    let found: Int64
    let freeing: Int64
    var height: CGFloat = 16
    var showPurgeableCaption = false
    @Environment(\.accessibilityReduceMotion) private var reducedMotion

    private struct Part: Identifiable {
        let id: Int
        let name: String
        let bytes: Int64
        let color: Color
    }

    private var parts: [Part] {
        [
            Part(id: 0, name: tr("其他内容", "Everything else"), bytes: max(0, disk.total - disk.free - found), color: ModaTheme.textTertiary.opacity(0.45)),
            Part(id: 1, name: tr("找到但先留着", "Found, staying"), bytes: max(0, found - freeing), color: Verdict.review.glow.opacity(0.6)),
            Part(id: 2, name: tr("将腾出", "Freeing up"), bytes: freeing, color: Verdict.safe.fill()),
            Part(id: 3, name: tr("现在可用", "Free now"), bytes: disk.free, color: ModaTheme.well),
        ]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            GeometryReader { space in
                let shown = parts.filter { $0.bytes > 0 }
                let width = max(0, space.size.width - CGFloat(shown.count - 1) * 2)
                HStack(spacing: 2) {
                    ForEach(shown) { part in
                        Rectangle().fill(part.color).frame(width: max(4, width * CGFloat(part.bytes) / CGFloat(max(1, disk.total))))
                    }
                }
                .frame(width: space.size.width, alignment: .leading)
                .clipShape(RoundedRectangle(cornerRadius: height / 2.6, style: .continuous))
                .animation(reducedMotion ? nil : .smooth(duration: 0.35), value: freeing)
            }
            .frame(height: height)
            HStack(spacing: 12) {
                ForEach(parts) { part in
                    HStack(spacing: 5) {
                        RoundedRectangle(cornerRadius: 2.5, style: .continuous).fill(part.color).overlay(RoundedRectangle(cornerRadius: 2.5, style: .continuous).strokeBorder(ModaTheme.separator, lineWidth: 0.75)).frame(width: 9, height: 9)
                        Text(part.name).foregroundStyle(ModaTheme.quiet)
                        Text(Wording.size(part.bytes)).monospacedDigit()
                    }
                }
            }
            .font(.system(size: 11.5))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            if showPurgeableCaption, let caption = Wording.diskPurgeableCaption(disk) {
                HStack(spacing: 5) {
                    Image(systemName: "info.circle")
                        .font(.system(size: 11, weight: .medium))
                        .accessibilityHidden(true)
                    Text(caption)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .font(.system(size: 11.5).monospacedDigit())
                .foregroundStyle(ModaTheme.quiet)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// 列表里的相对大小，不用读数字也能一眼找到大头。
struct SizeBar: View {
    let share: Double
    let verdict: Verdict

    var body: some View {
        ZStack(alignment: .trailing) {
            Capsule().fill(ModaTheme.well)
            Capsule().fill(verdict.fill()).frame(width: max(3, 58 * min(1, share)))
        }
        .frame(width: 58, height: 4)
        .accessibilityHidden(true)
    }
}
