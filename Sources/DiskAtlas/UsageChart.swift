import DiskAtlasCore
import SwiftUI

enum ChartMode: String, CaseIterable, Identifiable {
    case rings = "Rings"
    case treemap = "Treemap"
    var id: Self { self }
}

struct UsageChart: View {
    let node: DiskNode
    let children: [DiskNode]
    let metric: SizeMetric
    let mode: ChartMode
    let select: (DiskNode) -> Void

    var body: some View {
        if children.contains(where: { $0.size(metric) > 0 }) {
            GeometryReader { geometry in
                let layout = ChartLayout(size: geometry.size, mode: mode, root: node,
                                         children: children, metric: metric)
                ChartSurface(layout: layout, node: node, metric: metric, mode: mode,
                             width: geometry.size.width, select: select)
                    .id(mode.rawValue + metric.rawValue)
            }
        } else {
            ContentUnavailableView("No Data to Chart", systemImage: "chart.pie",
                                   description: Text("This selection contains no items with a measurable size."))
        }
    }
}

private struct ChartSurface: View {
    let layout: ChartLayout
    let node: DiskNode
    let metric: SizeMetric
    let mode: ChartMode
    let width: CGFloat
    let select: (DiskNode) -> Void
    @ViewState private var hoveredIndex: Int?

    @Environment(\.atlasStyle) private var style

    var body: some View {
        ZStack {
            Canvas { context, _ in
                if let track = layout.ringTrack {
                    context.fill(track, with: .color(.secondary.opacity(0.10)))
                }
                for (index, cell) in layout.cells.enumerated() {
                    let palette = cell.colorIndex.map { style.chartColors[$0 % style.chartColors.count] }
                    let opacity = hoveredIndex == index
                        ? 1 : max(0.42, 0.92 - Double(cell.depth) * 0.14)
                    context.fill(cell.path, with: .color(palette?.opacity(opacity)
                                                          ?? Color.secondary.opacity(hoveredIndex == index ? 0.65 : 0.35)))
                    if mode == .rings {
                        context.stroke(cell.path, with: .color(style.panel), lineWidth: 1.6)
                    }
                    if let bounds = cell.labelBounds, bounds.width >= 65, bounds.height >= 24 {
                        let label = Text(cell.title)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white)
                        var labelContext = context
                        labelContext.clip(to: Path(bounds.insetBy(dx: 6, dy: 0)))
                        let resolved = labelContext.resolve(label)
                        if style.chartLabelsUseBackdrop {
                            let measured = resolved.measure(in: bounds.size)
                            let backdrop = CGRect(x: bounds.minX + 6, y: bounds.midY - 9,
                                                  width: min(measured.width + 10, bounds.width - 12), height: 18)
                            labelContext.fill(Path(roundedRect: backdrop, cornerRadius: 4),
                                              with: .color(.black.opacity(0.72)))
                        }
                        let inset: CGFloat = style.chartLabelsUseBackdrop ? 11 : 8
                        labelContext.draw(resolved, at: CGPoint(x: bounds.minX + inset, y: bounds.midY),
                                          anchor: .leading)
                    }
                }
            }
            .accessibilityHidden(true)
            if mode == .rings {
                VStack(spacing: 3) {
                    Text(StorageFormat.bytes(node.size(metric)))
                        .font(.system(size: width < 340 ? 13 : 17,
                                      weight: .semibold, design: .monospaced))
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                    Text("total").font(.system(size: 10)).foregroundStyle(.secondary)
                }
                .frame(width: layout.centerRadius * 1.75)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            switch phase {
            case let .active(point):
                let hit = layout.hit(at: point)
                if hit != hoveredIndex { hoveredIndex = hit }
            case .ended: hoveredIndex = nil
            }
        }
        .onTapGesture(coordinateSpace: .local) { point in
            if let target = layout.hit(at: point), let node = layout.cells[target].node { select(node) }
        }
        .overlay(alignment: .bottom) {
            if let hoveredIndex, layout.cells.indices.contains(hoveredIndex) {
                let cell = layout.cells[hoveredIndex]
                HStack(spacing: 8) {
                    Text(cell.title).lineLimit(1)
                    Text(StorageFormat.bytes(cell.size))
                        .foregroundStyle(.secondary).fixedSize()
                }
                .font(.system(size: 11, weight: .medium))
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.regularMaterial, in: Capsule())
                .overlay { Capsule().strokeBorder(AtlasStyle.border) }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
        .accessibilityLabel(mode.rawValue + " chart")
        .accessibilityHint("Use the folder tree to select chart items with the keyboard.")
    }
}

private struct ChartCell {
    let node: DiskNode?
    let size: Int64
    let path: Path
    let colorIndex: Int?
    let depth: Int
    var labelBounds: CGRect?

    var title: String { node?.name.safeDisplay ?? "Other items" }
}

private struct ChartLayout {
    private struct Tile {
        let node: DiskNode?
        let index: Int?
        let bytes: Int64
        var size: Double { Double(bytes) }
    }

    let metric: SizeMetric
    var cells: [ChartCell] = []
    var centerRadius: CGFloat = 0
    var ringTrack: Path?

    init(size: CGSize, mode: ChartMode, root: DiskNode, children: [DiskNode], metric: SizeMetric) {
        self.metric = metric
        switch mode {
        case .rings:
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let radius = max(0, min(center.x, center.y) - 8)
            centerRadius = radius * 0.36
            let step = (radius - centerRadius) / 4
            ringTrack = sector(center, centerRadius, centerRadius + step, -90, 360)
            rings(children, parent: root, center: center, start: -90, sweep: 360,
                  width: step, depth: 0, color: nil)
        case .treemap:
            let rectangle = CGRect(origin: .zero, size: size).insetBy(dx: 2, dy: 2)
            treemap(children, parent: root, bounds: rectangle, depth: 0, color: nil)
        }
    }

