import FleetBarCore
import SwiftUI

// Stats' small charts, drawn with Canvas: each is one cheap draw call per
// update and none of them animates.

/// A ring of coloured parts over a grey remainder, the total in the
/// middle.
struct RingGauge: View {
    struct Part {
        var value: Double
        var color: Color
    }

    let parts: [Part]
    /// The centre text; by default the parts' total as a percentage.
    var text: String?
    var lineWidth: CGFloat = 7

    var body: some View {
        GeometryReader { proxy in
            let side = min(proxy.size.width, proxy.size.height)
            ZStack {
                Canvas { context, size in
                    let radius = (min(size.width, size.height) - lineWidth) / 2
                    let center = CGPoint(x: size.width / 2, y: size.height / 2)
                    for arc in RingGeometry.arcs(parts.map(\.value)) {
                        var path = Path()
                        // Angles grow clockwise on screen; the top is -90°.
                        path.addArc(
                            center: center,
                            radius: radius,
                            startAngle: .degrees(-90 + arc.start * 360),
                            endAngle: .degrees(-90 + arc.end * 360),
                            clockwise: false
                        )
                        let color = arc.part.map { parts[$0].color } ?? StatsPalette.ringRemainder
                        context.stroke(path, with: .color(color), lineWidth: lineWidth)
                    }
                }
                Text(text ?? StatsFormat.ring(RingGeometry.total(parts.map(\.value))))
                    .font(.system(size: Self.fontSize(side)))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .padding(.horizontal, lineWidth + 2)
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text ?? StatsFormat.ring(RingGeometry.total(parts.map(\.value))))
    }

    /// Stats' size for the centre text: 15 points from a 60-point ring,
    /// smaller below.
    static func fontSize(_ side: CGFloat) -> CGFloat {
        min(15, 15 * pow(side / 60, 1.7))
    }
}

/// The half-circle gauge of memory pressure: green, yellow and red, a
/// needle at the active segment and its name underneath.
struct HalfGauge: View {
    var colors: [Color] = StatsPalette.pressure
    let active: Int?
    let title: String
    var lineWidth: CGFloat = 6

    var body: some View {
        Canvas { context, size in
            let labelHeight: CGFloat = 13
            let center = CGPoint(x: size.width / 2, y: size.height - labelHeight - 1)
            let radius = min(size.width / 2, center.y) - lineWidth / 2 - 1
            let weights = Array(repeating: 1.0, count: colors.count)
            for (index, span) in HalfGaugeGeometry.spans(weights).enumerated() {
                var path = Path()
                // From the left end (180°) over the top to the right (360°).
                path.addArc(
                    center: center,
                    radius: radius,
                    startAngle: .degrees(180 + span.lowerBound * 180),
                    endAngle: .degrees(180 + span.upperBound * 180),
                    clockwise: false
                )
                context.stroke(path, with: .color(colors[index]), style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
            }
            if let position = HalfGaugeGeometry.needle(weights, active: active) {
                let angle = Double.pi + position * Double.pi
                let length = radius - lineWidth / 2 - 1
                let base: CGFloat = 2
                let tip = CGPoint(x: center.x + length * cos(angle), y: center.y + length * sin(angle))
                let perpendicular = angle + Double.pi / 2
                var needle = Path()
                needle.move(to: tip)
                needle.addLine(to: CGPoint(x: center.x + base * cos(perpendicular), y: center.y + base * sin(perpendicular)))
                needle.addLine(to: CGPoint(x: center.x - base * cos(perpendicular), y: center.y - base * sin(perpendicular)))
                needle.closeSubpath()
                needle.addEllipse(in: CGRect(x: center.x - base, y: center.y - base, width: base * 2, height: base * 2))
                context.fill(needle, with: .color(Color(nsColor: .systemBlue)))
            }
            context.draw(
                Text(title).font(.system(size: 10, weight: .medium)),
                at: CGPoint(x: size.width / 2, y: size.height),
                anchor: .bottom
            )
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("メモリプレッシャー: \(title)")
    }
}

/// A history in a light rounded box: a gradient-filled area under a thin
/// line, the newest value on the right, and the box's upper bound in its
/// top-left corner.
struct AreaHistory: View {
    /// Oldest first; nil is a round without a value.
    let values: [Double?]
    /// Slots across the box; fewer values fill it from the right.
    let capacity: Int
    let upperBound: Double
    var color: Color = StatsPalette.chart
    var label: String?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        Canvas { context, size in
            let box = Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 3)
            context.fill(box, with: .color(StatsPalette.chartBox))
            context.clip(to: box)
            let strength = colorScheme == .dark ? 0.8 : 0.5
            for run in ChartPaths.runs(values: values, capacity: capacity, upperBound: upperBound, size: size, baseline: size.height, direction: -1) {
                context.fill(run.area, with: .linearGradient(
                    Gradient(colors: [color.opacity(strength), color.opacity(strength / 2)]),
                    startPoint: .zero,
                    endPoint: CGPoint(x: 0, y: size.height)
                ))
                context.stroke(run.line, with: .color(color), lineWidth: max(0.5, 1 / displayScale))
            }
            if let label {
                ChartPaths.label(label, in: &context, at: CGPoint(x: 3, y: 2), anchor: .topLeading)
            }
        }
    }
}

/// Stats' network chart: the upper series (upload, write) above the
/// middle line in red, the lower one (download, read) below it in blue,
/// each half to its own bound, labelled in its corner.
struct MirroredHistory: View {
    let upper: [Double?]
    let lower: [Double?]
    let capacity: Int
    let scale: MirroredScale
    var upperColor: Color = StatsPalette.upload
    var lowerColor: Color = StatsPalette.download
    var labels = true
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        Canvas { context, size in
            let box = Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 3)
            context.fill(box, with: .color(StatsPalette.chartBox))
            context.clip(to: box)
            let middle = size.height / 2
            let half = CGSize(width: size.width, height: middle)
            let strength = colorScheme == .dark ? 0.8 : 0.5
            let lineWidth = max(0.5, 1 / displayScale)
            for run in ChartPaths.runs(values: upper, capacity: capacity, upperBound: scale.upper.upperBound, size: half, baseline: middle, direction: -1) {
                context.fill(run.area, with: .color(upperColor.opacity(strength)))
                context.stroke(run.line, with: .color(upperColor), lineWidth: lineWidth)
            }
            for run in ChartPaths.runs(values: lower, capacity: capacity, upperBound: scale.lower.upperBound, size: half, baseline: middle, direction: 1) {
                context.fill(run.area, with: .color(lowerColor.opacity(strength)))
                context.stroke(run.line, with: .color(lowerColor), lineWidth: lineWidth)
            }
            if labels {
                ChartPaths.label(scale.upper.upperLabel, in: &context, at: CGPoint(x: 3, y: 2), anchor: .topLeading)
                ChartPaths.label(scale.lower.upperLabel, in: &context, at: CGPoint(x: 3, y: size.height - 2), anchor: .bottomLeading)
            }
        }
    }
}

