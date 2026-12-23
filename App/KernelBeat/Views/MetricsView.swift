import KBProtocol
import SwiftUI

/// 창 전체에 깔리는 지표 화면. 위에 고른 지표 하나를 크게, 아래에 나머지를 작게 그린다.
struct MetricsView: View {
    @Environment(AppModel.self) private var model
    var inset: Double
    @Binding var hover: ChartHover?

    var body: some View {
        let groups = model.groups
        GeometryReader { proxy in
            let size = proxy.size
            if groups.isEmpty {
                ZStack(alignment: .topLeading) {
                    Canvas { context, size in ChartPainter.paper(context, size) }
                    EmptyNote(title: tr("No metrics yet", "아직 지표가 없습니다"),
                              detail: tr("Log them from your code:", "코드에서 이렇게 기록합니다:"),
                              code: "kb.metric(\"model\", step, total=N, loss=loss)")
                        .padding(.leading, inset).padding(.top, 120)
                }
            } else {
                let main = groups.first { $0.name == model.focus } ?? groups[0]
                let rest = groups.filter { $0.name != main.name }.prefix(5)
                let strip = rest.isEmpty ? 0.0 : 150.0
                let plot = CGRect(x: inset, y: 142, width: max(100, size.width - inset - 74),
                                  height: max(80, size.height - 142 - 116 - strip))
                ZStack(alignment: .topLeading) {
                    chart(main, plot, size)
                    HStack(alignment: .firstTextBaseline, spacing: 16) {
                        Text(main.name).font(.system(size: 24, weight: .semibold))
                        ForEach(keys(main.lines), id: \.key) { item in
                            HStack(spacing: 6) {
                                Capsule().fill(Palette.ink.opacity(item.quiet ? 0.35 : 1)).frame(width: 14, height: 2.5).offset(y: -3)
                                Text(item.key).foregroundStyle(Palette.secondary)
                            }
                            .font(.system(size: 12))
                        }
                    }
                    .padding(.leading, inset).padding(.top, 90)
                    if !rest.isEmpty {
                        HStack(alignment: .top, spacing: 28) {
                            ForEach(Array(rest), id: \.name) { group in
                                SmallChart(name: group.name, lines: group.lines).onTapGesture { model.focus = group.name; hover = nil }
                            }
                        }
                        .frame(width: plot.width, height: 104, alignment: .topLeading)
                        .offset(x: inset, y: size.height - 100 - 104)
                    }
                }
            }
        }
    }

    /// 한 그래프에 학습과 검증 지표가 함께 있을 때만 보여 주는 범례.
    private func keys(_ lines: [AppModel.Line]) -> [(key: String, quiet: Bool)] {
        var seen: Set<String> = []
        let all = lines.filter { seen.insert($0.series.key).inserted }.map { (key: $0.series.key, quiet: $0.quiet) }
        return all.count > 1 ? all : []
    }

    private func chart(_ group: (name: String, lines: [AppModel.Line]), _ plot: CGRect, _ size: CGSize) -> some View {
        let painter = ChartPainter(lines: group.lines, plot: plot, smoothing: model.smoothing, logScale: model.logScale)
        return Canvas { context, size in
            painter.grid(context, size)
            painter.lines(context)
            if let hover { painter.cursor(context, hover.x) }
        }
        .contentShape(.rect)
        .onContinuousHover { phase in
            if case .active(let p) = phase, plot.insetBy(dx: -4, dy: 0).contains(p) {
                hover = ChartHover(x: painter.snap(p.x), y: p.y, step: painter.step(at: p.x), rows: painter.values(at: p.x))
            } else { hover = nil }
        }
        .accessibilityElement()
        .accessibilityLabel(tr("\(group.name) chart", "\(group.name) 그래프"))
        .accessibilityValue(group.lines.map { "\($0.name) \($0.series.key) \(formatNumber($0.series.last))" }.joined(separator: ", "))
    }
}

struct ChartHover: Equatable {
    struct Row: Equatable { var name: String; var key: String; var value: Double; var color: Color }
    var x: Double
    var y: Double
    var step: Double
    var rows: [Row]
}

