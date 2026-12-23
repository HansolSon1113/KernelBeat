import KBProtocol
import SwiftUI
import UniformTypeIdentifiers

/// 실시간 출력 로그. 보이는 줄만 그려 수천 줄에서도 가볍고, 글자가 유리 아래에서 함께 굴절된다.
/// 끌어서 여러 줄을 고르고 ⌘C로 복사한다.
struct LogsView: View {
    @Environment(AppModel.self) private var model
    var inset: Double

    @State private var rows: [Row] = []
    @State private var offset = 0.0
    @State private var follow = true
    @State private var opened: Set<Int64> = []
    @State private var selection: ClosedRange<Int64>?
    @FocusState private var focused: Bool

    struct Row { var record: LogRecord; var text: String; var first: Bool; var kind: Kind }
    enum Kind { case plain, strong, faint, error, toggle }

    static let lineHeight = 18.0, top = 92.0, bottom = 96.0, gutter = 78.0
    private static let font = Font.system(size: 12, design: .monospaced)
    private static let advance = ("0" as NSString).size(withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)]).width
    private static let clockFormat: DateFormatter = { let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "HH:mm:ss"; return f }()

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let several = model.shownJobs.count > 1
            let start = inset + Self.gutter + (several ? 44 : 0)
            let columns = max(20, Int((size.width - start - 36) / Self.advance))
            let height = Self.top + Double(rows.count) * Self.lineHeight + Self.bottom
            let limit = max(0, height - size.height)
            let y = follow ? limit : min(offset, limit)
            let visible = visibleRows(y, size.height)

            Canvas { context, size in
                for i in visible {
                    let row = rows[i], line = Self.top + Double(i) * Self.lineHeight - y
                    if let selection, selection.contains(row.record.id) {
                        context.fill(Path(CGRect(x: inset - 10, y: line, width: size.width - inset - 16, height: Self.lineHeight)), with: .color(Palette.grid))
                    }
                    let middle = line + Self.lineHeight / 2
                    if row.first {
                        context.draw(Text(Self.clockFormat.string(from: row.record.date)).font(Self.font).foregroundStyle(Palette.secondary), at: CGPoint(x: inset, y: middle), anchor: .leading)
                        if several { context.draw(Text(row.record.job ?? "").font(Self.font).foregroundStyle(Palette.secondary), at: CGPoint(x: inset + Self.gutter, y: middle), anchor: .leading) }
                    }
                    context.draw(styled(row), at: CGPoint(x: start, y: middle), anchor: .leading)
                }
            }
            .overlay(alignment: .topTrailing) { ScrollMark(offset: y, height: height, viewport: size.height) }
            .overlay(alignment: .topLeading) { if rows.isEmpty { note.padding(.leading, inset).padding(.top, 120) } }
            .contentShape(.rect)
            .onWheel { delta in
                offset = min(max(0, y + delta), limit)
                follow = offset >= limit - 1
                if offset < 200, delta < 0, model.logs.count >= 1000 { earlier() }
            }
            .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                focused = true
                guard let a = row(at: drag.startLocation.y, y), let b = row(at: drag.location.y, y) else { selection = nil; return }
                let ids = [rows[a].record.id, rows[b].record.id].sorted()
                selection = abs(drag.translation.height) < 3 ? nil : ids[0]...ids[1]
            }.onEnded { drag in
                guard abs(drag.translation.height) < 3, let i = row(at: drag.location.y, y) else { return }
                let record = rows[i].record
                if rows[i].kind == .toggle {
                    if opened.remove(record.id) == nil { opened.insert(record.id) }
                    layout(columns)
                } else { selection = record.id...record.id }
            })
            .focusable().focusEffectDisabled().focused($focused)
            .onCopyCommand { [NSItemProvider(object: selectedText as NSString)] }
            .onKeyPress(.home) { offset = 0; follow = false; return .handled }
            .onKeyPress(.end) { follow = true; return .handled }
            .onKeyPress(.pageUp) { offset = max(0, y - size.height * 0.8); follow = false; return .handled }
            .onKeyPress(.pageDown) { offset = min(limit, y + size.height * 0.8); follow = offset >= limit - 1; return .handled }
            .contextMenu {
                Button(tr("Copy", "복사")) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(selectedText, forType: .string) }
                    .disabled(selection == nil)
            }
            .accessibilityChildren { ForEach(Array(visible), id: \.self) { i in Text(rows[i].text) } }
            .onChange(of: model.logs, initial: true) { layout(columns) }
            .onChange(of: columns) { layout(columns) }
        }
    }

    private func visibleRows(_ y: Double, _ height: Double) -> Range<Int> {
        let first = max(0, min(rows.count, Int((y - Self.top) / Self.lineHeight)))
        return first..<max(first, min(rows.count, Int((y + height - Self.top) / Self.lineHeight) + 1))
    }

    private func row(at position: Double, _ y: Double) -> Int? {
        let i = Int(((position + y - Self.top) / Self.lineHeight).rounded(.down))
        return rows.indices.contains(i) ? i : nil
    }

    private func styled(_ row: Row) -> Text {
        switch row.kind {
        case .plain: Text(row.text).font(Self.font).foregroundStyle(Palette.ink)
        case .strong: Text(row.text).font(Self.font.weight(.semibold)).foregroundStyle(Palette.ink)
        case .faint: Text(row.text).font(Self.font).foregroundStyle(Palette.secondary)
        case .error: Text(row.text).font(Self.font.weight(.semibold)).foregroundStyle(Palette.error)
        case .toggle: Text(row.text).font(Self.font).underline().foregroundStyle(Palette.secondary)
        }
    }

    private var selectedText: String {
        guard let selection else { return "" }
        return model.logs.filter { selection.contains($0.id) }.map { record in
            opened.contains(record.id) ? record.data["traceback"]?.stringValue ?? record.line : record.line
        }.joined(separator: "\n")
    }

    private var note: some View {
        model.search.isEmpty && !model.errorsOnly
            ? EmptyNote(title: tr("No output yet", "아직 출력이 없습니다"), detail: tr("Everything a job prints appears here.", "작업이 출력하는 내용이 여기에 나타납니다."))
            : EmptyNote(title: tr("No matches", "일치하는 로그가 없습니다"), detail: tr("Try another word or turn off Errors.", "다른 단어로 찾거나 오류만 보기를 꺼 보세요."))
    }

    private func earlier() {
        let before = rows.count
        Task {
            await model.loadEarlier()
            offset += Double(max(0, rows.count - before)) * Self.lineHeight     // 앞에 끼워도 보던 자리를 지킨다
        }
    }

    private func layout(_ columns: Int) {
        rows = model.logs.flatMap { record -> [Row] in
            let error = record.type == "error" || record.level == "error"
            let kind: Kind = error ? .error : record.type == "phase" ? .strong : record.type == "job" ? .faint : .plain
            var out = Self.wrap(record.line, columns).enumerated().map { Row(record: record, text: $1, first: $0 == 0, kind: kind) }
            if let traceback = record.data["traceback"]?.stringValue {
                let open = opened.contains(record.id)
                if open { out += Self.wrap(traceback, columns).map { Row(record: record, text: $0, first: false, kind: .faint) } }
                out.append(Row(record: record, text: open ? tr("Hide traceback", "트레이스백 접기") : tr("Show traceback", "트레이스백 보기"), first: false, kind: .toggle))
            }
            return out
        }
    }

    /// 한글처럼 넓은 글자는 두 칸으로 센다.
    static func wrap(_ text: String, _ columns: Int) -> [String] {
        text.split(separator: "\n", omittingEmptySubsequences: false).flatMap { line -> [String] in
            if line.utf8.count <= columns { return [String(line)] }
            var out: [String] = [], current = "", width = 0
            for c in line {
                let w = c.unicodeScalars.first.map { $0.value >= 0x1100 ? 2 : 1 } ?? 1
                if width + w > columns { out.append(current); current = ""; width = 0 }
                current.append(c)
                width += w
            }
            return out + [current]
        }
    }
}