    func hit(at point: CGPoint) -> Int? {
        cells.indices.reversed().first { cells[$0].path.contains(point) }
    }

    private func tiles(_ children: [DiskNode], minimum: Double = 1) -> [Tile] {
        // Children are sorted by size. Preserve their proportions when grouping small slices.
        let visible = children.prefix(80).prefix { Double($0.size(metric)) >= minimum }
        var tiles = visible.enumerated().map { index, child in
            Tile(node: child, index: index, bytes: child.size(metric))
        }
        let other = children.dropFirst(visible.count).reduce(Int64(0)) { $0 + $1.size(metric) }
        if other > 0 { tiles.append(Tile(node: nil, index: nil, bytes: other)) }
        return tiles
    }

    private func largest(_ children: [DiskNode]) -> [DiskNode] {
        children.sorted { $0.size(metric) > $1.size(metric) }
    }

    private mutating func rings(_ children: [DiskNode], parent: DiskNode, center: CGPoint,
                                start: Double, sweep: Double, width: CGFloat, depth: Int, color: Int?) {
        guard width > 1, depth < 4, parent.size(metric) > 0 else { return }
        let inner = centerRadius + CGFloat(depth) * width
        let outer = inner + width
        var angle = start
        let minimum = 0.85 * Double(parent.size(metric)) / sweep
        for tile in tiles(children, minimum: minimum) {
            let delta = sweep * tile.size / Double(parent.size(metric))
            if delta >= 0.15 {
                let branchColor = tile.node == nil ? nil : (color ?? tile.index)
                cells.append(ChartCell(node: tile.node, size: tile.bytes, path: sector(center, inner, outer, angle, delta),
                                       colorIndex: branchColor, depth: depth))
                if depth < 3, let child = tile.node, !child.children.isEmpty {
                    rings(largest(child.children), parent: child, center: center, start: angle,
                          sweep: delta, width: width, depth: depth + 1, color: branchColor)
                }
            }
            angle += delta
        }
    }

    private func sector(_ center: CGPoint, _ inner: CGFloat, _ outer: CGFloat,
                        _ start: Double, _ sweep: Double) -> Path {
        var path = Path()
        let end = start + min(sweep, 359.9999)
        path.addArc(center: center, radius: outer, startAngle: .degrees(start),
                    endAngle: .degrees(end), clockwise: false)
        path.addArc(center: center, radius: inner, startAngle: .degrees(end),
                    endAngle: .degrees(start), clockwise: true)
        path.closeSubpath()
        return path
    }

    private mutating func treemap(_ children: [DiskNode], parent: DiskNode, bounds: CGRect,
                                  depth: Int, color: Int?) {
        guard bounds.width >= 8, bounds.height >= 8, parent.size(metric) > 0 else { return }
        let items = tiles(children).sorted { $0.size > $1.size }
        let scale = bounds.width * bounds.height / Double(parent.size(metric))
        var remaining = bounds
        var row: [Tile] = []
        for item in items {
            let side = min(remaining.width, remaining.height)
            if !row.isEmpty && worst(row + [item], side: side, scale: scale) > worst(row, side: side, scale: scale) {
                place(row, in: &remaining, scale: scale, depth: depth, color: color)
                row.removeAll(keepingCapacity: true)
            }
            row.append(item)
        }
        place(row, in: &remaining, scale: scale, depth: depth, color: color)
    }

    private func worst(_ row: [Tile], side: CGFloat, scale: Double) -> Double {
        guard let largest = row.first?.size, let smallest = row.last?.size, side > 0 else { return .infinity }
        let sum = row.reduce(0) { $0 + $1.size } * scale
        let squaredSide = side * side
        return max(squaredSide * largest * scale / (sum * sum),
                   sum * sum / (squaredSide * smallest * scale))
    }

    private mutating func place(_ row: [Tile], in bounds: inout CGRect, scale: Double, depth: Int, color: Int?) {
        guard !row.isEmpty, bounds.width > 0, bounds.height > 0 else { return }
        let vertical = bounds.width >= bounds.height
        let side = vertical ? bounds.height : bounds.width
        let thickness = row.reduce(0) { $0 + $1.size } * scale / side
        var offset: CGFloat = 0
        for tile in row {
            let length = tile.size * scale / thickness
            let raw = vertical
                ? CGRect(x: bounds.minX, y: bounds.minY + offset, width: thickness, height: length)
                : CGRect(x: bounds.minX + offset, y: bounds.minY, width: length, height: thickness)
            offset += length
            guard raw.width >= 5, raw.height >= 5 else { continue }
            let rectangle = raw.insetBy(dx: 1, dy: 1)
            let branchColor = tile.node == nil ? nil : (color ?? tile.index)
            let subdivides = depth < 2 && rectangle.width > 78 && rectangle.height > 64
                && tile.node?.children.contains { $0.size(metric) > 0 } == true
            let label = subdivides
                ? CGRect(x: rectangle.minX, y: rectangle.minY, width: rectangle.width, height: 24)
                : rectangle
            cells.append(ChartCell(node: tile.node, size: tile.bytes, path: Path(roundedRect: rectangle, cornerRadius: 4),
                                   colorIndex: branchColor, depth: depth, labelBounds: label))
            if subdivides, let child = tile.node {
                let inner = rectangle.insetBy(dx: 3, dy: 3).divided(atDistance: 21, from: .minYEdge).remainder
                treemap(largest(child.children), parent: child, bounds: inner,
                        depth: depth + 1, color: branchColor)
            }
        }
        bounds = bounds.divided(atDistance: thickness, from: vertical ? .minXEdge : .minYEdge).remainder
    }
}
