import Foundation
import KBProtocol

/// AI가 읽을 짧은 텍스트를 만든다. 반복과 긴 줄을 줄이고, 잘라낸 것은 어떻게 더 볼지 알려 준다.
enum Report {
    static func clip(_ text: String, _ limit: Int) -> String {
        text.count <= limit ? text : "\(text.prefix(limit * 2 / 3))…\(text.suffix(limit / 3))"
    }

    static func duration(_ seconds: Double) -> String {
        let s = Int(seconds.rounded())
        if seconds < 10 { return String(format: "%.1fs", seconds) }
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60)m\(s % 60)s" }
        return "\(s / 3600)h\(s % 3600 / 60)m"
    }

    private static func gb(_ mb: Double?) -> String { mb.map { String(format: "%.1f", $0 / 1024) } ?? "?" }

    static func system(_ s: JSONValue) -> String {
        var parts = (s["gpus"]?.arrayValue ?? []).map { g in
            "GPU\(g["index"]?.display ?? "") \(g["util"]?.display ?? "?")% \(gb(g["mem_used_mb"]?.doubleValue))/\(gb(g["mem_total_mb"]?.doubleValue))GB"
        }
        if let ram = s["ram_used_mb"]?.doubleValue { parts.append("RAM \(gb(ram))/\(gb(s["ram_total_mb"]?.doubleValue))GB") }
        if let disk = s["disk_used_mb"]?.doubleValue { parts.append("disk \(gb(disk))/\(gb(s["disk_total_mb"]?.doubleValue))GB") }
        return parts.joined(separator: " | ")
    }

    static func job(_ j: JobInfo) -> String {
        let time = j.seconds().map { " " + duration($0) } ?? ""
        let error = j.error.map { " — " + clip($0, 200) } ?? ""
        return "\(j.id) \(j.title) \(j.status)\(time)\(error)"
    }

    static func status(_ s: Snapshot, metrics: [LogRecord], progress: [LogRecord]) -> String {
        guard s.link != .disconnected else { return tr("No kernel connected. The user must connect one in the KernelBeat app or with `kbeat connect`.", "연결된 커널이 없습니다. 사용자가 KernelBeat 앱이나 `kbeat connect`로 연결해야 합니다.") }
        var lines = [[s.provider, s.link.rawValue].compactMap { $0 }.joined(separator: " ")]
        let now = Date().timeIntervalSince1970
        if s.isBlocked { lines[0] += tr(" · kernel blocked by an external cell", " · 커널이 외부 셀 실행으로 막힘") }
        if let last = s.lastPoll, now - last > 5 { lines[0] += tr(" · state from \(duration(now - last)) ago", " · \(duration(now - last)) 전 상태") }
        if let idle = s.idleSince { lines[0] += tr(" · idle \(duration(now - idle))", " · 유휴 \(duration(now - idle))") }
        if let message = s.message { lines.append("! " + message) }
        guard let r = s.runtime else { return lines.joined(separator: "\n") }
        lines.append(system(r.system))
        for j in r.jobs where j.isActive { lines.append(job(j)) }
        lines += latest(metrics, progress)
        let done = r.jobs.filter { !$0.isActive }.suffix(4)
        if !done.isEmpty { lines.append(tr("recent: ", "최근: ") + done.map(job).joined(separator: "; ")) }
        return lines.joined(separator: "\n")
    }

    /// 출처별 최신 지표와 진행률.
    static func latest(_ metrics: [LogRecord], _ progress: [LogRecord]) -> [String] {
        var lines: [String] = [], seen: Set<String> = []
        for m in metrics.reversed() {
            let id = (m.src ?? "") + (m.tags.map { JSONValue.object($0).jsonString } ?? "")
            guard seen.insert(id).inserted else { continue }
            // val/ 지표는 매 스텝 나오지 않으므로 같은 출처의 가장 최근 값을 합친다.
            var values: [String: JSONValue] = [:]
            for r in metrics.reversed() where r.src == m.src && r.tags == m.tags { values.merge(r.data) { old, _ in old } }
            let step = m.step.map { s in m.total.map { "\(s)/\($0) (\(s * 100 / max($0, 1))%)" } ?? "\(s)" } ?? ""
            lines.append("[\(id)] \(step): " + values.sorted { $0.key < $1.key }.prefix(12)
                .map { "\($0.key)=\($0.value.display)" }.joined(separator: " "))
        }
        var bars: Set<String> = []
        for p in progress.reversed() where bars.insert(p.src ?? "").inserted {
            lines.append("\(p.line)" + (p.data["eta"].map { tr(" ETA \($0.display)", " 남은 시간 \($0.display)") } ?? ""))
        }
        return Array(lines.prefix(8))
    }

    static func table(_ data: [String: JSONValue], rows limit: Int = 12) -> String {
        let rows = data["rows"]?.arrayValue ?? []
        var lines = [(data["columns"]?.arrayValue ?? []).map(\.display).joined(separator: ",")]
        lines += rows.prefix(limit).map { ($0.arrayValue ?? []).map { clip($0.display, 60) }.joined(separator: ",") }
        let count = data["count"]?.intValue ?? rows.count
        if count > limit { lines.append(tr("… \(count) rows total", "… 전체 \(count)행")) }
        return lines.joined(separator: "\n")
    }

    static func body(_ r: LogRecord) -> String {
        switch r.type {
        case "table": return tr("table \(r.src ?? ""):\n", "표 \(r.src ?? ""):\n") + table(r.data)
        case "image": return tr("image \(r.src ?? ""): \(KBPaths.home.appending(path: "files").path)/\(r.data["ref"]?.display ?? "")", "이미지 \(r.src ?? ""): \(KBPaths.home.appending(path: "files").path)/\(r.data["ref"]?.display ?? "")")
        case "error":
            let frames = (r.data["frames"]?.arrayValue ?? []).suffix(4).map {
                "  \($0["file"]?.display ?? ""):\($0["line"]?.display ?? "") \(clip($0["code"]?.display ?? "", 120))"
            }
            return ([clip(r.line, 500)] + frames).joined(separator: "\n")
        case "text": return clip(r.line, 1200)
        default: return clip(r.line, 240)
        }
    }

    /// 연속으로 같은 줄은 하나로 합치고, 한도를 넘으면 오래된 것부터 뺀다.
    static func logs(_ records: [LogRecord], limit: Int) -> String {
        var entries: [(text: String, count: Int, id: Int64)] = []
        for r in records {
            let mark = r.type == "error" || r.level == "error" ? "E " : r.level == "warn" ? "W " : ""
            let text = mark + body(r)
            if entries.last?.text == text { entries[entries.count - 1].count += 1 } else { entries.append((text, 1, r.id)) }
        }
        var out: [String] = [], size = 0, cut: Int64?
        for e in entries.reversed() {
            let text = e.count > 1 ? "\(e.text) (×\(e.count))" : e.text
            if size + text.count > limit, !out.isEmpty { cut = out.isEmpty ? nil : e.id; break }
            out.append(text)
            size += text.count + 1
        }
        if let cut { out.append(tr("… earlier lines omitted; before=\(cut + 1) for more", "… 앞부분 생략. 더 보려면 before=\(cut + 1)")) }
        return out.reversed().joined(separator: "\n")
    }

    static func series(_ all: [Series], limit: Int) -> String {
        guard !all.isEmpty else { return tr("No metrics recorded", "기록된 지표가 없습니다") }
        var lines: [String] = [], size = 0
        for s in all {
            let trend = s.points.map { "\(formatNumber($0.x)):\(formatNumber($0.y))" }.joined(separator: " ")
            let line = tr("\(s.job) [\(s.src)\(s.tags)] \(s.key): last \(formatNumber(s.last)) min \(formatNumber(s.min)) max \(formatNumber(s.max)) (n=\(s.count))\n  \(trend)", "\(s.job) [\(s.src)\(s.tags)] \(s.key): 마지막 \(formatNumber(s.last)) 최소 \(formatNumber(s.min)) 최대 \(formatNumber(s.max)) (\(s.count)개)\n  \(trend)")
            if size + line.count > limit, !lines.isEmpty {
                lines.append(tr("… \(all.count - lines.count) series omitted; narrow with jobs, src, key", "… \(all.count - lines.count)개 계열 생략. job, src, key로 좁혀 주세요."))
                break
            }
            lines.append(line)
            size += line.count
        }
        return lines.joined(separator: "\n")
    }

    static func blocks(_ blocks: [BlockStatus], probes: [ProbeInfo]) -> String {
        let names = ["fresh": tr("fresh", "최신"), "stale": tr("stale", "바뀜"), "new": tr("not run", "미실행"), "broken": tr("broken", "오류")]
        var lines = blocks.map { b in
            var line = "\(b.name) [\(names[b.state] ?? b.state)] \(b.desc)"
            if !b.needs.isEmpty { line += " ← \(b.needs.joined(separator: ","))" }
            if !b.params.isEmpty { line += " (\(b.params.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value.display)" }.joined(separator: ", ")))" }
            if b.mode == "process" { line += " process" }
            if let note = b.note { line += " ! \(note)" }
            return line
        }
        if blocks.isEmpty { lines.append(tr("No blocks. Create them as blocks/NAME.py in the workspace.", "블록이 없습니다. 작업 폴더의 blocks/이름.py에 만들어 주세요.")) }
        if !probes.isEmpty { lines.append(tr("probes: ", "프로브: ") + probes.map { "\($0.name)(\($0.desc))" }.joined(separator: ", ")) }
        return lines.joined(separator: "\n")
    }
}
