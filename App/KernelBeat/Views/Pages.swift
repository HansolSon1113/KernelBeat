import KBProtocol
import SwiftUI

/// 표, 파라미터, 텍스트와 프로브 결과. 같은 이름은 가장 최근 것만 보여 준다.
struct ResultsView: View {
    @Environment(AppModel.self) private var model
    var inset: Double

    var body: some View {
        let live = model.probes.flatMap(\.records)
        let latest = Self.latest(model.results)
        GlassScroll {
            VStack(alignment: .leading, spacing: 34) {
                ForEach(Array((live + latest).enumerated()), id: \.offset) { index, record in
                    ResultView(record: record, live: index < live.count)
                }
                if live.isEmpty && latest.isEmpty {
                    EmptyNote(title: tr("No results yet", "아직 결과가 없습니다"),
                              detail: tr("Tables, parameters and probe results appear here:", "표, 파라미터, 프로브 결과가 여기에 나타납니다:"),
                              code: "kb.table(\"confusion\", df)")
                }
            }
            .padding(.leading, inset).padding(.trailing, 36).padding(.top, 110).padding(.bottom, 110)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    static func latest(_ records: [LogRecord]) -> [LogRecord] {
        var seen: Set<String> = []
        return records.reversed().filter { seen.insert("\($0.job ?? "")|\($0.type)|\($0.src ?? "")").inserted }
    }
}

private struct ResultView: View {
    var record: LogRecord
    var live: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(record.src ?? record.type).font(.system(size: 17, weight: .semibold))
                Text(live ? tr("live", "실시간") : [record.job, record.step.map { tr("step \($0)", "스텝 \($0)") }].compactMap { $0 }.joined(separator: ", "))
                    .foregroundStyle(Palette.secondary)
            }
            switch record.type {
            case "table": TableView(data: record.data)
            case "error", "text", "log": Text(record.line).font(.system(size: 12, design: .monospaced)).foregroundStyle(record.type == "error" ? Palette.error : Palette.ink)
            default:
                Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 6) {
                    ForEach(record.data.sorted { $0.key < $1.key }, id: \.key) { key, value in
                        GridRow {
                            Text(key).foregroundStyle(Palette.secondary)
                            Text(value.display).monospacedDigit()
                        }
                    }
                }
            }
        }
        .font(.system(size: 13))
        .contextMenu {
            Button(tr("Copy", "복사")) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(plain, forType: .string) }
        }
    }

    /// 스프레드시트에 바로 붙여넣을 수 있는 탭 구분 텍스트.
    private var plain: String {
        switch record.type {
        case "table":
            let head = (record.data["columns"]?.arrayValue ?? []).map(\.display)
            let rows = (record.data["rows"]?.arrayValue ?? []).map { ($0.arrayValue ?? []).map(\.display) }
            return ([head] + rows).map { $0.joined(separator: "\t") }.joined(separator: "\n")
        case "params", "artifact": return record.data.sorted { $0.key < $1.key }.map { "\($0.key)\t\($0.value.display)" }.joined(separator: "\n")
        default: return record.line
        }
    }
}

/// 숫자 열이 하나면 값 옆에 막대를, 모두 숫자인 정사각 표면 농도를 함께 보여 준다.
private struct TableView: View {
    var data: [String: JSONValue]
    static let limit = 60

    var body: some View {
        let columns = (data["columns"]?.arrayValue ?? []).map(\.display)
        let rows = (data["rows"]?.arrayValue ?? []).map { $0.arrayValue ?? [] }
        let total = data["count"]?.intValue ?? rows.count
        let numeric = columns.indices.map { c in !rows.isEmpty && rows.allSatisfy { $0.count > c && $0[c].doubleValue != nil } }
        let values = rows.flatMap { $0.compactMap(\.doubleValue) }
        let heat = rows.count > 1 && rows.count == columns.count && numeric.allSatisfy { $0 } && (values.min() ?? -1) >= 0
        let top = max(values.max() ?? 1, 1e-12)
        let bar = !heat && numeric.last == true && numeric.dropLast().allSatisfy({ !$0 }) && columns.count > 1 && (values.min() ?? -1) >= 0

        VStack(alignment: .leading, spacing: 8) {
            Grid(alignment: .leading, horizontalSpacing: heat ? 2 : 24, verticalSpacing: heat ? 2 : 6) {
                GridRow {
                    ForEach(columns.indices, id: \.self) { c in
                        Text(columns[c]).foregroundStyle(Palette.secondary).gridColumnAlignment(numeric[c] ? .trailing : .leading)
                            .padding(.horizontal, heat ? 8 : 0)
                    }
                }
                ForEach(rows.prefix(Self.limit).indices, id: \.self) { r in
                    GridRow {
                        ForEach(columns.indices, id: \.self) { c in
                            let cell = c < rows[r].count ? rows[r][c] : .null
                            if heat {
                                let level = (cell.doubleValue ?? 0) / top
                                Text(cell.display).padding(.horizontal, 8).frame(minWidth: 44, minHeight: 26, alignment: .trailing)
                                    .foregroundStyle(level > 0.55 ? Color.white : Palette.ink)
                                    .background(Palette.series[0].opacity(level * 0.95))
                            } else { Text(cell.display) }
                        }
                        if bar {
                            UnevenRoundedRectangle(bottomTrailingRadius: 4, topTrailingRadius: 4).fill(Palette.series[0])
                                .frame(width: max(1, 160 * (rows[r].last?.doubleValue ?? 0) / top), height: 10)
                                .accessibilityHidden(true)
                        }
                    }
                }
            }
            .monospacedDigit()
            if total > Self.limit { Text(tr("Showing \(Self.limit) of \(total) rows", "전체 \(total)행 중 \(Self.limit)행")).foregroundStyle(Palette.secondary) }
        }
    }
}

struct ImagesView: View {
    @Environment(AppModel.self) private var model
    var inset: Double

    var body: some View {
        GlassScroll {
            Group {
                if model.images.isEmpty {
                    EmptyNote(title: tr("No images yet", "아직 이미지가 없습니다"),
                              detail: tr("Figures shown with plt.show() or logged from code appear here:", "plt.show()로 그리거나 코드에서 기록한 그림이 여기에 나타납니다:"),
                              code: "kb.image(\"samples\", fig)")
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 300), spacing: 28, alignment: .topLeading)], alignment: .leading, spacing: 34) {
                        ForEach(model.images.suffix(60).reversed()) { KernelImage(record: $0) }
                    }
                }
            }
            .padding(.leading, inset).padding(.trailing, 36).padding(.vertical, 110)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct KernelImage: View {
    @Environment(AppModel.self) private var model
    var record: LogRecord
    @State private var url: URL?
    @State private var image: NSImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let image {
                Image(nsImage: image).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
                    .onTapGesture { if let url { NSWorkspace.shared.open(url) } }
                    .help(tr("Click to open in Preview", "클릭하면 미리보기에서 열림"))
                    .accessibilityLabel(record.src ?? tr("Image", "이미지"))
            } else { Palette.grid.aspectRatio(4 / 3, contentMode: .fit) }
            HStack(spacing: 8) {
                Text(record.src ?? "").fontWeight(.semibold)
                Text([record.job, record.step.map { tr("step \($0)", "스텝 \($0)") }].compactMap { $0 }.joined(separator: ", ")).foregroundStyle(Palette.secondary)
            }
            .font(.system(size: 13))
        }
        .task {
            guard let ref = record.data["ref"]?.stringValue, let found = await model.imageURL(ref) else { return }
            url = found
            image = NSImage(contentsOf: found)
        }
    }
}