/// The paths of a history chart, shared by the area and mirrored charts.
enum ChartPaths {
    struct Run {
        var line: Path
        var area: Path
    }

    /// One run of consecutive values (a nil breaks the line). The values
    /// grow from `baseline` by `direction` (-1 up, 1 down) over `size`.
    static func runs(values: [Double?], capacity: Int, upperBound: Double, size: CGSize, baseline: CGFloat, direction: CGFloat) -> [Run] {
        guard capacity > 1, upperBound > 0 else { return [] }
        let shown = Array(values.suffix(capacity))
        let step = size.width / CGFloat(capacity - 1)
        let firstX = size.width - CGFloat(shown.count - 1) * step
        var runs: [Run] = []
        var points: [CGPoint] = []
        func close() {
            defer { points.removeAll() }
            guard let first = points.first, let last = points.last else { return }
            var line = Path()
            line.addLines(points.count == 1 ? [first, CGPoint(x: first.x + 1, y: first.y)] : points)
            var area = line
            area.addLine(to: CGPoint(x: last.x, y: baseline))
            area.addLine(to: CGPoint(x: first.x, y: baseline))
            area.closeSubpath()
            runs.append(Run(line: line, area: area))
        }
        for (offset, value) in shown.enumerated() {
            guard let value, value.isFinite else {
                close()
                continue
            }
            let fraction = CGFloat(min(1, max(0, value / upperBound)))
            points.append(CGPoint(x: firstX + CGFloat(offset) * step, y: baseline + direction * fraction * size.height))
        }
        close()
        return runs
    }

    static func label(_ text: String, in context: inout GraphicsContext, at point: CGPoint, anchor: UnitPoint) {
        context.draw(
            Text(text).font(.system(size: 9, weight: .light)).foregroundStyle(.secondary),
            at: point,
            anchor: anchor
        )
    }
}

/// One column per logical core in a light box, filled from the bottom in
/// the colour of the core's kind.
struct CoreColumns: View {
    /// Percent per core.
    let usage: [Double]
    /// The kind of each core; shorter than `usage` means `.other`.
    var kinds: [CoreKind] = []