private struct SmallChart: View {
    var name: String
    var lines: [AppModel.Line]
    @State private var over = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(name).fontWeight(.semibold).foregroundStyle(over ? Palette.ink : Palette.secondary)
                if lines.count == 1 { Text(formatNumber(lines[0].series.last)).monospacedDigit() }
            }
            .font(.system(size: 13)).lineLimit(1)
            Canvas { context, size in
                ChartPainter(lines: lines, plot: CGRect(x: 1, y: 4, width: size.width - 6, height: size.height - 8), smoothing: 0, logScale: false)
                    .lines(context, thin: true)
            }
        }
        .frame(maxWidth: .infinity)
        .contentShape(.rect)
        .onHover { over = $0 }
        .accessibilityElement()
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(tr("Show \(name)", "\(name) 보기"))
    }
}

/// 그래프 좌표 계산과 그리기.
struct ChartPainter {
    struct Drawn { var line: AppModel.Line; var raw: [SeriesPoint]; var smooth: [SeriesPoint] }
    var drawn: [Drawn]
    var plot: CGRect
    var x: ClosedRange<Double>
    var y: ClosedRange<Double>
    var ticks: [Double]
    var log: Bool

    init(lines: [AppModel.Line], plot: CGRect, smoothing: Double, logScale: Bool) {
        self.plot = plot
        drawn = lines.map { line in
            let points = line.series.points
            guard smoothing > 0 else { return Drawn(line: line, raw: points, smooth: points) }
            // 초반 값이 0으로 끌려가지 않게 보정한 지수 이동 평균
            var mean = 0.0, weight = 0.0
            let smooth = points.map { p in
                mean = mean * smoothing + p.y * (1 - smoothing)
                weight = weight * smoothing + (1 - smoothing)
                return SeriesPoint(x: p.x, y: mean / weight)
            }
            return Drawn(line: line, raw: points, smooth: smooth)
        }
        let xs = drawn.flatMap { [$0.raw.first?.x, $0.raw.last?.x].compactMap { $0 } }
        x = Self.range(xs.min(), xs.max())
        let low = lines.map(\.series.min).min() ?? 0, high = lines.map(\.series.max).max() ?? 1
        log = logScale && low > 0
        if log {
            let from = floor(log10(low)), to = Swift.max(ceil(log10(high)), from + 1)
            y = from...to
            ticks = stride(from: from, through: to, by: Swift.max(1, ((to - from) / 6).rounded(.up))).map { pow(10, $0) }
        } else {
            let range = Self.range(low, high)
            let step = Self.niceStep((range.upperBound - range.lowerBound) / 5)
            // 0에 가까운 양수 지표는 축을 0에서 시작한다
            let from = low >= 0 && low < (high - low) * 0.6 ? 0 : floor(range.lowerBound / step) * step
            let to = ceil(range.upperBound / step) * step
            y = from...to
            ticks = (0...Int(((to - from) / step).rounded())).map { from + Double($0) * step }
        }
    }

    private static func range(_ a: Double?, _ b: Double?) -> ClosedRange<Double> {
        let a = a ?? 0, b = b ?? 1
        return a < b ? a...b : (a - 0.5)...(a + 0.5)
    }

    static func niceStep(_ rough: Double) -> Double {
        let base = pow(10, floor(log10(rough)))
        return base * ([1, 2, 2.5, 5, 10].first { $0 * base >= rough } ?? 10)
    }

    func px(_ v: Double) -> Double { plot.minX + plot.width * (v - x.lowerBound) / (x.upperBound - x.lowerBound) }
    func py(_ v: Double) -> Double {
        let value = log ? log10(Swift.max(v, 1e-300)) : v
        return plot.maxY - plot.height * (value - y.lowerBound) / (y.upperBound - y.lowerBound)
    }

    private var xStep: Double { Swift.max(Self.niceStep((x.upperBound - x.lowerBound) / Swift.max(3, plot.width / 90)), 1e-9) }

    static func paper(_ context: GraphicsContext, _ size: CGSize) {
        for x in stride(from: 0.0, to: size.width, by: 76) { rule(context, CGRect(x: x, y: 0, width: 1, height: size.height)) }
        for y in stride(from: 0.0, to: size.height, by: 76) { rule(context, CGRect(x: 0, y: y, width: size.width, height: 1)) }
    }

    private static func rule(_ context: GraphicsContext, _ rect: CGRect) { context.fill(Path(rect), with: .color(Palette.grid)) }

