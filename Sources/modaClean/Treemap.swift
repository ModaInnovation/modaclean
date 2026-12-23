import CoreGraphics

/// 面积图布局：面积严格按数值，尽量让每一块接近正方形，方便比较大小。
enum Treemap {
    /// 数值须从大到小排好。
    static func layout(_ values: [Double], in bounds: CGRect) -> [CGRect] {
        let total = values.reduce(0, +)
        guard total > 0, bounds.width > 0, bounds.height > 0 else { return values.map { _ in .zero } }
        let scale = bounds.width * bounds.height / total
        var areas = values.map { max($0, 0) * scale }[...]
        var rest = bounds, frames: [CGRect] = []
        while !areas.isEmpty {
            let side = min(rest.width, rest.height)
            guard side > 0 else { frames += areas.map { _ in .zero }; break }
            var row = 1, sum = areas.first!
            while row < areas.count {
                let next = areas[areas.startIndex + row]
                if worst(sum, areas.first!, areas[areas.startIndex + row - 1], side) < worst(sum + next, areas.first!, next, side) { break }
                sum += next
                row += 1
            }
            let thickness = sum / side, wide = rest.width >= rest.height
            var offset: CGFloat = 0
            for area in areas.prefix(row) {
                let length = thickness > 0 ? area / thickness : 0
                frames.append(wide ? CGRect(x: rest.minX, y: rest.minY + offset, width: thickness, height: length)
                    : CGRect(x: rest.minX + offset, y: rest.minY, width: length, height: thickness))
                offset += length
            }
            if wide { rest.origin.x += thickness; rest.size.width = max(0, rest.width - thickness) } else { rest.origin.y += thickness; rest.size.height = max(0, rest.height - thickness) }
            areas = areas.dropFirst(row)
        }
        return frames
    }

    /// 一行里最扁那块的长宽比，越接近 1 越好。
    private static func worst(_ sum: CGFloat, _ largest: CGFloat, _ smallest: CGFloat, _ side: CGFloat) -> CGFloat {
        guard sum > 0, smallest > 0 else { return .infinity }
        let thickness = sum / side
        return max(largest / thickness / thickness, thickness * thickness / smallest)
    }
}