    var body: some View {
        Canvas { context, size in
            let box = Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 3)
            context.fill(box, with: .color(StatsPalette.chartBox))
            guard !usage.isEmpty else { return }
            let inset: CGFloat = 2
            let spacing: CGFloat = usage.count > 24 ? 1 : 2
            let width = (size.width - inset * 2 - spacing * CGFloat(usage.count - 1)) / CGFloat(usage.count)
            let height = size.height - inset * 2
            let radius = min(3, width / 3)
            for (index, value) in usage.enumerated() {
                let x = inset + CGFloat(index) * (width + spacing)
                let column = CGRect(x: x, y: inset, width: width, height: height)
                context.fill(Path(roundedRect: column, cornerRadius: radius), with: .color(StatsPalette.columnTrack))
                let fraction = CGFloat(min(100, max(0, value.isFinite ? value : 0)) / 100)
                guard fraction > 0 else { continue }
                let filled = CGRect(x: x, y: inset + height * (1 - fraction), width: width, height: height * fraction)
                let color = StatsPalette.core(index < kinds.count ? kinds[index] : .other)
                context.fill(Path(roundedRect: filled, cornerRadius: radius), with: .linearGradient(
                    Gradient(colors: [color, color.opacity(0.6)]),
                    startPoint: CGPoint(x: 0, y: inset),
                    endPoint: CGPoint(x: 0, y: inset + height)
                ))
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("コアごとの使用率")
    }
}

/// Small squares, one per round or bucket: green answered, red failed,
/// grey none. Filled column by column, so time runs left to right.
struct ConnectivityGridView: View {
    let cells: [ConnectivityCell]
    var rows = 3

    var body: some View {
        Canvas { context, size in
            guard !cells.isEmpty, rows > 0 else { return }
            let columns = Int((Double(cells.count) / Double(rows)).rounded(.up))
            let spacing: CGFloat = 2
            let width = (size.width - spacing * CGFloat(columns - 1)) / CGFloat(columns)
            let height = (size.height - spacing * CGFloat(rows - 1)) / CGFloat(rows)
            for (index, cell) in cells.enumerated() {
                let column = index / rows
                let row = index % rows
                let rect = CGRect(x: CGFloat(column) * (width + spacing), y: CGFloat(row) * (height + spacing), width: width, height: height)
                let color: Color = switch cell {
                case .answered: StatsPalette.up
                case .failed: StatsPalette.down
                case .none: StatsPalette.gridEmpty
                }
                context.fill(Path(roundedRect: rect, cornerRadius: 1), with: .color(color))
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("接続の履歴: 応答なし \(cells.filter { $0 == .failed }.count) 回")
    }
}

/// A thin bar of coloured parts over grey, as under Stats' "Used" row.
struct SegmentBar: View {
    let parts: [RingGauge.Part]
    var height: CGFloat = 5

    var body: some View {
        Canvas { context, size in
            let track = Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: size.height / 2)
            context.fill(track, with: .color(StatsPalette.ringRemainder))
            context.clip(to: track)
            for arc in RingGeometry.arcs(parts.map(\.value)) {
                guard let part = arc.part else { continue }
                let rect = CGRect(x: arc.start * size.width, y: 0, width: (arc.end - arc.start) * size.width, height: size.height)
                context.fill(Path(rect), with: .color(parts[part].color))
            }
        }
        .frame(height: height)
    }
}

/// A battery outline filled to its level, with a bolt while it charges.
struct BatteryGlyph: View {
    /// 0 to 1.
    let level: Double
    let charging: Bool
    let onPower: Bool

    var body: some View {
        Canvas { context, size in
            let nub = CGSize(width: max(2, size.width * 0.05), height: size.height * 0.35)
            let body = CGRect(x: 1, y: 1, width: size.width - nub.width - 3, height: size.height - 2)
            let radius = size.height * 0.22
            context.stroke(Path(roundedRect: body, cornerRadius: radius), with: .color(.secondary), lineWidth: 1.5)
            let nubRect = CGRect(x: body.maxX + 1, y: (size.height - nub.height) / 2, width: nub.width, height: nub.height)
            context.fill(Path(roundedRect: nubRect, cornerRadius: nub.width / 2), with: .color(.secondary))
            let fill = body.insetBy(dx: 3, dy: 3)
            let fraction = CGFloat(min(1, max(0, level.isFinite ? level : 0)))
            // Green, as Stats draws it, until the last fifth.
            let color: Color = charging || onPower || fraction > 0.2 ? StatsPalette.up : StatsPalette.down
            context.fill(
                Path(roundedRect: CGRect(x: fill.minX, y: fill.minY, width: fill.width * fraction, height: fill.height), cornerRadius: max(1, radius - 2)),
                with: .color(color)
            )
            if charging {
                let bolt = context.resolve(Image(systemName: "bolt.fill"))
                let side = fill.height * 0.9
                context.draw(bolt, in: CGRect(x: fill.midX - side / 2, y: fill.midY - side / 2, width: side, height: side))
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("バッテリー \(Int((level * 100).rounded()))%\(charging ? "、充電中" : "")")
    }
}