    /// 눈금선은 그래프 영역을 넘어 창 끝까지 이어져 유리 가장자리에서 휜다.
    func grid(_ context: GraphicsContext, _ size: CGSize) {
        for tick in ticks {
            let y = py(tick)
            Self.rule(context, CGRect(x: 0, y: y, width: size.width, height: 1))
            context.draw(label(formatNumber(tick)), at: CGPoint(x: size.width - 14, y: y - 9), anchor: .trailing)
        }
        let step = xStep, gap = plot.width * step / (x.upperBound - x.lowerBound)
        let first = ceil(x.lowerBound / step) * step
        var column = px(first)
        while column > 0 { column -= gap; Self.rule(context, CGRect(x: column, y: 0, width: 1, height: size.height)) }
        var value = first
        while px(value) < size.width {
            Self.rule(context, CGRect(x: px(value), y: 0, width: 1, height: size.height))
            if value <= x.upperBound + step * 0.01 {
                context.draw(label(value.formatted(.number.precision(.fractionLength(0...2)))), at: CGPoint(x: px(value) + 5, y: plot.maxY + 13), anchor: .leading)
            }
            value += step
        }
    }

    private func label(_ text: String) -> Text { Text(text).font(.system(size: 11)).foregroundStyle(Palette.secondary) }

    private func path(_ points: [SeriesPoint]) -> Path {
        Path { p in
            for (i, point) in points.enumerated() {
                let at = CGPoint(x: px(point.x), y: py(point.y))
                if i == 0 { p.move(to: at) } else { p.addLine(to: at) }
            }
        }
    }

    func lines(_ context: GraphicsContext, thin: Bool = false) {
        let style = StrokeStyle(lineWidth: thin ? 1.5 : 2, lineCap: .round, lineJoin: .round)
        for d in drawn.sorted(by: { $0.line.quiet && !$1.line.quiet }) {
            let color = d.line.color
            if d.raw != d.smooth { context.stroke(path(d.raw), with: .color(color.opacity(0.18)), style: StrokeStyle(lineWidth: 1, lineJoin: .round)) }
            context.stroke(path(d.smooth), with: .color(color.opacity(d.line.quiet ? 0.45 : 1)), style: style)
            guard !thin, !d.line.quiet, let last = d.smooth.last else { continue }
            dot(context, CGPoint(x: px(last.x), y: py(last.y)), color)
        }
    }

    private func dot(_ context: GraphicsContext, _ p: CGPoint, _ color: Color) {
        context.fill(Path(ellipseIn: CGRect(x: p.x - 6, y: p.y - 6, width: 12, height: 12)), with: .color(Palette.surface))
        context.fill(Path(ellipseIn: CGRect(x: p.x - 4, y: p.y - 4, width: 8, height: 8)), with: .color(color))
    }

    private func nearest(_ points: [SeriesPoint], _ value: Double) -> SeriesPoint? {
        guard !points.isEmpty else { return nil }
        var low = 0, high = points.count - 1
        while low < high { let mid = (low + high) / 2; if points[mid].x < value { low = mid + 1 } else { high = mid } }
        if low > 0, abs(points[low - 1].x - value) < abs(points[low].x - value) { return points[low - 1] }
        return points[low]
    }

    private func value(at position: Double) -> Double { x.lowerBound + (position - plot.minX) / plot.width * (x.upperBound - x.lowerBound) }

    func step(at position: Double) -> Double {
        let v = value(at: position)
        return drawn.compactMap { nearest($0.smooth, v)?.x }.min { abs($0 - v) < abs($1 - v) } ?? v
    }

    func snap(_ position: Double) -> Double { px(step(at: position)) }

    func values(at position: Double) -> [ChartHover.Row] {
        let v = step(at: position)
        let reach = (x.upperBound - x.lowerBound) * 0.03
        return drawn.compactMap { d in
            guard let p = nearest(d.smooth, v), abs(p.x - v) <= reach else { return nil }
            return ChartHover.Row(name: d.line.name, key: d.line.series.key, value: p.y, color: d.line.color.opacity(d.line.quiet ? 0.45 : 1))
        }
        .sorted { $0.value > $1.value }
    }

    func cursor(_ context: GraphicsContext, _ position: Double) {
        context.fill(Path(CGRect(x: position, y: 0, width: 1, height: plot.maxY)), with: .color(Palette.secondary))
        let v = value(at: position)
        for d in drawn {
            guard let p = nearest(d.smooth, v), abs(px(p.x) - position) < plot.width * 0.03 else { continue }
            dot(context, CGPoint(x: px(p.x), y: py(p.y)), d.line.color)
        }
    }
}

struct EmptyNote: View {
    var title: String
    var detail: String
    var code: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.system(size: 24, weight: .semibold))
            Text(detail).foregroundStyle(Palette.secondary)
            if let code { Text(code).font(.system(size: 13, design: .monospaced)) }
        }
        .font(.system(size: 13))
    }
}
